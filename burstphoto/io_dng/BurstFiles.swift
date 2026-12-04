import Darwin
import Foundation

struct FileRevision: Equatable {
    let size: Int64
    let stamp: String
    let isRegular: Bool

    init(_ url: URL) throws {
        var info = stat()
        guard stat(url.path, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        self.init(info)
    }

    init(descriptor: Int32) throws {
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        self.init(info)
    }

    private init(_ info: stat) {
        isRegular = info.st_mode & S_IFMT == S_IFREG
        size = info.st_size
        stamp = "\(info.st_dev),\(info.st_ino),\(size),\(info.st_mtimespec.tv_sec),\(info.st_mtimespec.tv_nsec),\(info.st_ctimespec.tv_sec),\(info.st_ctimespec.tv_nsec)"
    }
}

// Stage on the destination volume if necessary. Readers see either complete
// version and a failed copy leaves an existing result intact.
@discardableResult
func publishDNG(_ source: URL, at destination: URL, preserveExisting: Bool = false) throws -> URL {
    let fm = FileManager.default
    let directory = destination.deletingLastPathComponent()
    func commit(_ staged: URL) throws -> URL {
        if !preserveExisting {
            guard rename(staged.path, destination.path) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            return destination
        }
        let stem = destination.deletingPathExtension().lastPathComponent
        var target = destination
        var number = 2
        while true {
            if renamex_np(staged.path, target.path, UInt32(RENAME_EXCL)) == 0 { return target }
            let error = errno
            if error == ENOTSUP {
                // FileManager also refuses to replace a destination on older volumes.
                do {
                    try fm.moveItem(at: staged, to: target)
                    return target
                } catch let error as CocoaError where error.code == .fileWriteFileExists {}
            } else if error != EEXIST {
                throw POSIXError(POSIXErrorCode(rawValue: error) ?? .EIO)
            }
            target = directory.appendingPathComponent("\(stem) \(number)").appendingPathExtension(destination.pathExtension)
            number += 1
        }
    }

    do { return try commit(source) }
    catch let error as POSIXError where error.code == .EXDEV {
        let staging = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                 appropriateFor: directory, create: true)
        defer { try? fm.removeItem(at: staging) }
        let local = staging.appendingPathComponent("complete.dng")
        try fm.copyItem(at: source, to: local)
        let saved = try commit(local)
        try? fm.removeItem(at: source)
        return saved
    }
}

// Closing the descriptor (including process death) releases the lock.
final class FileLease {
    private let fd: Int32

    init(_ url: URL, wait: Bool = true) throws {
        let handle = open(url.path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard handle >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        while flock(handle, wait ? LOCK_EX : LOCK_EX | LOCK_NB) != 0 {
            let error = errno
            if error == EINTR { continue }
            close(handle)
            throw POSIXError(POSIXErrorCode(rawValue: error) ?? .EIO)
        }
        fd = handle
    }

    deinit { close(fd) }
}

// A stack, a comparison window and an in-progress export each retain their
// workspace for as long as they need its files.
final class BurstFiles {
    let root: URL
    private let lease: FileLease
    private static let fm = FileManager.default
    private static let cleanup = DispatchQueue(label: "photo.burst.workspace-cleanup", qos: .utility)
    private static var parent: URL {
        #if ELECTRON_WORKER
        if let base = ProcessInfo.processInfo.environment["BURST_PHOTO_WORKSPACE_DIR"], !base.isEmpty {
            return URL(fileURLWithPath: base, isDirectory: true).appendingPathComponent("BurstPhotoCompare-Runs-v1", isDirectory: true)
        }
        #endif
        return fm.temporaryDirectory.appendingPathComponent("BurstPhotoCompare-Runs-v1", isDirectory: true)
    }

    private static func withRegistry<T>(_ work: (URL) throws -> T) throws -> T {
        let base = parent
        try fm.createDirectory(at: base, withIntermediateDirectories: true)
        let registry = try FileLease(base.appendingPathComponent(".registry"))
        return try withExtendedLifetime(registry) { try work(base) }
    }

    init() throws {
        (root, lease) = try Self.withRegistry { base in
            let directory = base.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try Self.fm.createDirectory(at: directory, withIntermediateDirectories: false)
            do {
                return (directory, try FileLease(directory.appendingPathComponent(".lease")))
            } catch {
                try? Self.fm.removeItem(at: directory)
                throw error
            }
        }
    }

    deinit {
        let directory = root, owner = lease
        Self.cleanup.async { withExtendedLifetime(owner) { try? Self.fm.removeItem(at: directory) } }
    }

    static func recover(legacyBefore cutoff: Date? = nil) {
        cleanup.async {
            // A creator holds the registry until its UUID has a live lease.
            // Claim one observed directory at a time outside the registry.
            let directories = try? withRegistry { base in
                try fm.contentsOfDirectory(at: base, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                                           options: .skipsHiddenFiles)
            }
            for dir in directories ?? [] {
                guard UUID(uuidString: dir.lastPathComponent) != nil, realDirectory(dir),
                      let owner = try? FileLease(dir.appendingPathComponent(".lease"), wait: false) else { continue }
                withExtendedLifetime(owner) { try? fm.removeItem(at: dir) }
            }
            if let cutoff = cutoff { recoverLegacy(before: cutoff) }
        }
    }

    private static func realDirectory(_ url: URL) -> Bool {
        guard let v = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else { return false }
        return v.isDirectory == true && v.isSymbolicLink == false
    }

    // Older GUI releases had no lease. The GUI supplies a cutoff only when
    // it is the sole running copy; a newly started older app creates newer
    // directories. Recognize its private layout, even in a shared temp folder.
    private static func recoverLegacy(before cutoff: Date) {
        guard let dirs = try? fm.contentsOfDirectory(at: fm.temporaryDirectory, includingPropertiesForKeys: [.creationDateKey],
                                                     options: .skipsHiddenFiles) else { return }
        let prefix = "BurstPhoto-"
        for dir in dirs {
            let name = dir.lastPathComponent
            guard name.hasPrefix(prefix), UUID(uuidString: String(name.dropFirst(prefix.count))) != nil,
                  realDirectory(dir), let date = try? dir.resourceValues(forKeys: [.creationDateKey]).creationDate,
                  date < cutoff,
                  let children = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil),
                  !children.isEmpty, children.allSatisfy({ ["Candidates", "Conversion"].contains($0.lastPathComponent) && realDirectory($0) })
            else { continue }
            try? fm.removeItem(at: dir)
        }
    }

    static func finishCleanup() { cleanup.sync {} } // CLI exits immediately after its last burst.
}

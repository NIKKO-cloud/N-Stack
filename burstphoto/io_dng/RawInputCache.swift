import CryptoKit
import Darwin
import Foundation

struct PreparedInputs {
    let sources: [URL]
    let dngs: [URL]
    let keys: [String]
    var fingerprint: String { SHA256.hash(data: Data(keys.joined(separator: "\0").utf8)).map { String(format: "%02x", $0) }.joined() }

    func validate() throws {
        guard RawInputCache.matches(sources, prepared: self) else { throw AlignmentError.source_changed }
    }
}

struct RawBurst {
    let inputs: PreparedInputs
    let images: LoadedBurstImages
    let exposure: (uniform: Bool, bias: [Int], reference: Int)

    init(_ inputs: PreparedInputs, images: LoadedBurstImages) {
        self.inputs = inputs
        self.images = images
        exposure = burstExposure(images)
    }
}

private func burstExposure(_ images: LoadedBurstImages) -> (uniform: Bool, bias: [Int], reference: Int) {
    let bias = images.exposureBias
    if let darkest = bias.min(), bias.contains(where: { $0 != darkest }) {
        return (false, bias, bias.firstIndex(of: darkest)!)
    }
    // Manual changes to ISO or shutter can produce a bracket with identical EV tags.
    let times = images.exposureTimes
    if times.allSatisfy({ $0.isFinite && $0 > 0 }), times.contains(where: { abs($0 - times[0]) > 1e-12 }) {
        let shortest = times.min()!
        let relative = times.map { Int(round((log2($0 / shortest) - 2.0) * 100)) }
        return (false, relative, times.firstIndex(of: shortest)!)
    }
    return (true, bias, bias.count / 2)
}

enum RawInputCache {
    static let converter = URL(fileURLWithPath: "/Applications/Adobe DNG Converter.app", isDirectory: true)
    private static let fm = FileManager.default

    private static func cacheDirectory() throws -> URL {
        #if ELECTRON_WORKER
        if let directory = ProcessInfo.processInfo.environment["BURST_PHOTO_CACHE_DIR"], !directory.isEmpty {
            return URL(fileURLWithPath: directory, isDirectory: true)
                .appendingPathComponent("BurstPhotoCompare/ConvertedRAW-v1", isDirectory: true)
        }
        #endif
        return try fm.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("BurstPhotoCompare/ConvertedRAW-v1", isDirectory: true)
    }

    // Stat the original, not the converted file. Merely looking up a large
    // burst must not read every byte. ctime also detects in-place replacement
    // by software that restores the original modification date.
    private static func entry(for source: URL) throws -> Entry {
        let path = source.standardizedFileURL.resolvingSymlinksInPath().path
        let revision = try FileRevision(URL(fileURLWithPath: path))
        let key = SHA256.hash(data: Data((path + "\0" + revision.stamp).utf8)).map { String(format: "%02x", $0) }.joined()
        return Entry(source: source, key: key, bytes: revision.size)
    }

    private struct Entry {
        let source: URL
        let key: String
        let bytes: Int64
        var name: String { source.deletingPathExtension().lastPathComponent + ".dng" }
    }

    static func matches(_ sources: [URL], prepared: PreparedInputs) -> Bool {
        (try? sources.map { try entry(for: $0).key }) == prepared.keys
    }

    static func prepare(_ urls: [URL], in workspace: URL, progress: ProcessingProgress) throws -> PreparedInputs {
        guard urls.count >= 2 else { throw AlignmentError.less_than_two_images }
        let ext = urls[0].pathExtension.lowercased()
        guard urls.allSatisfy({ $0.pathExtension.lowercased() == ext }) else { throw AlignmentError.inconsistent_extensions }
        let entries = try urls.map(entry(for:))
        let keys = entries.map(\.key)
        guard ext != "dng" else { return PreparedInputs(sources: urls, dngs: urls, keys: keys) }

        let root = try cacheDirectory()
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        // Other instances can use the same persistent cache. Hold the lock only
        // until the files have been pinned, not during alignment or comparison.
        let owner = try FileLease(root.appendingPathComponent(".lock"))
        defer { withExtendedLifetime(owner) {} }
        var unique = Set<String>()
        let distinct = entries.filter { unique.insert($0.key).inserted }
        let protected = Set(distinct.map { $0.key + ".dng" })
        let missing = try distinct.filter { item in
            let cached = root.appendingPathComponent(item.key + ".dng")
            guard fm.fileExists(atPath: cached.path) else { return true }
            if (try cached.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) > 0 { return false }
            try fm.removeItem(at: cached)
            return true
        }
        // Only a cold import grows the cache. On a hit, use one volume-space
        // check and scan older entries only when output scratch may need room.
        let incoming = missing.reduce(Int64(0)) { $0 + $1.bytes } + (missing.map(\.bytes).max() ?? 0)
        let scratchReserve = max(1_000_000_000, (distinct.map(\.bytes).max() ?? 0) * 8)
        if !missing.isEmpty || (availableBytes(root) ?? 0) < scratchReserve {
            trim(root, keeping: protected, incoming: incoming)
        }
        if !missing.isEmpty {
            DispatchQueue.main.async { progress.includes_conversion = true }
            do {
                try fill(missing, at: root, workspace: workspace)
            } catch {
                guard outOfSpace(error) else { throw error }
                trim(root, keeping: protected, removeAllCold: true)
                let remaining = missing.filter { !fm.fileExists(atPath: root.appendingPathComponent($0.key + ".dng").path) }
                if !remaining.isEmpty { try fill(remaining, at: root, workspace: workspace, serialRetry: true) }
            }
        }

        // Hard links let a running job finish even if a later job evicts an
        // entry. The original basename remains available to the DNG writer.
        let pins = workspace.appendingPathComponent(UUID().uuidString, isDirectory: true)
        var pinned = [String: URL]()
        let now = Date()
        for item in distinct {
            let cached = root.appendingPathComponent(item.key + ".dng")
            let directory = pins.appendingPathComponent(item.key, isDirectory: true)
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            let destination = directory.appendingPathComponent(item.name)
            if link(cached.path, destination.path) != 0 {
                try fm.copyItem(at: cached, to: destination)
            }
            try? fm.setAttributes([.modificationDate: now], ofItemAtPath: cached.path)
            pinned[item.key] = destination
        }
        if !missing.isEmpty { trim(root, keeping: protected) }
        return PreparedInputs(sources: urls, dngs: keys.map { pinned[$0]! }, keys: keys)
    }

    private static func fill(_ missing: [Entry], at root: URL, workspace: URL, serialRetry: Bool = false) throws {
        guard fm.isExecutableFile(atPath: converter.appendingPathComponent("Contents/MacOS/Adobe DNG Converter").path) else {
            throw AlignmentError.missing_dng_converter
        }
        if serialRetry {
            for item in missing { try publish([item], at: root, workspace: workspace) }
            return
        }
        // Keep cold imports parallel, without launching a process for every
        // frame. Short batches also stay below the command-line size limit.
        let workers = min(4, max(1, ProcessInfo.processInfo.activeProcessorCount / 2), max(1, (missing.count + 1) / 2))
        let batchSize = min(64, (missing.count + workers - 1) / workers)
        var batches = [[Entry]]()
        var batch = [Entry]()
        var names = Set<String>()
        for item in missing {
            let name = item.name.precomposedStringWithCanonicalMapping.lowercased()
            // Adobe names results after their inputs. Duplicate names on two
            // cards must go to separate staging directories.
            if batch.count == batchSize || names.contains(name) {
                batches.append(batch)
                batch.removeAll(keepingCapacity: true)
                names.removeAll(keepingCapacity: true)
            }
            batch.append(item)
            names.insert(name)
        }
        if !batch.isEmpty { batches.append(batch) }

        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = workers
        let jobs = batches.map { Conversion(batch: $0, root: root, workspace: workspace) }
        queue.addOperations(jobs, waitUntilFinished: true)
        let errors = jobs.compactMap(\.failure)
        if let error = errors.first(where: outOfSpace) ?? errors.first { throw error }
    }

    private final class Conversion: Operation, @unchecked Sendable {
        let batch: [Entry]
        let root: URL
        let workspace: URL
        private(set) var failure: Error?

        init(batch: [Entry], root: URL, workspace: URL) {
            self.batch = batch
            self.root = root
            self.workspace = workspace
        }

        override func main() {
            do { try publish(batch, at: root, workspace: workspace) }
            catch { failure = error }
        }
    }

    private static func publish(_ batch: [Entry], at root: URL, workspace: URL) throws {
        let stage = workspace.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: stage, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: stage) }
        // Adobe can return a generic exit status or omit an output. Check the
        // volume before the incomplete batch is discarded and space is freed.
        func converterFailure() -> Error {
            let estimate = batch.reduce(Int64(0)) { $0 + $1.bytes } + (batch.map(\.bytes).max() ?? 0)
            if let free = availableBytes(stage), free < estimate { return CocoaError(.fileWriteOutOfSpace) }
            return AlignmentError.conversion_failed
        }
        do {
            try runDNGConverter(batch.map(\.source), to: stage)
        } catch AlignmentError.conversion_failed {
            throw converterFailure()
        }
        for item in batch {
            let output = stage.appendingPathComponent(item.name)
            guard let size = try? output.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 0 else { throw converterFailure() }
            guard try entry(for: item.source).key == item.key else { throw AlignmentError.conversion_failed }
            try publishDNG(output, at: root.appendingPathComponent(item.key + ".dng"))
        }
    }

    private static func outOfSpace(_ error: Error) -> Bool {
        let ns = error as NSError
        if ns.domain == NSPOSIXErrorDomain { return ns.code == Int(ENOSPC) || ns.code == Int(EDQUOT) }
        if ns.domain == NSCocoaErrorDomain && ns.code == CocoaError.fileWriteOutOfSpace.rawValue { return true }
        return (ns.userInfo[NSUnderlyingErrorKey] as? NSError).map { outOfSpace($0) } ?? false
    }

    private static func availableBytes(_ url: URL) -> Int64? {
        var volume = statfs()
        guard statfs(url.path, &volume) == 0 else { return nil }
        return Int64(volume.f_bavail) * Int64(volume.f_bsize)
    }

    private static func trim(_ root: URL, keeping: Set<String>, incoming: Int64 = 0, removeAllCold: Bool = false) {
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey, .linkCountKey]
        guard let urls = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: Array(keys), options: .skipsHiddenFiles) else { return }
        let budget = min(10_000_000_000, max(4_000_000_000, Int64(ProcessInfo.processInfo.physicalMemory) * 3 / 10))
        var free = availableBytes(root)
        let limit = max(0, (free.map { min(budget, $0 * 15 / 100) } ?? budget) - incoming)
        var size: Int64 = 0
        var older = [(url: URL, size: Int64, date: Date)]()
        for url in urls where url.pathExtension == "dng" {
            let name = url.deletingPathExtension().lastPathComponent
            guard name.utf8.count == 64, name.allSatisfy(\.isHexDigit),
                  let values = try? url.resourceValues(forKeys: keys), values.isRegularFile == true,
                  let bytes = values.fileSize else { continue }
            size += Int64(bytes)
            if !keeping.contains(url.lastPathComponent), values.linkCount == 1 {
                older.append((url, Int64(bytes), values.contentModificationDate ?? .distantPast))
            }
        }
        if !removeAllCold && size <= limit && (free ?? .max) >= incoming { return }
        for entry in older.sorted(by: { $0.date < $1.date }) {
            if !removeAllCold && size <= limit && (free ?? .max) >= incoming { break }
            if (try? fm.removeItem(at: entry.url)) != nil {
                size -= entry.size
                if (free ?? .max) < incoming { free = availableBytes(root) }
            }
        }
    }
}

func runDNGConverter(_ sources: [URL], to directory: URL) throws {
    let process = Process()
    process.executableURL = RawInputCache.converter.appendingPathComponent("Contents/MacOS/Adobe DNG Converter")
    process.arguments = ["--args", "-c", "-p0", "-d", directory.path] + sources.map(\.path)
    try process.run()
    process.waitUntilExit()
    guard process.terminationReason == .exit, process.terminationStatus == 0 else { throw AlignmentError.conversion_failed }
}

func convertDNGOutputs(_ sources: [URL], to directory: URL) throws -> [URL] {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    try runDNGConverter(sources, to: directory)
    return try sources.map { source in
        let file = directory.appendingPathComponent(source.lastPathComponent)
        guard let revision = try? FileRevision(file), revision.isRegular, revision.size > 0 else {
            throw AlignmentError.conversion_failed
        }
        return file
    }
}

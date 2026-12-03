import CoreGraphics
import Darwin
import Foundation
import Metal

enum WorkerMetal {
    static let directory = URL(fileURLWithPath: CommandLine.arguments[0])
        .resolvingSymlinksInPath().deletingLastPathComponent()

    static func load(_ device: MTLDevice) throws -> MTLLibrary {
        let compiled = directory.appendingPathComponent("default.metallib")
        if FileManager.default.fileExists(atPath: compiled.path) { return try device.makeLibrary(URL: compiled) }
        let source = try String(contentsOf: directory.appendingPathComponent("BurstKernels.metal"), encoding: .utf8)
        return try device.makeLibrary(source: source, options: nil)
    }

    // The process validates the library before accepting an alignment job.
    static var prepared: MTLLibrary?
    static func library(for device: MTLDevice) -> MTLLibrary { prepared! }
}

private struct WorkerProblem: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct WorkerSettings: Codable {
    var mode: String
    var strength: Int
    let from: Int
    let to: Int
    let step: Int
    let algorithm: String
    let tile: String
    let search: String
    let exposure: String
    let bitDepth: String

    var motionProtection: Bool?
    var staticDetail: Bool?
    var postMergeGain: Bool?
    var referenceIndex: Int?
    var sourceFingerprint: String?

    func options() throws -> BurstOptions {
        let sizes = ["Small", "Medium", "Large"]
        guard ["single", "compare"].contains(mode), (1...23).contains(strength),
              (1...22).contains(from), (from...22).contains(to), (1...22).contains(step),
              ["Fast", "Higher quality", "Clean background"].contains(algorithm), sizes.contains(tile), sizes.contains(search),
              ["Off", "LinearFullRange", "Linear1EV", "Curve0EV", "Curve1EV"].contains(exposure),
              ["Native", "16Bit"].contains(bitDepth) else { throw WorkerProblem("Invalid processing settings.") }
        let compare = mode == "compare"
        let selected = compare ? NoiseRange(start: from, end: to, step: step).levels : [strength]
        let motion = motionProtection ?? false
        let detail = staticDetail ?? false
        let gain = postMergeGain ?? true
        guard !(motion || detail) || algorithm == "Higher quality",
              !selected.contains(23) || !(motion || detail || !gain || algorithm == "Clean background"),
              gain || algorithm != "Fast",
              referenceIndex.map({ $0 >= 0 && algorithm != "Clean background" }) ?? true,
              sourceFingerprint.map({ $0.count == 64 }) ?? true
        else { throw WorkerProblem("These options require an aligned HQ strength of 1 to 22. Clean background chooses its own reference.") }
        return BurstOptions(levels: selected, staticDetail: detail, compare: compare,
                            algorithm: motion ? "Motion-safe HQ" : algorithm, tile: tile, search: search,
                            exposure: exposure, bitDepth: bitDepth, compareWithOriginal: false,
                            referenceIndex: referenceIndex, sourceFingerprint: sourceFingerprint, postMergeGain: gain)
    }
}

private struct Viewport: Decodable {
    let width: Int
    let height: Int
    let zoom: CGFloat?
    let centerX: CGFloat
    let centerY: CGFloat

    func area() throws -> PreviewArea {
        guard (1...8192).contains(width), (1...8192).contains(height), width * height <= 16_777_216,
              (0...1).contains(centerX), (0...1).contains(centerY),
              zoom.map({ $0 > 0 && $0 <= 16 }) ?? true else { throw WorkerProblem("Invalid preview area.") }
        return PreviewArea(width: width, height: height, zoom: zoom, centerX: centerX, centerY: centerY)
    }
}

private struct WorkerRequest: Decodable {
    let id: Int
    let op: String
    let paths: [String]?
    let settings: WorkerSettings?
    let session: String?
    let index: Int?
    let reference: Int?
    let viewport: Viewport?
    let destination: String?
    let measureStrengths: Bool?
    let postMergeGain: Bool?
}

private final class WorkerWire {
    private let output: FileHandle
    private let queue = DispatchQueue(label: "photo.burst.worker.wire")

    init() throws {
        let pipe = dup(STDOUT_FILENO)
        guard pipe >= 0, dup2(STDERR_FILENO, STDOUT_FILENO) >= 0 else { throw WorkerProblem("Could not open the engine connection.") }
        output = FileHandle(fileDescriptor: pipe, closeOnDealloc: true)
        // Swift and the Adobe SDK log to stdout. Keep logs out of the protocol.
        _ = fcntl(pipe, F_SETFD, FD_CLOEXEC)
    }

    func send(_ message: [String: Any], bytes: Data? = nil) {
        queue.sync {
            do {
                var fields = message
                fields["byteLength"] = bytes?.count ?? 0
                let header = try JSONSerialization.data(withJSONObject: fields)
                var length = UInt32(header.count).bigEndian
                try output.write(contentsOf: withUnsafeBytes(of: &length) { Data($0) })
                try output.write(contentsOf: header)
                if let bytes = bytes { try output.write(contentsOf: bytes) }
            } catch {
                // The parent has gone away. Leased files are recovered at the next launch.
                Darwin.exit(1)
            }
        }
    }
}

private final class PreviewSession {
    let files: [ComparisonFile]
    let canExportWithoutPreview: Bool
    let renderer: DNGRenderer
    var viewed = [Int: URL]()

    init(_ files: [ComparisonFile], candidates: BurstFiles?, resources: DNGRenderer.Resources) {
        self.files = files
        canExportWithoutPreview = candidates != nil
        renderer = DNGRenderer(documents: PreviewDocuments(urls: files.map(\.url), candidates: candidates),
                               resources: resources)
    }

    func file(at index: Int?) throws -> ComparisonFile {
        guard let index = index, files.indices.contains(index) else { throw WorkerProblem("Choose a DNG first.") }
        return files[index]
    }

    func exportCandidates(to parent: URL) throws -> URL {
        guard canExportWithoutPreview else { throw WorkerProblem("Select a generated comparison to export all levels.") }
        let fm = FileManager.default
        let stage = parent.appendingPathComponent(".n-stack-export-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: stage, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: stage) }
        for file in files {
            try fm.copyItem(at: file.url, to: stage.appendingPathComponent(file.url.lastPathComponent))
        }
        var number = 1
        while true {
            let name = number == 1 ? "N Stack DNGs" : "N Stack DNGs \(number)"
            let target = parent.appendingPathComponent(name, isDirectory: true)
            do {
                try fm.moveItem(at: stage, to: target)
                return target
            } catch let error as CocoaError where error.code == .fileWriteFileExists {
                number += 1
            }
        }
    }
}

private final class BurstWorker {
    private let wire: WorkerWire
    private let previews = DispatchQueue(label: "photo.burst.worker.preview", qos: .userInitiated)
    private let pending = DispatchGroup()
    private var sessions = [String: PreviewSession]()
    private lazy var previewResources = DNGRenderer.Resources()
    private lazy var previewIdle: DispatchSourceTimer = {
        let timer = DispatchSource.makeTimerSource(queue: previews)
        timer.setEventHandler { [weak self] in self?.previewResources.reclaim() }
        timer.resume()
        return timer
    }()
    private var running = false

    private static let rawExtensions: Set<String> = [
        "dng", "nef", "nrw", "arw", "sr2", "srf", "cr2", "cr3", "crw", "raf",
        "rw2", "orf", "pef", "rwl", "raw", "srw", "dcr", "kdc", "erf", "3fr",
        "fff", "iiq", "mef", "mos", "mrw", "x3f", "ari", "gpr", "mdc", "ptx", "cap"
    ]

    init(wire: WorkerWire) { self.wire = wire }

    func serve() {
        BurstFiles.recover()
        initialize_xmp_sdk()
        DispatchQueue.global(qos: .utility).async {
            let decoder = JSONDecoder()
            while let line = readLine() {
                autoreleasepool {
                    guard line.utf8.count <= 8_388_608,
                          let request = try? decoder.decode(WorkerRequest.self, from: Data(line.utf8)) else {
                        self.wire.send(["id": 0, "error": "Invalid engine request."])
                        return
                    }
                    DispatchQueue.main.async { self.accept(request) }
                }
            }
            DispatchQueue.main.async {
                self.pending.notify(queue: .main) {
                    self.previews.sync { self.sessions.removeAll() }
                    BurstFiles.finishCleanup()
                    terminate_xmp_sdk()
                    Darwin.exit(0)
                }
            }
        }
        dispatchMain()
    }

    private func accept(_ request: WorkerRequest) {
        switch request.op {
        case "hello":
            send(request, ["protocol": 1, "capabilities": ["analyze", "fullFrameMotionCheck", "motionProtection", "staticDetail", "postMergeGain", "referenceIndex", "cleanBackground"], "adobe": FileManager.default.isExecutableFile(
                atPath: RawInputCache.converter.appendingPathComponent("Contents/MacOS/Adobe DNG Converter").path)])
        case "analyze", "process":
            guard !running else { fail(request, WorkerProblem("A burst is already processing.")); return }
            running = true
            if request.op == "analyze" { analyze(request) } else { process(request) }
        case "open", "preview", "export", "exportAll", "release":
            previews.async(group: pending) {
                do { try autoreleasepool { try self.handlePreview(request) } }
                catch { self.fail(request, error) }
            }
        default:
            fail(request, WorkerProblem("Unknown engine operation."))
        }
    }

    private func send(_ request: WorkerRequest, _ data: [String: Any], bytes: Data? = nil) {
        wire.send(["id": request.id, "result": data], bytes: bytes)
    }

    private func fail(_ request: WorkerRequest, _ error: Error) {
        var reply: [String: Any] = ["id": request.id, "error": BurstRun.failureText(error)]
        switch error {
        case AlignmentError.invalid_reference: reply["errorCode"] = "burstChanged"
        case AlignmentError.invalid_static_detail_burst: reply["errorCode"] = "invalidStaticDetail"
        case AlignmentError.invalid_clean_burst: reply["errorCode"] = "invalidClean"
        case AlignmentError.invalid_motion_burst: reply["errorCode"] = "invalidMotion"
        case AlignmentError.less_than_two_images: reply["errorCode"] = "tooFewFrames"
        case AlignmentError.inconsistent_extensions: reply["errorCode"] = "mixedFormats"
        case AlignmentError.inconsistent_resolutions: reply["errorCode"] = "mixedDimensions"
        case AlignmentError.missing_dng_converter: reply["errorCode"] = "missingConverter"
        default: break
        }
        wire.send(reply)
    }

    private func metadata(_ files: [ComparisonFile]) -> [[String: Any]] {
        files.enumerated().map { index, file in
            ["index": index, "name": file.url.lastPathComponent, "level": (file.level.map { $0 as Any } ?? NSNull())]
        }
    }

    private func makeSession(_ files: [ComparisonFile], candidates: BurstFiles?, issue: String? = nil) -> [String: Any] {
        let id = UUID().uuidString
        sessions[id] = PreviewSession(files, candidates: candidates, resources: previewResources)
        return ["session": id, "files": metadata(files), "candidates": candidates != nil, "issue": (issue as Any? ?? NSNull())]
    }

    private func inputPaths(_ request: WorkerRequest) throws -> [URL] {
        guard let paths = request.paths, !paths.isEmpty, paths.count <= 4096,
              paths.allSatisfy({ $0.hasPrefix("/") && !$0.contains("\0") }) else {
            throw WorkerProblem("Choose local photo files.")
        }
        return paths.map { URL(fileURLWithPath: $0).standardizedFileURL }
    }

    private func burstInputs(_ request: WorkerRequest) throws -> [URL] {
        let sources = try inputPaths(request)
        if sources.count == 1 {
            let folder = sources[0].resolvingSymlinksInPath()
            guard try folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else { return sources }
            return try burstInputFiles([folder]).filter {
                Self.rawExtensions.contains($0.pathExtension.lowercased()) &&
                    (try? $0.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
            }
        }
        return try burstInputFiles(sources)
    }

    private func status(_ progress: ProcessingProgress) -> [String: Any] {
        var warnings = [String]()
        if progress.show_nonbayer_hq_alert { warnings.append("algorithm") }
        if progress.show_nonbayer_exposure_alert { warnings.append("exposure") }
        if progress.show_nonbayer_bit_depth_alert || progress.show_exposure_bit_depth_alert { warnings.append("bitDepth") }
        return ["fraction": min(1, max(0, Double(progress.int) / 110_000_000)),
                "converting": progress.includes_conversion,
                "finishing": progress.finishingOutputs,
                "levelStatus": (progress.levelStatus as Any? ?? NSNull()), "warnings": warnings]
    }

    private func prepareMetal() throws {
        guard let gpu = MTLCreateSystemDefaultDevice() else { throw WorkerProblem("This Mac has no Metal device for burst processing.") }
        if WorkerMetal.prepared == nil { WorkerMetal.prepared = try WorkerMetal.load(gpu) }
    }

    private func analyze(_ request: WorkerRequest) {
        pending.enter()
        BurstRun.queue.async {
            let result = Result {
                try self.prepareMetal()
                let inputs = try self.burstInputs(request)
                let advice = try BurstAnalysis.run(inputs, measure: request.measureStrengths ?? true,
                                                   gain: request.postMergeGain ?? true) { stage in
                    self.wire.send(["id": request.id, "event": "progress", "result": ["levelStatus": stage]])
                }
                guard let response = try JSONSerialization.jsonObject(with: JSONEncoder().encode(advice)) as? [String: Any]
                else { throw WorkerProblem("Could not encode the burst measurements.") }
                return response
            }
            DispatchQueue.main.async {
                self.running = false
                switch result {
                case .success(let advice): self.send(request, advice)
                case .failure(let error): self.fail(request, error)
                }
                self.pending.leave()
            }
        }
    }

    private func process(_ request: WorkerRequest) {
        let progress = ProcessingProgress()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        var lastStatus: NSDictionary?
        timer.schedule(deadline: .now(), repeating: .milliseconds(120), leeway: .milliseconds(20))
        timer.setEventHandler {
            let current = self.status(progress)
            if lastStatus != current as NSDictionary {
                lastStatus = current as NSDictionary
                self.wire.send(["id": request.id, "event": "progress", "result": current])
            }
        }
        timer.resume()
        pending.enter()
        BurstRun.queue.async {
            let result = Result {
                guard let options = try request.settings?.options() else { throw WorkerProblem("Choose processing settings.") }
                let inputs = try self.burstInputs(request)
                try self.prepareMetal()
                let output = ProcessInfo.processInfo.environment["BURST_PHOTO_OUTPUT_DIR"]
                    .map { URL(fileURLWithPath: $0, isDirectory: true) } ?? BurstRun.outputDirectory
                return try BurstRun.process(inputs, options: options, progress: progress, outputDirectory: output)
            }
            DispatchQueue.main.async {
                self.running = false
                timer.cancel()
                switch result {
                case .failure(let error):
                    self.fail(request, error)
                    self.pending.leave()
                case .success(let burst):
                    let warnings = self.status(progress)["warnings"] ?? []
                    self.previews.async {
                        // Compare results live with their session. A single finished DNG remains in Pictures.
                        let generated = request.settings?.mode == "compare"
                        var reply = self.makeSession(burst.files, candidates: generated ? burst.temporary : nil, issue: burst.issue)
                        if !generated { reply["savedPath"] = burst.files.first?.url.path }
                        reply["warnings"] = warnings
                        self.send(request, reply)
                        self.pending.leave()
                    }
                }
            }
        }
    }

    private func handlePreview(_ request: WorkerRequest) throws {
        if request.op == "open" {
            // Retain Finder's natural name order and reject unrelated files.
            let urls = try inputPaths(request).filter { $0.pathExtension.lowercased() == "dng" }.sorted {
                let order = $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent)
                return order == .orderedSame ? $0.path < $1.path : order == .orderedAscending
            }
            guard !urls.isEmpty else { throw WorkerProblem("Choose one or more DNG files.") }
            var unique = Set<URL>()
            let files = urls.filter { unique.insert($0).inserted }.map { ComparisonFile(url: $0, level: nil) }
            send(request, makeSession(files, candidates: nil))
            return
        }
        guard let id = request.session, let session = sessions[id] else { throw WorkerProblem("The comparison has closed.") }
        if request.op == "release" {
            sessions.removeValue(forKey: id)
            send(request, [:])
            return
        }
        if request.op == "exportAll" {
            guard let path = request.destination, path.hasPrefix("/"), !path.contains("\0") else {
                throw WorkerProblem("Choose an export folder.")
            }
            let target = try session.exportCandidates(to: URL(fileURLWithPath: path, isDirectory: true))
            send(request, ["path": target.path])
            return
        }
        guard let index = request.index else { throw WorkerProblem("Choose a DNG first.") }
        let file = try session.file(at: index)
        if request.op == "export" {
            guard let path = request.destination, path.hasPrefix("/"), !path.contains("\0"),
                  URL(fileURLWithPath: path).pathExtension.lowercased() == "dng",
                  let source = session.canExportWithoutPreview ? file.url : session.viewed[index] else {
                throw WorkerProblem("Choose a DNG and wait for its preview before exporting.")
            }
            let target = URL(fileURLWithPath: path)
            if source.standardizedFileURL != target.standardizedFileURL {
                try Data(contentsOf: source, options: .alwaysMapped).write(to: target, options: .atomic)
            }
            send(request, ["path": target.path])
            return
        }
        guard let area = try request.viewport?.area() else { throw WorkerProblem("Invalid preview area.") }
        let reference = try session.file(at: request.reference ?? index)
        defer { previewIdle.schedule(deadline: .now() + .milliseconds(1600), leeway: .milliseconds(100)) }
        let frame = try session.renderer.renderRaster(file.url, reference: reference.url, in: area)
        session.viewed[index] = frame.fileURL
        let rect = frame.pixels
        send(request, ["width": frame.image.width, "height": frame.image.height,
                       "sourceWidth": frame.sourceSize.width, "sourceHeight": frame.sourceSize.height,
                       "sampleScale": frame.sampleScale, "x": rect.minX, "y": rect.minY,
                       "pixelWidth": rect.width, "pixelHeight": rect.height], bytes: frame.image.bytes)
    }
}

@main
enum WorkerProgram {
    static func main() throws {
        _ = signal(SIGPIPE, SIG_IGN)
        let worker = BurstWorker(wire: try WorkerWire())
        worker.serve()
    }
}

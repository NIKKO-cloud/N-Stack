import Foundation
import Metal

struct NoiseRange {
    let start: Int
    let end: Int
    let step: Int

    var levels: [Int] {
        let first = min(22, max(1, start))
        let last = min(22, max(first, end))
        return Array(stride(from: first, through: last, by: min(22, max(1, step))))
    }
}

struct BurstOptions {
    let levels: [Int]
    let recipe: MergeRecipe
    let compare: Bool
    var compareWithOriginal = true
    var referenceIndex: Int?
    var sourceFingerprint: String?
    var algorithmPair: [MergeRecipe]?

    var compareWithHQ: Bool {
        compareWithOriginal && !compare && (recipe.staticDetail || [.clean, .motionHQ].contains(recipe.algorithm))
    }
    var presentsComparison: Bool { compare || compareWithHQ }
}

#if !ELECTRON_WORKER
extension BurstOptions {
    init(_ settings: AppSettings) {
        compare = settings.compareLevels
        let single = settings.noise_reduction
        let algorithm = MergeAlgorithm(rawValue: settings.merging_algorithm) ?? .fast
        let detail = settings.supportsStaticDetail && settings.staticDetail
        let level = single.isFinite && (1...23).contains(single) ? Int(single.rounded()) : 13
        levels = compare ? settings.noiseRange.levels : [(algorithm == .motionHQ || detail) ? min(22, level) : level]
        let exposure: ExposureControl
        switch settings.exposure_control {
        case " Off": exposure = .off
        case " Linear (relative +1 EV)": exposure = .linearPlusOne
        case " Non-linear (target ±0 EV)": exposure = .curve
        case " Non-linear (target +1 EV)": exposure = .curvePlusOne
        default: exposure = .fullRange
        }
        recipe = MergeRecipe(algorithm: algorithm, staticDetail: detail,
            tile: AlignmentSize(rawValue: settings.tile_size) ?? .medium,
            search: AlignmentSize(rawValue: settings.search_distance) ?? .medium, exposure: exposure,
            bitDepth: settings.output_bit_depth == "Scale to 16 bit" ? .sixteenBit : .native)
    }
}
#endif

final class FileAccess {
    private let scoped: [URL]

    init(_ files: [URL]) {
        scoped = files.filter { $0.startAccessingSecurityScopedResource() }
    }

    deinit { scoped.forEach { $0.stopAccessingSecurityScopedResource() } }
}

struct BurstResult {
    let files: [ComparisonFile]
    let temporary: BurstFiles
    let issue: String?
}

private struct BurstJob {
    let level: Int
    let recipe: MergeRecipe
    var title: String? = nil
    var side: ComparisonSide? = nil
}

enum BurstRun {
    static let queue = DispatchQueue(label: "photo.burst.processing", qos: .userInitiated)
    private static let nativeCache = BurstWorkCache(cachesPhaseIndices: false)
    static var outputDirectory: URL {
        FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("N Stack", isDirectory: true)
    }

    static func process(_ inputs: [URL], options: BurstOptions, progress: ProcessingProgress,
                        outputDirectory: URL = outputDirectory, cache suppliedCache: BurstWorkCache? = nil) throws -> BurstResult {
        guard inputs.count >= 2 else { throw AlignmentError.less_than_two_images }
        let cache = suppliedCache ?? nativeCache
        cache.select(inputs)
        let temporary = try BurstFiles()
        let fm = FileManager.default
        let scratch = temporary.root.appendingPathComponent("Conversion", isDirectory: true)
        let output = options.presentsComparison ? temporary.root.appendingPathComponent("Candidates", isDirectory: true) : outputDirectory
        try fm.createDirectory(at: scratch, withIntermediateDirectories: true)
        try fm.createDirectory(at: output, withIntermediateDirectories: true)
        if options.presentsComparison { cache.discardSingleFusion() }

        let prepared = try RawInputCache.prepare(inputs, in: scratch, progress: progress)
        cache.prepare(prepared)
        if let expected = options.sourceFingerprint, expected != prepared.fingerprint { throw AlignmentError.source_changed }
        func validateSource() throws {
            do { try prepared.validate() }
            catch { cache.discard(); throw error }
        }

        var fusion: BurstFusion?
        func processor() throws -> BurstFusion {
            if let fusion { return fusion }
            let raw = try cache.read(prepared)
            if options.algorithmPair != nil, !hasMatchingBayerLayout(raw.images) {
                throw AlignmentError.unsupported_algorithm_pair
            }
            let created = BurstFusion(raw, cache: cache, pair: options.algorithmPair)
            fusion = created
            return created
        }

        var reference = options.referenceIndex
        if let pair = options.algorithmPair {
            if pair.contains(where: { $0.algorithm == .clean }), Set(prepared.keys).count < 4 {
                throw AlignmentError.invalid_clean_burst
            }
            reference = try processor().comparisonReference(using: pair, selected: reference)
        }
        let jobs = makeJobs(options)
        let exporter = try BurstExporter(workspace: scratch, output: output, count: jobs.count,
                                         preserveExisting: !options.presentsComparison)
        var files = [ComparisonFile]()
        var issue: String?
        for start in stride(from: 0, to: jobs.count, by: exporter.batchSize) {
            var batch = [ComparisonFile]()
            var failure: Error?
            for index in start..<min(start + exporter.batchSize, jobs.count) {
                let job = jobs[index]
                let title = job.title ?? "Level \(job.level)"
                DispatchQueue.main.async {
                    progress.int = 0
                    progress.levelStatus = options.presentsComparison ? "\(title)  ·  \(index + 1) of \(jobs.count)" : nil
                }
                do {
                    let file = try autoreleasepool {
                        let started = DispatchTime.now().uptimeNanoseconds
                        let key = BurstOutputKey(recipe: job.recipe, level: job.level, reference: reference)
                        let raw: MergedRAW
                        if let retained = cache.recommendation, retained.key == key,
                           let reference, prepared.dngs.indices.contains(reference) {
                            raw = MergedRAW(pixels: retained.raw.pixels, source: prepared.dngs[reference],
                                            filename: retained.raw.filename, white: retained.raw.white)
                            print("Reused measured RAW output.")
                            DispatchQueue.main.async {
                                progress.includes_conversion = false
                                progress.int = 100_000_000
                            }
                        } else {
                            raw = try processor().render(job.recipe, level: job.level, reference: reference, side: job.side,
                                                         keepSingleFusion: !options.presentsComparison, progress: progress)
                        }
                        let saved = try exporter.write(raw, level: job.level, title: job.title, side: job.side,
                                                       validateSource: validateSource)
                        let elapsed = Float(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000_000
                        print("Total processing time for", prepared.keys.count, "images: ", elapsed)
                        return saved
                    }
                    batch.append(file)
                } catch {
                    failure = error
                    break
                }
            }
            if let failure {
                if case AlignmentError.source_changed = failure { throw failure }
                if options.algorithmPair != nil { throw failure }
            }
            do { try exporter.finish(batch, progress: progress, into: &files) }
            catch { failure = error }
            if let failure {
                guard options.algorithmPair == nil, !files.isEmpty else { throw failure }
                issue = "Stopped before all candidates were completed. " + failureText(failure)
                break
            }
        }
        if options.presentsComparison { try validateSource() }
        try? fm.removeItem(at: scratch)
        if options.compareWithHQ { files.reverse() }
        return BurstResult(files: files, temporary: temporary, issue: issue)
    }

    private static func makeJobs(_ options: BurstOptions) -> [BurstJob] {
        let recipe = options.recipe
        if let pair = options.algorithmPair, let level = options.levels.first {
            return zip(pair, [ComparisonSide.a, .b]).map { BurstJob(level: level, recipe: $0, title: $1.rawValue, side: $1) }
        }
        if options.compareWithHQ, let level = options.levels.first {
            var original = recipe
            original.staticDetail = false
            if !recipe.staticDetail { original.algorithm = .hq }
            let name = recipe.algorithm.rawValue
            return [BurstJob(level: level, recipe: recipe, title: recipe.staticDetail ? name + " + static detail" : name),
                    BurstJob(level: level, recipe: original, title: recipe.staticDetail ? name : "Original HQ")]
        }
        return options.levels.map { BurstJob(level: $0, recipe: recipe) }
    }

    static func failureText(_ error: Error) -> String {
        switch error {
        case AlignmentError.invalid_reference: return "The reference must belong to this burst and preserve its shortest exposure. Analyze the selected files again."
        case AlignmentError.source_changed: return "A source RAW changed during or since analysis. Select the burst again and retry."
        case AlignmentError.invalid_static_detail_burst: return "Static detail requires at least three distinct Bayer frames with matching layout, calibrated sensor levels, and an aligned strength from 1 to 22."
        case AlignmentError.invalid_clean_burst: return "Clean background requires at least four distinct Bayer frames with matching color layout, valid sensor levels and a strength from 1 to 22."
        case AlignmentError.invalid_motion_burst: return "Motion-safe HQ requires at least two distinct Bayer frames with matching color layout, valid sensor levels and a strength from 1 to 22."
        case AlignmentError.unsupported_algorithm_pair: return "Comparing algorithms requires RAW frames with the same Bayer layout."
        case AlignmentError.less_than_two_images: return "Drop at least two RAW images from the same burst."
        case AlignmentError.inconsistent_extensions: return "All frames in a burst must have the same file format."
        case AlignmentError.inconsistent_resolutions: return "All frames in a burst must have the same resolution."
        case AlignmentError.inconsistent_mosaic: return "All RAW frames in a burst must have the same sensor color filter layout."
        case AlignmentError.missing_dng_converter: return "Install Adobe DNG Converter to process camera RAW formats other than DNG."
        case AlignmentError.conversion_failed: return "Adobe DNG Converter could not convert this file."
        case AlignmentError.non_bayer_exposure_bracketing: return "This sensor requires frames with the same exposure."
        case ImageIOError.load_error(let name): return "The RAW data could not be read for \(name). Use an unprocessed camera RAW or DNG."
        case ImageIOError.save_error: return "The DNG could not be written. Check available storage and the output folder."
        case ImageIOError.metal_error: return "The GPU could not allocate memory for this burst."
        default: return error.localizedDescription
        }
    }
}

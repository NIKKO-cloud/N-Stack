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

struct MergeRecipe: Encodable, Equatable {
    let algorithm: String
    let staticDetail: Bool
    let tile: String
    let search: String
    let exposure: String
    let bitDepth: String
    let postMergeGain: Bool

    var geometry: BurstGeometry {
        BurstGeometry(tile: tile, search: search, exposureOff: exposure == "Off")
    }
}

struct BurstGeometry: Equatable {
    let tile: String
    let search: String
    // For a uniform-exposure burst, Off also changes the sensor normalization.
    let exposureOff: Bool
}

struct BurstOptions {
    let levels: [Int]
    let staticDetail: Bool
    let compare: Bool
    let algorithm: String
    let tile: String
    let search: String
    let exposure: String
    let bitDepth: String
    var compareWithOriginal = true
    var referenceIndex: Int?
    var sourceFingerprint: String?
    var postMergeGain = true
    var algorithmPair: [MergeRecipe]?
    var compareWithHQ: Bool { compareWithOriginal && !compare && (staticDetail || ["Clean background", "Motion-safe HQ"].contains(algorithm)) }
    var presentsComparison: Bool { compare || compareWithHQ }

    var recipe: MergeRecipe { recipe(algorithm, detail: staticDetail) }

    func recipe(_ algorithm: String, detail: Bool) -> MergeRecipe {
        MergeRecipe(algorithm: algorithm, staticDetail: detail, tile: tile, search: search,
                    exposure: exposure, bitDepth: bitDepth, postMergeGain: postMergeGain)
    }
}

struct BurstOutputKey: Equatable {
    let recipe: MergeRecipe
    let level: Int
    let reference: Int?
}

// Accessed on BurstRun.queue. Retain the two most recently used geometries for the current burst.
final class BurstWorkCache {
    private var sources = [URL]()
    private var rawKeys = [String]()
    private var geometries = [(key: BurstGeometry, alignment: BurstAlignmentCache)]()
    private let textures = NSCache<NSString, ImageCacheWrapper>()
    private var pressured = false
    var recommendation: (key: BurstOutputKey, raw: MergedRAW)?
    var probeByteBudget: Int {
        pressured ? 0 : Int(min(256 * 1024 * 1024, ProcessInfo.processInfo.physicalMemory / 64))
    }

    init() {
        textures.totalCostLimit = Int(min(768 * 1024 * 1024, ProcessInfo.processInfo.physicalMemory / 16))
    }

    func select(_ inputs: [URL]) {
        guard sources != inputs else { return }
        discard()
        sources = inputs
    }

    func prepare(_ inputs: PreparedInputs) {
        guard rawKeys != inputs.keys else { return }
        discard()
        rawKeys = inputs.keys
    }

    func read(_ inputs: PreparedInputs) throws -> LoadedBurstImages {
        try load_images(inputs.dngs, keys: inputs.keys, textureCache: pressured ? nil : textures)
    }

    func intermediates(_ geometry: BurstGeometry, fusionReuse: PairFusionReuse = .none) -> BurstIntermediates {
        if pressured { return BurstIntermediates(fusionReuse: fusionReuse) }
        let entry: (key: BurstGeometry, alignment: BurstAlignmentCache)
        if let index = geometries.firstIndex(where: { $0.key == geometry }) {
            entry = geometries.remove(at: index)
        } else {
            if geometries.count == 2 { geometries.removeFirst() }
            entry = (geometry, BurstAlignmentCache(cachesPhaseIndices: true))
        }
        geometries.append(entry)
        return BurstIntermediates(alignment: entry.alignment, fusionReuse: fusionReuse)
    }

    func memoryPressure(_ event: DispatchSource.MemoryPressureEvent) {
        pressured = event.contains(.warning) || event.contains(.critical)
        if pressured { discard() }
    }

    func discard() {
        textures.removeAllObjects()
        rawKeys.removeAll()
        geometries.removeAll()
        recommendation = nil
        last_texture = nil
        last_settings = ""
    }
}

#if !ELECTRON_WORKER
extension BurstOptions {
    init(_ settings: AppSettings) {
        staticDetail = settings.supportsStaticDetail && settings.staticDetail
        compare = settings.compareLevels
        let single = settings.noise_reduction
        algorithm = ["Higher quality", "Clean background", "Motion-safe HQ"].contains(settings.merging_algorithm) ? settings.merging_algorithm : "Fast"
        let level = single.isFinite && (1...23).contains(single) ? Int(single.rounded()) : 13
        levels = compare ? settings.noiseRange.levels : [(algorithm == "Motion-safe HQ" || staticDetail) ? min(22, level) : level]
        tile = tile_size_dict[settings.tile_size] == nil ? "Medium" : settings.tile_size
        search = search_distance_dict[settings.search_distance] == nil ? "Medium" : settings.search_distance
        switch settings.exposure_control {
        case " Off": exposure = "Off"
        case " Linear (relative +1 EV)": exposure = "Linear1EV"
        case " Non-linear (target ±0 EV)": exposure = "Curve0EV"
        case " Non-linear (target +1 EV)": exposure = "Curve1EV"
        default: exposure = "LinearFullRange"
        }
        bitDepth = settings.output_bit_depth == "Scale to 16 bit" ? "16Bit" : "Native"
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

struct ComparisonFile: Identifiable {
    let url: URL
    let level: Int?
    var title: String? = nil
    var id: URL { url }
    var label: String { title ?? level.map { "Level \($0)" } ?? url.deletingPathExtension().lastPathComponent }
}

struct BurstResult {
    let files: [ComparisonFile]
    let temporary: BurstFiles
    let issue: String?
}

enum BurstRun {
    static let queue = DispatchQueue(label: "photo.burst.processing", qos: .userInitiated)
    static var outputDirectory: URL {
        FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("N Stack", isDirectory: true)
    }

    static func process(_ inputs: [URL], options: BurstOptions, progress: ProcessingProgress,
                        outputDirectory: URL = outputDirectory, cache: BurstWorkCache? = nil) throws -> BurstResult {
        guard inputs.count >= 2 else { throw AlignmentError.less_than_two_images }
        cache?.select(inputs)
        let temporary = try BurstFiles()
        let fileManager = FileManager.default
        let scratch = temporary.root.appendingPathComponent("Conversion", isDirectory: true)
        let output = options.presentsComparison ? temporary.root.appendingPathComponent("Candidates", isDirectory: true) : outputDirectory
        try fileManager.createDirectory(at: scratch, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: output, withIntermediateDirectories: true)
        defer {
            if options.presentsComparison {
                if cache == nil { textureCache.removeAllObjects() }
                last_texture = nil
                last_settings = ""
            }
        }

        let prepared = try RawInputCache.prepare(inputs, in: scratch, progress: progress)
        cache?.prepare(prepared)
        if let expected = options.sourceFingerprint, expected != prepared.fingerprint { throw AlignmentError.invalid_reference }
        let pair = options.algorithmPair
        let fusionReuse = reusableFusion(pair)
        let reuseIntermediates = pair != nil || options.levels.count > 1
            || options.algorithm == "Motion-safe HQ" || options.staticDetail
        var shared: BurstIntermediates?
        var currentGeometry: BurstGeometry?
        var pairedImages: LoadedBurstImages?
        var referenceIndex = options.referenceIndex
        var cleanForPair: BackgroundCleaner?
        var files = [ComparisonFile]()
        var issue: String?
        var jobs = options.levels.map { (level: $0, recipe: options.recipe, title: Optional<String>.none) }
        if let pair, pair.contains(where: { $0.algorithm == "Clean background" }), Set(prepared.keys).count < 4 {
            throw AlignmentError.invalid_clean_burst
        }
        if let pair, let level = options.levels.first {
            let images = try cache?.read(prepared) ?? load_images(prepared.dngs, keys: prepared.keys, textureCache: textureCache)
            guard hasMatchingBayerLayout(images) else { throw AlignmentError.unsupported_algorithm_pair }
            pairedImages = images
            if pair.contains(where: { $0.algorithm == "Clean background" }) {
                let exposure = burstExposure(images)
                let cleaner = try BackgroundCleaner(images, urls: prepared.dngs, mode: .guided,
                                                   exposure: exposure.bias, defaultReference: exposure.reference)
                cleanForPair = cleaner
                // Both algorithms work in the frame chosen by the cleanup method.
                referenceIndex = cleaner.reference
            }
            jobs = zip(pair, ["A", "B"]).map { (level, $0.0, $0.1) }
        } else if options.compareWithHQ, let level = options.levels.first {
            if options.staticDetail {
                jobs = [(level, options.recipe, options.algorithm + " + static detail"),
                        (level, options.recipe(options.algorithm, detail: false), options.algorithm)]
            } else {
                jobs = [(level, options.recipe, options.algorithm),
                        (level, options.recipe("Higher quality", detail: false), "Original HQ")]
            }
        }
        let grouped = jobs.count > 1 && fileManager.fileExists(atPath: RawInputCache.converter.path)
        let drafts = grouped ? scratch.appendingPathComponent("Drafts", isDirectory: true) : output
        if grouped { try fileManager.createDirectory(at: drafts, withIntermediateDirectories: false) }
        // Keep the temporary footprint bounded while amortizing the Adobe
        // process launch over several independently rendered DNGs.
        let batchSize = grouped ? 4 : 1
        for start in stride(from: 0, to: jobs.count, by: batchSize) {
            var batch = [ComparisonFile]()
            var failure: Error?
            for index in start..<min(start + batchSize, jobs.count) {
                let job = jobs[index]
                let level = job.level
                let recipe = job.recipe
                let title = job.title ?? "Level \(level)"
                DispatchQueue.main.async {
                    progress.int = 0
                    progress.levelStatus = options.presentsComparison ? "\(title)  ·  \(index + 1) of \(jobs.count)" : nil
                }
                do {
                    let geometry = recipe.geometry
                    if geometry != currentGeometry {
                        let hotPixels = currentGeometry?.exposureOff == geometry.exposureOff ? shared?.hotPixels : nil
                        currentGeometry = geometry
                        shared = cache?.intermediates(geometry, fusionReuse: fusionReuse)
                            ?? (reuseIntermediates ? BurstIntermediates(fusionReuse: fusionReuse) : nil)
                        shared?.images = pairedImages
                        shared?.hotPixels = hotPixels
                    }
                    if recipe.algorithm == "Clean background", let images = pairedImages, let anchor = referenceIndex,
                       shared?.cleaner?.mode != .guided {
                        shared?.cleaner = try cleanForPair ?? BackgroundCleaner(images, urls: prepared.dngs, mode: .guided,
                            exposure: burstExposure(images).bias, defaultReference: anchor, fixedReference: anchor)
                        cleanForPair = nil
                    }
                    let outputKey = BurstOutputKey(recipe: recipe, level: level, reference: referenceIndex)
                    let retained: MergedRAW?
                    if let stored = cache?.recommendation, stored.key == outputKey, let referenceIndex,
                       prepared.dngs.indices.contains(referenceIndex) {
                        retained = MergedRAW(pixels: stored.raw.pixels, source: prepared.dngs[referenceIndex],
                                             filename: stored.raw.filename, white: stored.raw.white)
                    } else {
                        retained = nil
                    }
                    if let cache, retained == nil, shared?.images == nil { shared?.images = try cache.read(prepared) }
                    // DNG sources can be edited in place while their metadata is read.
                    let validateSource: (() throws -> Void)? = retained == nil ? nil : {
                        guard RawInputCache.matches(inputs, prepared: prepared) else { throw AlignmentError.invalid_reference }
                    }
                    let url = try autoreleasepool {
                        try perform_denoising(inputs: prepared, progress: progress, merging_algorithm: recipe.algorithm,
                                              tile_size: recipe.tile, search_distance: recipe.search, noise_reduction: Double(level),
                                              exposure_control: recipe.exposure, output_bit_depth: recipe.bitDepth,
                                              out_dir: drafts.path, workspace: scratch, cacheMergedTexture: !options.presentsComparison,
                                              shared: shared, staticDetail: recipe.staticDetail, postMergeGain: recipe.postMergeGain,
                                              referenceIndex: referenceIndex, convertOutput: !grouped, retained: retained,
                                              outputSuffix: pair == nil ? "" : "_" + title,
                                              validateSource: validateSource)
                    }
                    batch.append(ComparisonFile(url: url, level: level, title: job.title))
                } catch {
                    failure = error
                    break
                }
            }
            if pair != nil, let failure { throw failure }
            if grouped && !batch.isEmpty {
                DispatchQueue.main.async { progress.finishingOutputs = true }
                do { try finish(batch, scratch: scratch, output: output, files: &files) }
                catch { failure = error }
                DispatchQueue.main.async { progress.finishingOutputs = false }
            } else {
                files.append(contentsOf: batch)
            }
            if let failure {
                guard options.algorithmPair == nil, !files.isEmpty else { throw failure }
                issue = "Stopped before all candidates were completed. " + failureText(failure)
                break
            }
        }
        if options.algorithmPair != nil, !RawInputCache.matches(inputs, prepared: prepared) {
            throw AlignmentError.invalid_reference
        }
        try? fileManager.removeItem(at: scratch)
        if options.compareWithHQ { files.reverse() }
        return BurstResult(files: files, temporary: temporary, issue: issue)
    }

    private static func reusableFusion(_ pair: [MergeRecipe]?) -> PairFusionReuse {
        guard let pair, pair.count == 2 else { return .none }
        let a = pair[0], b = pair[1]
        guard a.geometry == b.geometry, a.staticDetail == b.staticDetail, a.postMergeGain == b.postMergeGain
        else { return .none }
        if a.algorithm == b.algorithm { return .beforeOutput }
        if Set([a.algorithm, b.algorithm]) == ["Higher quality", "Motion-safe HQ"] { return .beforeMotionProtection }
        return .none
    }

    private static func finish(_ batch: [ComparisonFile], scratch: URL, output: URL,
                               files: inout [ComparisonFile]) throws {
        let fm = FileManager.default
        let converted = scratch.appendingPathComponent("Converted-" + UUID().uuidString, isDirectory: true)
        defer { try? fm.removeItem(at: converted) }
        let compatible: [URL]
        do {
            compatible = try convertDNGOutputs(batch.map(\.url), to: converted)
        } catch {
            guard batch.count > 1 else { throw error }
            // On failure, discard the unverified batch and recover the valid
            // prefix one file at a time in fresh staging directories.
            try? fm.removeItem(at: converted)
            for candidate in batch {
                try finish([candidate], scratch: scratch, output: output, files: &files)
            }
            return
        }
        for (candidate, staged) in zip(batch, compatible) {
            let destination = output.appendingPathComponent(staged.lastPathComponent)
            try publishDNG(staged, at: destination)
            files.append(ComparisonFile(url: destination, level: candidate.level, title: candidate.title))
            try? fm.removeItem(at: candidate.url)
        }
    }

    static func failureText(_ error: Error) -> String {
        switch error {
        case AlignmentError.invalid_reference: return "The reference must belong to this burst and preserve its shortest exposure. Analyze the selected files again."
        case AlignmentError.invalid_static_detail_burst: return "Static detail requires at least three distinct Bayer frames with matching layout, calibrated sensor levels, and an aligned strength from 1 to 22."
        case AlignmentError.invalid_clean_burst: return "Clean background requires at least four distinct Bayer frames with matching color layout, valid sensor levels and a strength from 1 to 22."
        case AlignmentError.invalid_motion_burst: return "Motion-safe HQ requires at least two distinct Bayer frames with matching color layout, valid sensor levels and a strength from 1 to 22."
        case AlignmentError.unsupported_algorithm_pair: return "Comparing algorithms requires RAW frames with the same Bayer layout."
        case AlignmentError.less_than_two_images: return "Drop at least two RAW images from the same burst."
        case AlignmentError.inconsistent_extensions: return "All frames in a burst must have the same file format."
        case AlignmentError.inconsistent_resolutions: return "All frames in a burst must have the same resolution."
        case AlignmentError.missing_dng_converter: return "Install Adobe DNG Converter to process camera RAW formats other than DNG."
        case AlignmentError.conversion_failed: return "Adobe DNG Converter could not convert this file."
        case AlignmentError.non_bayer_exposure_bracketing: return "This sensor requires frames with the same exposure."
        case ImageIOError.load_error: return "The RAW data could not be read. Use unprocessed camera RAW or DNG files."
        case ImageIOError.save_error: return "The DNG could not be written. Check available storage and the output folder."
        case ImageIOError.metal_error: return "The GPU could not allocate memory for this burst."
        default: return error.localizedDescription
        }
    }
}

import Foundation
import Metal

struct MergedRAW {
    let pixels: MTLTexture
    let source: URL
    let filename: String
    let white: Int32
}

private struct SensorLevels {
    let white: [Int]
    let black: [[Int]]
    let color: [[Double]]
    let exposureTimes: [Double]

    init(_ images: LoadedBurstImages, uncalibrated: Bool) {
        if uncalibrated {
            white = Array(repeating: -1, count: images.whiteLevels.count)
            black = Array(repeating: Array(repeating: -1, count: images.mosaicWidth * images.mosaicWidth),
                          count: images.blackLevels.count)
            color = Array(repeating: Array(repeating: -1, count: images.colorFactors[0].count),
                          count: images.colorFactors.count)
            exposureTimes = Array(repeating: -1, count: images.exposureTimes.count)
        } else {
            white = images.whiteLevels
            black = images.blackLevels
            color = images.colorFactors
            exposureTimes = images.exposureTimes
        }
    }
}

private struct FusionPlan {
    let key: FusionKey
    let exposure: ExposureControl
    let bitDepth: OutputBitDepth
    let explicitReference: Int?
    let cleaner: BackgroundCleaner?
}

// One job or set of candidates using the same decoded RAW revision.
final class BurstFusion {
    private struct CleanerKey: Equatable {
        let geometry: BurstGeometry
        let recovery: BackgroundRecovery
        let reference: Int
        let staticDetail: Bool
    }

    private let raw: RawBurst
    private let cache: BurstWorkCache
    private let pair: PairFusionCache?
    private var initialCleaner: BackgroundCleaner?
    private var pairReference: Int?
    private var cleaner: (key: CleanerKey, instance: BackgroundCleaner)?
    private var hotPixels: (uncalibrated: Bool, texture: MTLTexture)?

    init(_ raw: RawBurst, cache: BurstWorkCache, pair: [MergeRecipe]? = nil) {
        self.raw = raw
        self.cache = cache
        self.pair = PairFusionCache(pair)
    }

    func comparisonReference(using recipes: [MergeRecipe], selected: Int?) throws -> Int? {
        guard recipes.contains(where: { $0.algorithm == .clean }) else { return selected }
        let anchor = try BackgroundCleaner(raw.images, urls: raw.inputs.dngs, mode: .guided,
                                           exposure: raw.exposure.bias, defaultReference: raw.exposure.reference)
        initialCleaner = anchor
        pairReference = anchor.reference
        return anchor.reference
    }

    func render(_ recipe: MergeRecipe, level: Int, reference: Int? = nil,
                side: ComparisonSide? = nil, recovery: BackgroundRecovery = .off,
                keepSingleFusion: Bool = false, progress: ProcessingProgress) throws -> MergedRAW {
        DispatchQueue.main.async {
            progress.includes_conversion = false
            progress.int += 20_000_000
        }
        let plan = try makePlan(recipe, level: level, reference: reference, recovery: recovery, progress: progress)
        let levels = SensorLevels(raw.images, uncalibrated: plan.key.geometry.uncalibrated)
        DispatchQueue.main.async { progress.int += 10_000_000 }
        let started = DispatchTime.now().uptimeNanoseconds
        let fused = try fuse(plan, levels: levels, side: side, keepSingleFusion: keepSingleFusion, progress: progress)
        let result = encodeRAW(fused, plan: plan, levels: levels)
        print("Time to align+merge all images: ", Float(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000_000)
        DispatchQueue.main.async { progress.int += 10_000_000 }
        return result
    }

    private func makePlan(_ recipe: MergeRecipe, level: Int, reference: Int?, recovery: BackgroundRecovery,
                          progress: ProcessingProgress) throws -> FusionPlan {
        let images = raw.images
        let exposure = raw.exposure
        let bayer = images.mosaicWidth == 2
        var anchor = exposure.reference
        if let reference {
            guard images.textures.indices.contains(reference),
                  exposure.uniform || exposure.bias[reference] == exposure.bias.min() else {
                throw AlignmentError.invalid_reference
            }
            anchor = reference
        }

        let mode = recipe.algorithm.recovery(recovery)
        if recipe.staticDetail {
            guard recipe.algorithm.supportsStaticDetail, [.off, .motion, .anchorOnly].contains(mode),
                  images.textures.count >= 3 else { throw AlignmentError.invalid_static_detail_burst }
        }
        if mode != .off || recipe.staticDetail {
            let minimumFrames: Int
            switch mode {
            case .off: minimumFrames = 3
            case .motion: minimumFrames = 2
            default: minimumFrames = 4
            }
            guard hasMatchingBayerLayout(images), (1...22).contains(level),
                  images.textures.count >= minimumFrames, Set(raw.inputs.keys).count == images.textures.count
            else { throw recipe.staticDetail ? AlignmentError.invalid_static_detail_burst : mode.invalidBurst }
        }
        guard bayer || exposure.uniform else { throw AlignmentError.non_bayer_exposure_bracketing }

        var outputExposure = recipe.exposure
        if !bayer, outputExposure != .off {
            DispatchQueue.main.async { progress.show_nonbayer_exposure_alert = true }
            outputExposure = .off
        }
        var bitDepth = recipe.bitDepth
        if bitDepth == .sixteenBit && (!bayer || outputExposure == .off) {
            DispatchQueue.main.async {
                if bayer { progress.show_exposure_bit_depth_alert = true }
                else { progress.show_nonbayer_bit_depth_alert = true }
            }
            bitDepth = .native
        }
        let geometry = BurstGeometry(tile: recipe.tile, search: recipe.search,
                                     uncalibrated: outputExposure == .off && exposure.uniform)
        let activeCleaner = try cleaner(for: CleanerKey(geometry: geometry, recovery: mode, reference: anchor,
                                                        staticDetail: recipe.staticDetail))
        let wantsHQ = recipe.algorithm != .fast || activeCleaner != nil
        if wantsHQ && !bayer {
            DispatchQueue.main.async { progress.show_nonbayer_hq_alert = true }
        }
        let method: FusionMethod = level == 23 ? .average : wantsHQ && bayer ? .frequency : .spatial
        let key = FusionKey(geometry: geometry, reference: activeCleaner?.reference ?? anchor, level: level,
                            method: method, recovery: mode, staticDetail: recipe.staticDetail,
                            postMergeGain: method == .frequency ? recipe.postMergeGain : true)
        return FusionPlan(key: key, exposure: outputExposure, bitDepth: bitDepth, explicitReference: reference,
                          cleaner: activeCleaner)
    }

    private func cleaner(for key: CleanerKey) throws -> BackgroundCleaner? {
        guard key.recovery != .off || key.staticDetail else { return nil }
        if let cleaner, cleaner.key == key { return cleaner.instance }
        let instance: BackgroundCleaner
        if key.recovery == .guided, let anchor = initialCleaner {
            instance = anchor
            initialCleaner = nil
        } else {
            instance = try BackgroundCleaner(raw.images, urls: raw.inputs.dngs, mode: key.recovery,
                                             exposure: raw.exposure.bias, defaultReference: key.reference,
                                             fixedReference: key.recovery == .guided ? pairReference : nil)
        }
        cleaner = (key, instance)
        return instance
    }

    private func fuse(_ plan: FusionPlan, levels: SensorLevels, side: ComparisonSide?, keepSingleFusion: Bool,
                      progress: ProcessingProgress) throws -> MTLTexture {
        let key = plan.key
        let reused = pair?.take(for: key, side: side)
        if let reused, pair?.stage == .complete {
            print("Reused merged RAW before applying output settings.")
            DispatchQueue.main.async { progress.int += 80_000_000 }
            return reused.texture
        }
        if keepSingleFusion, let previous = cache.copySingleFusion(for: key, inputs: raw.inputs) {
            DispatchQueue.main.async { progress.int += 80_000_000 }
            return previous
        }
        let images = raw.images
        let reference = key.reference
        let input = images.textures[reference]
        let weights = try hotPixelWeights(input, key: key, levels: levels)
        let final: MTLTexture
        if let reused, let padding = reused.padding {
            final = reused.texture
            plan.cleaner?.geometry.padding = padding
            plan.cleaner?.geometry.fields = reused.fields
            print("Reused HQ fusion for the algorithm pair.")
            DispatchQueue.main.async { progress.int += 80_000_000 }
        } else {
            final = try fusionTexture(like: input, format: .r32Float, label: "Final Texture")
            fill_with_zeros(final)
            try alignAndMerge(to: final, key: key, cleaner: plan.cleaner, levels: levels, hotPixels: weights,
                              side: side, progress: progress)
        }
        if let cleaner = plan.cleaner, ![.off, .guideOnly, .anchorOnly].contains(cleaner.mode) {
            try cleaner.apply(to: final, hotPixels: weights)
        }
        pair?.save(final, key: key, side: side, at: .complete)
        if keepSingleFusion { cache.keepSingleFusion(final, key: key, inputs: raw.inputs) }
        return final
    }

    private func alignAndMerge(to final: MTLTexture, key: FusionKey, cleaner: BackgroundCleaner?, levels: SensorLevels,
                               hotPixels: MTLTexture, side: ComparisonSide?, progress: ProcessingProgress) throws {
        let images = raw.images
        let exposure = raw.exposure
        let strength = Double(key.level)
        let geometry = key.geometry
        let reference = key.reference
        switch key.method {
        case .average:
            try calculate_temporal_average(progress: progress, mosaic_pattern_width: images.mosaicWidth,
                exposure_bias: exposure.bias, white_level: levels.white[reference], black_level: levels.black,
                uniform_exposure: exposure.uniform, color_factors: levels.color, textures: images.textures,
                hotpixel_weight_texture: hotPixels, final_texture: final)
        case .spatial:
            let alignment = cache.alignment(for: geometry, inputs: raw.inputs)
            try align_merge_spatial_domain(progress: progress, ref_idx: reference, mosaic_pattern_width: images.mosaicWidth,
                search_distance: geometry.search.search, tile_size: geometry.tile.tile, noise_reduction: strength,
                uniform_exposure: exposure.uniform, exposure_bias: exposure.bias, black_level: levels.black,
                color_factors: levels.color, textures: images.textures, hotpixel_weight_texture: hotPixels,
                final_texture: final, alignmentCache: alignment)
        case .frequency:
            let alignment = cache.alignment(for: geometry, inputs: raw.inputs)
            let motionGeometry = cleaner?.geometry ?? (side == .a && pair?.stage == .beforeMotion ? CleanGeometry() : nil)
            try align_merge_frequency_domain(progress: progress, ref_idx: reference, mosaic_pattern_width: images.mosaicWidth,
                search_distance: geometry.search.search, tile_size: geometry.tile.tile, noise_reduction: strength,
                uniform_exposure: exposure.uniform, exposure_bias: exposure.bias, white_level: levels.white[reference],
                black_level: levels.black, color_factors: levels.color, textures: images.textures,
                hotpixel_weight_texture: hotPixels, final_texture: final, alignmentCache: alignment,
                geometry: motionGeometry, cleaner: cleaner, staticDetail: key.staticDetail, postMergeGain: key.postMergeGain)
            pair?.save(final, key: key, side: side, at: .beforeMotion, geometry: motionGeometry)
        }
    }

    private func hotPixelWeights(_ image: MTLTexture, key: FusionKey, levels: SensorLevels) throws -> MTLTexture {
        let reuse = key.method != .average
        if reuse, let hotPixels, hotPixels.uncalibrated == key.geometry.uncalibrated { return hotPixels.texture }
        let texture = try fusionTexture(like: image, format: .r16Float, label: "Hotpixel weight texture")
        fill_with_zeros(texture)
        find_hotpixels(raw.images.textures, texture, levels.black, levels.exposureTimes, Double(key.level),
                       raw.images.mosaicWidth)
        if reuse { hotPixels = (key.geometry.uncalibrated, texture) }
        return texture
    }

    private func fusionTexture(like image: MTLTexture, format: MTLPixelFormat, label: String) throws -> MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: image.width,
                                                                   height: image.height, mipmapped: false)
        descriptor.usage = [.shaderRead, .shaderWrite]
        descriptor.storageMode = .private
        guard let texture = device.makeTexture(descriptor: descriptor) else { throw ImageIOError.metal_error }
        texture.label = label
        return texture
    }

    // Exposure and quantization mutate the output, after the fusion cache boundary.
    private func encodeRAW(_ final: MTLTexture, plan: FusionPlan, levels: SensorLevels) -> MergedRAW {
        let key = plan.key
        let mosaic = raw.images.mosaicWidth
        let ref = key.reference
        if mosaic == 2 && plan.exposure != .off {
            correct_exposure(final, levels.white[ref], levels.black, plan.exposure.rawValue, raw.exposure.bias,
                             raw.exposure.uniform, levels.color, ref, mosaic)
        }
        let scaled = plan.bitDepth == .sixteenBit
        let factor = scaled ? Int(pow(2.0, 16.0 - ceil(log2(Double(levels.white[ref])))) + 0.5) : 1
        let white = min(65535, factor * levels.white[ref])
        let pixels = convert_float_to_uint16(final, levels.white[ref] == -1 ? 1000000 : white, levels.black[ref], factor, mosaic)
        let source = raw.inputs.dngs[ref]
        var suffix = key.method == .average ? "_merged_avg" : "_merged_\(key.method == .frequency ? "q" : "f")\(key.level)"
        if key.recovery != .off { suffix += "_" + key.recovery.rawValue }
        if key.staticDetail { suffix += "_static-detail" }
        if !key.postMergeGain { suffix += "_no-gain" }
        if let reference = plan.explicitReference { suffix += "_ref" + String(reference + 1) }
        switch plan.exposure {
        case .off: break
        case .fullRange: suffix += "_l0"
        case .linearPlusOne: suffix += "_l1"
        case .curve: suffix += "_nl0"
        case .curvePlusOne: suffix += "_nl1"
        }
        return MergedRAW(pixels: pixels, source: source, filename: source.deletingPathExtension().lastPathComponent + suffix + ".dng",
                         white: scaled ? Int32(white) : -1)
    }
}

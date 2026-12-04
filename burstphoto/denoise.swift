import Foundation
import SwiftUI


// possible error types during the alignment
enum AlignmentError: Error {
    case less_than_two_images
    case inconsistent_extensions
    case inconsistent_resolutions
    case conversion_failed
    case invalid_reference
    case invalid_clean_burst
    case invalid_static_detail_burst
    case invalid_motion_burst
    case unsupported_algorithm_pair
    case missing_dng_converter
    case non_bayer_exposure_bracketing
}


// all the relevant information about image tiles in a single struct
struct TileInfo {
    var tile_size: Int
    var tile_size_merge: Int
    var search_dist: Int
    var n_tiles_x: Int
    var n_tiles_y: Int
    var n_pos_1d: Int
    var n_pos_2d: Int
}

// class to store the progress of the align+merge
class ProcessingProgress: ObservableObject {
    @Published var int = 0
    @Published var levelStatus: String?
    @Published var finishingOutputs = false
    @Published var includes_conversion = false
    @Published var show_nonbayer_hq_alert = false
    @Published var show_nonbayer_exposure_alert = false
    @Published var show_nonbayer_bit_depth_alert = false
    @Published var show_exposure_bit_depth_alert = false
}

// set up Metal device
let device = MTLCreateSystemDefaultDevice()!
let command_queue = device.makeCommandQueue()!
#if ELECTRON_WORKER
let mfl = WorkerMetal.library(for: device)
#else
let mfl = device.makeDefaultLibrary()!
#endif

// Must use NSString and not String since NSCache needs classes.
let textureCache = NSCache<NSString, ImageCacheWrapper>()

// These values are used to cache the final texture so that a lot of intermediary work can be skipped if
// the only things that were changed between runs is the exposure control and the output bit-depth.
// Both of those things are a post-processing step.
var last_texture: MTLTexture? = nil
var last_settings: String = ""

let tile_size_dict = [
    "Small":  16,
    "Medium": 32,
    "Large":  64,
]

let search_distance_dict = [
    "Small":  128,
    "Medium":  64,
    "Large":   32,
]


func burstExposure(_ images: LoadedBurstImages) -> (uniform: Bool, bias: [Int], reference: Int) {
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

struct MergedRAW {
    let pixels: MTLTexture
    let source: URL
    let filename: String
    let white: Int32
}

private func copyPairBase(_ source: MTLTexture, to destination: MTLTexture) throws {
    guard let command = command_queue.makeCommandBuffer(), let copy = command.makeBlitCommandEncoder()
    else { throw ImageIOError.metal_error }
    destination.label = source.label
    copy.copy(from: source, to: destination)
    copy.endEncoding()
    command.commit()
}

/// Main function of the burst photo app.
func renderBurstRAW(inputs: PreparedInputs, progress: ProcessingProgress, merging_algorithm: String = "Fast", tile_size: String = "Medium", search_distance: String = "Medium", noise_reduction: Double = 13.0, exposure_control: String = "LinearFullRange", output_bit_depth: String = "Native", cacheMergedTexture: Bool = true, shared: BurstIntermediates? = nil, recovery: BackgroundRecovery = .off, staticDetail: Bool = false, postMergeGain: Bool = true, referenceIndex: Int? = nil) throws -> MergedRAW {
    // Maximum size for the caches
    let textureCacheMaxSizeMB: Double = min(10_000.0,
                                            0.15 * Double(ProcessInfo.processInfo.physicalMemory) / 1000.0 / 1000.0)
    textureCache.totalCostLimit = Int(textureCacheMaxSizeMB * 1_000_000)
    
    // measure execution time
    let t0 = DispatchTime.now().uptimeNanoseconds
    var t = t0
    
    let dng_urls = inputs.dngs
    guard dng_urls.count >= 2, inputs.keys.count == dng_urls.count else { throw AlignmentError.less_than_two_images }
    DispatchQueue.main.async { progress.includes_conversion = false }

    // load images
    t = DispatchTime.now().uptimeNanoseconds
    print("Loading images...")
    let images: LoadedBurstImages
    if let cached = shared?.images {
        images = cached
    } else {
        images = try load_images(dng_urls, keys: inputs.keys, textureCache: textureCache)
        shared?.images = images
    }
    var (textures, mosaic_pattern_width, white_level, black_level, exposure_bias, ISO_exposure_time, color_factors, _) = images
    print("Time to load all images: ", Float(DispatchTime.now().uptimeNanoseconds - t) / 1_000_000_000)
    t = DispatchTime.now().uptimeNanoseconds
    DispatchQueue.main.async { progress.int += 20_000_000 }
    
    let exposure = burstExposure(images)
    let uniform_exposure = exposure.uniform
    exposure_bias = exposure.bias
    var ref_idx = exposure.reference
    if let selected = referenceIndex {
        guard textures.indices.contains(selected), uniform_exposure || exposure_bias[selected] == exposure_bias.min() else {
            throw AlignmentError.invalid_reference
        }
        ref_idx = selected
    }
    let requestedRecovery: BackgroundRecovery
    switch merging_algorithm {
    case "Clean background": requestedRecovery = .guided
    case "Motion-safe HQ": requestedRecovery = .motion
    default: requestedRecovery = recovery
    }
    if staticDetail {
        guard ["Higher quality", "Motion-safe HQ"].contains(merging_algorithm),
              [.off, .motion, .anchorOnly].contains(requestedRecovery), textures.count >= 3
        else { throw AlignmentError.invalid_static_detail_burst }
    }
    if requestedRecovery != .off || staticDetail {
        let minimumFrames: Int
        switch requestedRecovery {
        case .off: minimumFrames = 3 // A third observation is needed to check the alignment.
        case .motion: minimumFrames = 2
        default: minimumFrames = 4
        }
        guard hasMatchingBayerLayout(images), (1...22).contains(noise_reduction),
              textures.count >= minimumFrames, Set(inputs.keys).count == textures.count
        else {
            if staticDetail { throw AlignmentError.invalid_static_detail_burst }
            throw requestedRecovery.invalidBurst
        }
    }
    let clean: BackgroundCleaner?
    if requestedRecovery == .off && !staticDetail { clean = nil }
    else if let cached = shared?.cleaner, cached.mode == requestedRecovery { clean = cached }
    else {
        clean = try BackgroundCleaner(images, urls: dng_urls, mode: requestedRecovery, exposure: exposure_bias, defaultReference: ref_idx)
        shared?.cleaner = clean
    }
    if let clean = clean { ref_idx = clean.reference }
    // check for non-Bayer sensors that the exposure of images is uniform
    if (!uniform_exposure && mosaic_pattern_width != 2) {throw AlignmentError.non_bayer_exposure_bracketing}
    
    // if user has selected a value different than "Off" for exposure control but has a non-Bayer sensor, warn them that exposure control = "Off" will be used instead
    var exposure_control = exposure_control
    if uniform_exposure && exposure_control != "Off" && mosaic_pattern_width != 2 {
        DispatchQueue.main.async { progress.show_nonbayer_exposure_alert = true }
        exposure_control = "Off"
    }
    
    // if exposure control = "Off" and uniform exposure, set black level and white level to -1
    if exposure_control == "Off" && uniform_exposure {
        white_level         = Array(repeating: -1, count: white_level.count)
        black_level         = Array(repeating: Array(repeating: -1, count: mosaic_pattern_width*mosaic_pattern_width), count: black_level.count)
        color_factors       = Array(repeating: Array(repeating: -1.0, count: color_factors[0].count), count: color_factors.count)
        ISO_exposure_time   = Array(repeating: -1.0, count: ISO_exposure_time.count)
    }
    
    // if user has selected the "higher quality" algorithm but has a non-Bayer sensor, warn them the "Fast" algorithm will be used instead
    var merging_algorithm = clean == nil ? merging_algorithm : "Higher quality"
    if merging_algorithm == "Higher quality" && mosaic_pattern_width != 2 {
        DispatchQueue.main.async { progress.show_nonbayer_hq_alert = true }
        merging_algorithm = "Fast"
    }

    // if user has selected the "16Bit" output bit depth but has a non-Bayer sensor, warn them the "Native" output bit depth will be used instead
    var output_bit_depth = output_bit_depth
    if output_bit_depth == "16Bit" && mosaic_pattern_width != 2 {
     DispatchQueue.main.async { progress.show_nonbayer_bit_depth_alert = true }
     output_bit_depth = "Native"
    }

    // if user has selected the "16Bit" output bit depth but exposure control set to "Off", warn them the "Native" output bit depth will be used instead
    if output_bit_depth == "16Bit" && exposure_control == "Off" {
     DispatchQueue.main.async { progress.show_exposure_bit_depth_alert = true }
     output_bit_depth = "Native"
    }
      
    let final_texture: MTLTexture
    let skipsHQGain = !postMergeGain && merging_algorithm == "Higher quality" && noise_reduction != 23
    let current_settings = String(exposure_control == "Off" && uniform_exposure) + merging_algorithm + String(noise_reduction) + tile_size + String(search_distance) + requestedRecovery.rawValue + String(ref_idx) + inputs.keys.joined(separator: ".") + (staticDetail ? "-static-detail" : "") + (skipsHQGain ? "-no-gain" : "")
    let fusionReuse = shared?.fusionReuse ?? .none
    if let shared, fusionReuse == .beforeOutput, let base = shared.pairBase {
        final_texture = base
        shared.pairBase = nil
        print("Reused merged RAW before applying output settings.")
        DispatchQueue.main.async { progress.int += 80_000_000 }
    } else if fusionReuse == .none, let cached = last_texture, last_settings == current_settings {
        final_texture = copy_texture(cached)
        DispatchQueue.main.async { progress.int += Int(80_000_000) }
    } else {
        
        // use a 32 bit float as final image
        let final_texture_descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r32Float, width: textures[ref_idx].width, height: textures[ref_idx].height, mipmapped: false)
        final_texture_descriptor.usage = [.shaderRead, .shaderWrite]
        final_texture_descriptor.storageMode = .private
        let reusedHQ = shared?.hqPadding == nil ? nil : shared?.pairBase
        guard let allocated = reusedHQ ?? device.makeTexture(descriptor: final_texture_descriptor) else { throw ImageIOError.metal_error }
        final_texture = allocated
        final_texture.label = "Final Texture"
        if reusedHQ == nil { fill_with_zeros(final_texture) }
        
        let hotpixel_weight_texture: MTLTexture
        if noise_reduction != 23, let cached = shared?.hotPixels {
            hotpixel_weight_texture = cached
        } else {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r16Float, width: final_texture.width,
                                                                      height: final_texture.height, mipmapped: false)
            descriptor.usage = [.shaderRead, .shaderWrite]
            descriptor.storageMode = .private
            guard let weights = device.makeTexture(descriptor: descriptor) else { throw ImageIOError.metal_error }
            weights.label = "Hotpixel weight texture"
            fill_with_zeros(weights)
            find_hotpixels(textures, weights, black_level, ISO_exposure_time, noise_reduction, mosaic_pattern_width)
            if noise_reduction != 23 { shared?.hotPixels = weights }
            hotpixel_weight_texture = weights
        }

        if noise_reduction == 23.0 {
            try calculate_temporal_average(progress: progress, mosaic_pattern_width: mosaic_pattern_width, exposure_bias: exposure_bias, white_level: white_level[ref_idx], black_level: black_level, uniform_exposure: uniform_exposure, color_factors: color_factors, textures: textures, hotpixel_weight_texture: hotpixel_weight_texture, final_texture: final_texture)
        } else if merging_algorithm == "Higher quality" {
            if let shared, reusedHQ != nil, let padding = shared.hqPadding {
                clean?.geometry.padding = padding
                clean?.geometry.fields = shared.hqMotionFields
                shared.pairBase = nil
                shared.hqMotionFields.removeAll()
                print("Reused HQ fusion for the algorithm pair.")
                DispatchQueue.main.async { progress.int += 80_000_000 }
            } else {
                try align_merge_frequency_domain(progress: progress, ref_idx: ref_idx, mosaic_pattern_width: mosaic_pattern_width, search_distance: search_distance_dict[search_distance]!, tile_size: tile_size_dict[tile_size]!, noise_reduction: noise_reduction, uniform_exposure: uniform_exposure, exposure_bias: exposure_bias, white_level: white_level[ref_idx], black_level: black_level, color_factors: color_factors, textures: textures, hotpixel_weight_texture: hotpixel_weight_texture, final_texture: final_texture, shared: shared, cleaner: clean, staticDetail: staticDetail, postMergeGain: postMergeGain)
                // Motion protection and exposure adjustment mutate the result.
                if let shared, shared.sharesHQBase, shared.hqPadding != nil,
                   let base = device.makeTexture(descriptor: final_texture_descriptor) {
                    try copyPairBase(final_texture, to: base)
                    shared.pairBase = base
                }
            }
            if let clean = clean, clean.mode != .off && clean.mode != .guideOnly && clean.mode != .anchorOnly { try clean.apply(to: final_texture, hotPixels: hotpixel_weight_texture) }
        } else {
            try align_merge_spatial_domain(progress: progress, ref_idx: ref_idx, mosaic_pattern_width: mosaic_pattern_width, search_distance: search_distance_dict[search_distance]!, tile_size: tile_size_dict[tile_size]!, noise_reduction: noise_reduction, uniform_exposure: uniform_exposure, exposure_bias: exposure_bias, black_level: black_level, color_factors: color_factors, textures: textures, hotpixel_weight_texture: hotpixel_weight_texture, final_texture: final_texture, shared: shared)
        }
        if let shared, fusionReuse == .beforeOutput, let base = device.makeTexture(descriptor: final_texture_descriptor) {
            try copyPairBase(final_texture, to: base)
            shared.pairBase = base
        }
        if cacheMergedTexture {
            last_texture = copy_texture(final_texture)
            last_settings = current_settings
        }
    }
    
    if (mosaic_pattern_width == 2 && exposure_control != "Off") {
        correct_exposure(final_texture, white_level[ref_idx], black_level, exposure_control, exposure_bias, uniform_exposure, color_factors, ref_idx, mosaic_pattern_width)
    }
    
    // apply scaling to 16 bit
    let scale_to_16bit = (output_bit_depth=="16Bit" && mosaic_pattern_width == 2 && exposure_control != "Off")
    let factor_16bit = (scale_to_16bit ? Int(pow(2.0, 16.0-ceil(log2(Double(white_level[ref_idx]))))+0.5) : 1)
    let white_level_scaled = min(65535, factor_16bit*white_level[ref_idx])

    // convert final image to 16 bit integer
    let output_texture_uint16 = convert_float_to_uint16(final_texture, (white_level[ref_idx] == -1 ? 1000000 : white_level_scaled), black_level[ref_idx], factor_16bit, mosaic_pattern_width)
      
    print("Time to align+merge all images: ", Float(DispatchTime.now().uptimeNanoseconds - t) / 1_000_000_000)
    t = DispatchTime.now().uptimeNanoseconds
    
    DispatchQueue.main.async { progress.int += 10_000_000 }
    
    // set output location
    let ref_dng_url = dng_urls[ref_idx]
    let in_filename = ref_dng_url.deletingPathExtension().lastPathComponent
    // adapt output filename with merging algorithm and noise reduction setting
    var suffix_merging = (merging_algorithm == "Higher quality" ? "q" : "f")
    suffix_merging = (noise_reduction==23.0 ? "_merged_avg" : "_merged_" + suffix_merging + "\(Int(noise_reduction+0.5))")

    if let clean = clean, clean.mode != .off { suffix_merging += "_" + clean.mode.rawValue }
    if staticDetail { suffix_merging += "_static-detail" }
    if skipsHQGain { suffix_merging += "_no-gain" }
    if let index = referenceIndex { suffix_merging += "_ref" + String(index + 1) }
    // adapt output filename with exposure control setting
    let suffix_exposure_control_dict = [
        "Off"             : "",
        "LinearFullRange" : "_l0",
        "Linear1EV"       : "_l1",
        "Curve0EV"        : "_nl0",
        "Curve1EV"        : "_nl1",
    ]
    let suffix_exposure_control = suffix_exposure_control_dict[exposure_control]!

    let out_filename = in_filename + suffix_merging + suffix_exposure_control + ".dng"
    return MergedRAW(pixels: output_texture_uint16, source: ref_dng_url, filename: out_filename,
                     white: scale_to_16bit ? Int32(white_level_scaled) : -1)
}

func perform_denoising(inputs: PreparedInputs, progress: ProcessingProgress, merging_algorithm: String = "Fast", tile_size: String = "Medium", search_distance: String = "Medium", noise_reduction: Double = 13.0, exposure_control: String = "LinearFullRange", output_bit_depth: String = "Native", out_dir: String, workspace: URL, cacheMergedTexture: Bool = true, shared: BurstIntermediates? = nil, recovery: BackgroundRecovery = .off, staticDetail: Bool = false, postMergeGain: Bool = true, referenceIndex: Int? = nil, convertOutput: Bool = true, retained: MergedRAW? = nil, outputSuffix: String = "", validateSource: (() throws -> Void)? = nil) throws -> URL {
    let started = DispatchTime.now().uptimeNanoseconds
    let raw = try retained ?? renderBurstRAW(inputs: inputs, progress: progress, merging_algorithm: merging_algorithm,
        tile_size: tile_size, search_distance: search_distance, noise_reduction: noise_reduction,
        exposure_control: exposure_control, output_bit_depth: output_bit_depth, cacheMergedTexture: cacheMergedTexture,
        shared: shared, recovery: recovery, staticDetail: staticDetail, postMergeGain: postMergeGain, referenceIndex: referenceIndex)
    if retained != nil {
        print("Reused measured RAW output.")
        DispatchQueue.main.async {
            progress.includes_conversion = false
            progress.int = 100_000_000
        }
    }
    let out_filename = outputSuffix.isEmpty ? raw.filename : String(raw.filename.dropLast(4)) + outputSuffix + ".dng"
    let fileManager = FileManager.default
    let outputDirectory = URL(fileURLWithPath: out_dir, isDirectory: true)
    let out_url = outputDirectory.appendingPathComponent(out_filename)
    let staging = workspace.appendingPathComponent("Output-" + UUID().uuidString, isDirectory: true)
    try fileManager.createDirectory(at: staging, withIntermediateDirectories: false)
    defer { try? fileManager.removeItem(at: staging) }
    var staged = staging.appendingPathComponent(out_filename)
    
    // save the output image
    try texture_to_dng(raw.pixels, raw.source, staged, raw.white)

    // Finish the optional compatibility conversion before replacing an existing result.
    if convertOutput && fileManager.fileExists(atPath: RawInputCache.converter.path) {
        let converted = staging.appendingPathComponent("Converted", isDirectory: true)
        try fileManager.createDirectory(at: converted, withIntermediateDirectories: false)
        try runDNGConverter([staged], to: converted)
        staged = converted.appendingPathComponent(out_filename)
        guard (try staged.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) > 0 else { throw AlignmentError.conversion_failed }
    }
    try validateSource?()
    try publishDNG(staged, at: out_url)
    print("Total processing time for", inputs.keys.count, "images: ", Float(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000_000)
    return out_url
}


/// Convenience function for temporal averaging.
func calculate_temporal_average(progress: ProcessingProgress, mosaic_pattern_width: Int, exposure_bias: [Int], white_level: Int, black_level: [[Int]], uniform_exposure: Bool, color_factors: [[Double]], textures: [MTLTexture], hotpixel_weight_texture: MTLTexture, final_texture: MTLTexture) throws {
    print("Special mode: temporal averaging only...")
       
    // find index of image with shortest exposure
    var exp_idx = 0
    for comp_idx in 0..<exposure_bias.count {
         if (exposure_bias[comp_idx] < exposure_bias[exp_idx]) {
            exp_idx = comp_idx
        }
    }
    
    // if color_factor is NOT available, it is set to a negative value earlier in the pipeline
    if (white_level != -1 && black_level[0][0] != -1 && color_factors[0][0] > 0 && mosaic_pattern_width == 2) {
        
        // Temporal averaging with extrapolation of highlights or exposure weighting
        
        // The averaging is performed in two steps:
        // 1. add all frames of the burst
        // 2. divide the resulting sum of frames by a pixel-specific norm to get the final image
        
        // The pixel-specific norm has two contributions: norm(x, y) = norm_texture(x, y) + norm_scalar
        // - pixel-specific values calculated by add_texture_exposure() accounting for the different weight given to each pixel based on its brightness
        // - a global scalar if a given frame has the same exposure as the reference frame, which has the darkest exposure
        //
        // For the latter, a single scalar is used as it is more efficient than adding a single, uniform value to each individual pixel in norm_texture 
        
        let norm_texture_descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r32Float, width: final_texture.width, height: final_texture.height, mipmapped: false)
        norm_texture_descriptor.usage = [.shaderRead, .shaderWrite]
        norm_texture_descriptor.storageMode = .private
        let norm_texture = device.makeTexture(descriptor: norm_texture_descriptor)!
        norm_texture.label = "Norm Texture"
        fill_with_zeros(norm_texture)

        var norm_scalar = 0
        
        // 1. add up all frames of the burst
        for comp_idx in 0..<textures.count {
            let comp_texture = prepare_texture(textures[comp_idx], hotpixel_weight_texture, 0, 0, 0, 0, exposure_bias[exp_idx]-exposure_bias[comp_idx], black_level[comp_idx], mosaic_pattern_width)
                       
            if exposure_bias[comp_idx] == exposure_bias[exp_idx] {
                add_texture_highlights(comp_texture, final_texture, white_level, black_level[comp_idx], color_factors[comp_idx])
                norm_scalar += 1
            } else {
                add_texture_exposure(comp_texture, final_texture, norm_texture, exposure_bias[comp_idx]-exposure_bias[exp_idx], white_level, black_level[comp_idx], color_factors[comp_idx], mosaic_pattern_width)
            }
            DispatchQueue.main.async { progress.int += Int(80_000_000/Double(textures.count)) }
        }
     
        // 2. divide the sum of frames by a per-pixel norm to get the final image
        normalize_texture(final_texture, norm_texture, norm_scalar)
    
    } else {
        
        // simple temporal averaging
        for comp_idx in 0..<textures.count {
            let comp_texture = prepare_texture(textures[comp_idx], hotpixel_weight_texture, 0, 0, 0, 0, 0, black_level[comp_idx], mosaic_pattern_width)
            add_texture(comp_texture, final_texture, textures.count)
            DispatchQueue.main.async { progress.int += Int(80_000_000/Double(textures.count)) }
        }
    }
}

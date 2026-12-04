import Foundation
import SwiftUI


// possible error types during the alignment
enum AlignmentError: Error {
    case less_than_two_images
    case inconsistent_extensions
    case inconsistent_resolutions
    case inconsistent_mosaic
    case conversion_failed
    case invalid_reference
    case source_changed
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

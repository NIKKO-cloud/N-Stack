import Foundation
import MetalKit

/**
 Must create a class to pass into NSCache.
 */
class ImageCacheWrapper : NSObject {
    let texture : MTLTexture
    let mosaic_pattern_width: Int
    let white_level: Int
    let black_levels: [Int]
    let exposure_bias: Int
    let ISO_exposure_time: Double
    let color_factors: [Double]
    let calibration: BurstCalibration
    
    init(texture: MTLTexture, mosaic_pattern_width: Int, white_level: Int, black_levels: [Int], exposure_bias: Int, ISO_exposure_time: Double, color_factors: [Double], calibration: BurstCalibration) {
        self.calibration = calibration
        self.texture = texture
        self.mosaic_pattern_width = mosaic_pattern_width
        self.white_level = white_level
        self.black_levels = black_levels
        self.exposure_bias = exposure_bias
        self.ISO_exposure_time = ISO_exposure_time
        self.color_factors = color_factors
    }
}

// possible error types
enum ImageIOError: Error {
    case load_error
    case metal_error
    case save_error
}

func image_url_to_texture(_ url: URL, _ device: MTLDevice) throws -> (MTLTexture, Int, Int, [Int], Int, Double, [Double], BurstCalibration) {
    
    // read image
    var error_code: Int32
    var pixel_bytes: UnsafeMutableRawPointer?
    var width: Int32 = 0
    var height: Int32 = 0
    var _mosaic_pattern_width: Int32 = 0
    var white_level: Int32 = -1
    // Hardcoding mosaic width of 6, I don't think anything has a mosaic width above 6 (X-Trans sensor)
    var black_level_from_dng: [Int32]       = [Int32](repeating: -1, count: 6*6)
    let black_level_from_masked_area: [Int]
    var black_level: [Int]
    var exposure_bias: Int32 = -1
    var ISO_exposure_time: Float32 = 0.0;
    var color_factor_r: Float32 = -1.0
    var color_factor_g: Float32 = -1.0
    var color_factor_b: Float32 = -1.0
    var color_factors: [Double] = [0.0, 0.0, 0.0, 0.0]
    // There are at most 4 masked areas. Each one has, in order, the: top, left, bottom, and right edge of the masked area.
    var masked_areas: [Int32] = [
        -1, -1, -1, -1,
        -1, -1, -1, -1,
        -1, -1, -1, -1,
        -1, -1, -1, -1]
    
    var noise = [Float](repeating: 0, count: 12)
    var pattern: Int32 = 0
    var green: Int32 = 0
    var capture = [CChar](repeating: 0, count: 48)
    error_code = read_dng_from_disk(url.path, &pixel_bytes, &width, &height, &_mosaic_pattern_width, &white_level, &black_level_from_dng, &masked_areas, &exposure_bias, &ISO_exposure_time, &color_factor_r, &color_factor_g, &color_factor_b, &noise, &green, &pattern, &capture)
    defer { free(pixel_bytes) }
    guard error_code == 0, let pixels = pixel_bytes else { throw ImageIOError.load_error }
    
    let mosaic_pattern_width = Int(_mosaic_pattern_width)
    
    // convert image bitmap to MTLTexture
    let bytes_per_pixel = 2
    let bytes_per_row = bytes_per_pixel * Int(width)
    let texture_descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r16Uint, width: Int(width), height: Int(height), mipmapped: false)
    texture_descriptor.usage = .shaderRead
    guard let texture = device.makeTexture(descriptor: texture_descriptor) else {throw ImageIOError.metal_error}
    texture.label = url.lastPathComponent
    
    texture.replace(region: MTLRegionMake2D(0, 0, Int(width), Int(height)), mipmapLevel: 0, withBytes: pixels, bytesPerRow: bytes_per_row)
    free(pixels)
    pixel_bytes = nil

    // If any masked areas exist, calculate the black levels from it
    black_level_from_masked_area = calculate_black_levels(for: texture, from_masked_areas: &masked_areas, mosaic_pattern_width: mosaic_pattern_width)
    
    // Load black levels either from the values the DNG reported or from the masked area
    black_level = [Int](repeating: 0, count: mosaic_pattern_width*mosaic_pattern_width)
    for i in 0..<black_level.count {
        // 0 is hardcoded as a suspicious black level value.
        if black_level_from_dng[i] > 0 {
            black_level[i] = Int(black_level_from_dng[i])
        } else {
            black_level[i] = black_level_from_masked_area[i]
        }
    }
    
    color_factors[0] = Double(color_factor_r)
    color_factors[1] = Double(color_factor_g)
    color_factors[2] = Double(color_factor_b)
    
    let calibration = BurstCalibration(shot: SIMD4(noise[0], noise[1], noise[2], noise[3]),
                                      read: SIMD4(noise[4], noise[5], noise[6], noise[7]),
                                      phaseBlack: SIMD4(noise[8], noise[9], noise[10], noise[11]),
                                      greenMask: Int(green), pattern: Int(pattern), capture: String(cString: capture))
    return (texture, mosaic_pattern_width, Int(white_level), black_level, Int(exposure_bias), Double(ISO_exposure_time), color_factors, calibration)
}


typealias LoadedBurstImages = (textures: [MTLTexture], mosaicWidth: Int, whiteLevels: [Int],
                               blackLevels: [[Int]], exposureBias: [Int], exposureTimes: [Double], colorFactors: [[Double]], calibration: [BurstCalibration])

func hasMatchingBayerLayout(_ images: LoadedBurstImages) -> Bool {
    guard images.mosaicWidth == 2, let first = images.calibration.first else { return false }
    let pattern = first.pattern
    let colors = (0..<4).map { (pattern >> (3 * $0)) & 7 }.sorted()
    return colors == [0, 1, 1, 2] && images.calibration.allSatisfy {
        $0.pattern == pattern && [6, 9].contains($0.greenMask)
    }
}

func load_images(_ urls: [URL], keys: [String], textureCache: NSCache<NSString, ImageCacheWrapper>?) throws -> LoadedBurstImages {
    
    var calibration = Array(repeating: BurstCalibration(), count: urls.count)
    var textures_dict: [Int: MTLTexture] = [:]
    let compute_queue = OperationQueue()
    compute_queue.qualityOfService = .userInitiated
    let memoryWorkers = Int(ProcessInfo.processInfo.physicalMemory / (4 * 1024 * 1024 * 1024))
    compute_queue.maxConcurrentOperationCount = max(1, min(4, memoryWorkers, ProcessInfo.processInfo.activeProcessorCount / 2))
    let access_queue = DispatchQueue(label: "") // this is a serial queue to read/save data thread-safely
    var mosaic_pattern_width: Int?
    var white_level = Array(repeating: 0, count: urls.count)
    // Setting to
    var black_levels = Array(repeating: Array(repeating: 0, count: 6*6), count: urls.count)
    var exposure_bias = Array(repeating: 0, count: urls.count)
    var ISO_exposure_time = Array(repeating: 0.0, count: urls.count)
    var color_factors = Array(repeating: Array(repeating: 0.0, count: 3), count: urls.count)

    for i in 0..<urls.count {
        if let cachedValue = textureCache?.object(forKey: keys[i] as NSString) {
            print("Loading image " + urls[i].lastPathComponent + " from in-memory cache.")
            access_queue.sync {
                calibration[i] = cachedValue.calibration
                textures_dict[i] = cachedValue.texture
                mosaic_pattern_width = cachedValue.mosaic_pattern_width
                white_level[i] = cachedValue.white_level
                for j in 0..<cachedValue.black_levels.count {
                    black_levels[i][j] = cachedValue.black_levels[j]
                }
                exposure_bias[i] = cachedValue.exposure_bias
                ISO_exposure_time[i] = cachedValue.ISO_exposure_time
                for j in 0..<3 {
                    color_factors[i][j] = cachedValue.color_factors[j]
                }
            }
        } else {
            print("Loading image " + urls[i].lastPathComponent + " from disk.")
            compute_queue.addOperation {
                
                // asynchronously load texture
                if let (texture, _mosaic_pattern_width, _white_level, _black_levels, _exposure_bias, _ISO_exposure_time, _color_factors, metadata) = try? image_url_to_texture(urls[i], device) {
                    
                    // thread-safely save the texture
                    access_queue.sync {
                        textureCache?.setObject(ImageCacheWrapper(texture: texture,
                                                                 mosaic_pattern_width: _mosaic_pattern_width,
                                                                 white_level: _white_level,
                                                                 black_levels: _black_levels,
                                                                 exposure_bias: _exposure_bias,
                                                                 ISO_exposure_time: _ISO_exposure_time,
                                                                 color_factors: _color_factors, calibration: metadata),
                                               forKey: keys[i] as NSString,
                                               cost: texture.allocatedSize)
                        calibration[i] = metadata
                        textures_dict[i] = texture
                        mosaic_pattern_width = _mosaic_pattern_width
                        white_level[i] = _white_level
                        for j in 0..<_black_levels.count {
                            black_levels[i][j] = _black_levels[j]
                        }
                        exposure_bias[i] = _exposure_bias
                        ISO_exposure_time[i] = _ISO_exposure_time
                        for j in 0..<3 {
                            color_factors[i][j] = _color_factors[j]
                        }
                    }
                }
            }
        }
    }
    
    // wait until all the images are loaded
    compute_queue.waitUntilAllOperationsAreFinished()
    
    // convert dict to list
    var textures_list: [MTLTexture] = []
    for i in 0..<urls.count {
        
        // ensure thread-safety
        try access_queue.sync {
            
            // check whether the images have been loaded successfully
            if let texture = textures_dict[i] {
                textures_list.append(texture)
            } else {
                throw ImageIOError.load_error
            }
        }
    }
    
    // Ensure mosaic pattern width is uniform between images.
    if mosaic_pattern_width != nil {
        let mosaic_squared = mosaic_pattern_width! * mosaic_pattern_width!
        for i in 0..<black_levels.count {
            for _ in mosaic_squared..<black_levels[i].count {
                _ = black_levels[i].popLast()
            }
        }
    }
    
    for i in 1..<textures_list.count {
        if (textures_list[0].width != textures_list[i].width) || (textures_list[0].height != textures_list[i].height) {
            throw AlignmentError.inconsistent_resolutions
        }
    }
    
    return (textures_list, mosaic_pattern_width!, white_level, black_levels, exposure_bias, ISO_exposure_time, color_factors, calibration)
}


func burstInputFiles(_ urls: [URL]) throws -> [URL] {
    var files = urls
    if urls.count == 1, let folder = urls.first, try folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true {
        files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil,
                                                            options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants])
    }
    return files.sorted { $0.path < $1.path }
}


func synchronizeRAW(_ texture: MTLTexture) throws {
    // synchronize GPU and CPU memory
    let command_buffer = command_queue.makeCommandBuffer()!
    command_buffer.label = "Texture to DNG"
    let blit_encoder = command_buffer.makeBlitCommandEncoder()!
    blit_encoder.synchronize(resource: texture)
    blit_encoder.endEncoding()
    command_buffer.commit()
    command_buffer.waitUntilCompleted()
    guard command_buffer.status == .completed else { throw ImageIOError.metal_error }
}

func texture_to_dng(_ texture: MTLTexture, _ in_url: URL, _ out_url: URL, _ white_level: Int32) throws {
    try synchronizeRAW(texture)

    // convert MTLTexture to a bitmap array
    let width = texture.width
    let height = texture.height
    let bytes_per_pixel = 2
    let bytes_per_row = bytes_per_pixel * width
    var bytes_pointer: UnsafeMutableRawPointer? = UnsafeMutableRawPointer.allocate(byteCount: width * height * bytes_per_pixel, alignment: MemoryLayout<UInt16>.alignment)
    defer { bytes_pointer?.deallocate() }
    let mtl_region = MTLRegionMake2D(0, 0, width, height)
    texture.getBytes(bytes_pointer!, bytesPerRow: bytes_per_row, from: mtl_region, mipmapLevel: 0)

    // save image
    let error_code = write_dng_to_disk(in_url.path, out_url.path, &bytes_pointer, white_level)
    if (error_code != 0) {throw ImageIOError.save_error}
    
}

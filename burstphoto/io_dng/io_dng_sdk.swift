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
    case load_error(String)
    case metal_error
    case save_error
}

private func image_url_to_texture(_ url: URL, _ device: MTLDevice) throws -> ImageCacheWrapper {
    
    // read image
    var error_code: Int32
    var pixel_bytes: UnsafeMutableRawPointer?
    var width: Int32 = 0
    var height: Int32 = 0
    var _mosaic_pattern_width: Int32 = 0
    var white_level: Int32 = -1
    // Hardcoding mosaic width of 6, I don't think anything has a mosaic width above 6 (X-Trans sensor)
    var black_level_from_dng: [Int32]       = [Int32](repeating: -1, count: 6*6)
    var exposure_bias: Int32 = -1
    var ISO_exposure_time: Float32 = 0.0;
    var color_factor_r: Float32 = -1.0
    var color_factor_g: Float32 = -1.0
    var color_factor_b: Float32 = -1.0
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
    guard error_code == 0, let pixels = pixel_bytes else { throw ImageIOError.load_error(url.lastPathComponent) }
    
    let mosaic_pattern_width = Int(_mosaic_pattern_width)
    var black_level = black_level_from_dng.prefix(mosaic_pattern_width * mosaic_pattern_width).map(Int.init)
    var phaseBlack = SIMD4(noise[8], noise[9], noise[10], noise[11])
    if masked_areas[0] >= 0, black_level.contains(where: { $0 <= 0 }) {
        let measured = maskedBlackLevels(pixels.assumingMemoryBound(to: UInt16.self), width: Int(width),
                                         height: Int(height), bounds: masked_areas, mosaic: mosaic_pattern_width)
        for phase in black_level.indices where black_level[phase] <= 0 {
            black_level[phase] = measured[phase] ?? 0
        }
        if mosaic_pattern_width == 2 {
            for phase in 0..<4 where phaseBlack[phase] <= 0 {
                phaseBlack[phase] = Float(measured[phase] ?? 0)
            }
        }
    }
    black_level = black_level.map { max($0, 0) }
    
    // convert image bitmap to MTLTexture
    let bytes_per_pixel = 2
    let bytes_per_row = bytes_per_pixel * Int(width)
    let texture_descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r16Uint, width: Int(width), height: Int(height), mipmapped: false)
    texture_descriptor.usage = .shaderRead
    guard let texture = device.makeTexture(descriptor: texture_descriptor) else {throw ImageIOError.metal_error}
    texture.label = url.lastPathComponent
    
    texture.replace(region: MTLRegionMake2D(0, 0, Int(width), Int(height)), mipmapLevel: 0, withBytes: pixels, bytesPerRow: bytes_per_row)
    let calibration = BurstCalibration(shot: SIMD4(noise[0], noise[1], noise[2], noise[3]),
                                      read: SIMD4(noise[4], noise[5], noise[6], noise[7]),
                                      phaseBlack: phaseBlack,
                                      greenMask: Int(green), pattern: Int(pattern), capture: String(cString: capture))
    return ImageCacheWrapper(texture: texture, mosaic_pattern_width: mosaic_pattern_width, white_level: Int(white_level),
                             black_levels: black_level, exposure_bias: Int(exposure_bias), ISO_exposure_time: Double(ISO_exposure_time),
                             color_factors: [Double(color_factor_r), Double(color_factor_g), Double(color_factor_b)], calibration: calibration)
}

private func maskedBlackLevels(_ pixels: UnsafePointer<UInt16>, width: Int, height: Int, bounds: [Int32], mosaic: Int) -> [Int?] {
    var sums = [Int](repeating: 0, count: mosaic * mosaic)
    var counts = sums
    for offset in stride(from: 0, to: bounds.count, by: 4) {
        let top = Int(bounds[offset]), left = Int(bounds[offset + 1])
        let bottom = Int(bounds[offset + 2]), right = Int(bounds[offset + 3])
        if top == -1 { break }
        guard top >= 0, left >= 0, top < bottom, left < right, bottom <= height, right <= width else { continue }
        for y in top..<bottom {
            let row = y * width
            let phaseRow = (y % mosaic) * mosaic
            for x in left..<right {
                let phase = phaseRow + x % mosaic
                sums[phase] += Int(pixels[row + x])
                counts[phase] += 1
            }
        }
    }
    return zip(sums, counts).map { sum, count in count == 0 ? nil : (sum + count / 2) / count }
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
    guard urls.count >= 2, urls.count == keys.count else { throw AlignmentError.less_than_two_images }
    var loaded = [Result<ImageCacheWrapper, Error>?](repeating: nil, count: urls.count)
    let computeQueue = OperationQueue()
    computeQueue.qualityOfService = .userInitiated
    let memoryWorkers = Int(ProcessInfo.processInfo.physicalMemory / (4 * 1024 * 1024 * 1024))
    computeQueue.maxConcurrentOperationCount = max(1, min(4, memoryWorkers, ProcessInfo.processInfo.activeProcessorCount / 2))
    let access = DispatchQueue(label: "photo.burst.raw-load")

    for (index, url) in urls.enumerated() {
        let key = keys[index] as NSString
        if let cached = textureCache?.object(forKey: key) {
            print("Loading image " + url.lastPathComponent + " from in-memory cache.")
            access.sync { loaded[index] = .success(cached) }
            continue
        }
        print("Loading image " + url.lastPathComponent + " from disk.")
        computeQueue.addOperation {
            let result = Result { try autoreleasepool { try image_url_to_texture(url, device) } }
            if case .success(let frame) = result {
                textureCache?.setObject(frame, forKey: key, cost: frame.texture.allocatedSize)
            }
            access.sync { loaded[index] = result }
        }
    }
    computeQueue.waitUntilAllOperationsAreFinished()
    let frames = try loaded.enumerated().map { index, result -> ImageCacheWrapper in
        guard let result else { throw ImageIOError.load_error(urls[index].lastPathComponent) }
        return try result.get()
    }
    let first = frames[0]
    guard frames.dropFirst().allSatisfy({ $0.texture.width == first.texture.width && $0.texture.height == first.texture.height })
    else { throw AlignmentError.inconsistent_resolutions }
    guard frames.dropFirst().allSatisfy({
        $0.mosaic_pattern_width == first.mosaic_pattern_width && $0.calibration.pattern == first.calibration.pattern
    }) else { throw AlignmentError.inconsistent_mosaic }

    return (frames.map(\.texture), first.mosaic_pattern_width, frames.map(\.white_level), frames.map(\.black_levels),
            frames.map(\.exposure_bias), frames.map(\.ISO_exposure_time), frames.map(\.color_factors), frames.map(\.calibration))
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
    let bytes_pointer = UnsafeMutableRawPointer.allocate(byteCount: width * height * bytes_per_pixel, alignment: MemoryLayout<UInt16>.alignment)
    defer { bytes_pointer.deallocate() }
    let mtl_region = MTLRegionMake2D(0, 0, width, height)
    texture.getBytes(bytes_pointer, bytesPerRow: bytes_per_row, from: mtl_region, mipmapLevel: 0)

    // save image
    let error_code = write_dng_to_disk(in_url.path, out_url.path, bytes_pointer, Int32(width), Int32(height), white_level)
    if (error_code != 0) {throw ImageIOError.save_error}
    
}

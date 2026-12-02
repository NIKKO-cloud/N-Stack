import CoreGraphics
import Foundation
import ImageIO
import Metal
import Vision

/// Eye landmarks in the reference frame's original, unrotated Bayer-cell coordinates.
enum ReferenceEyes {
  static func regions(
    in texture: MTLTexture, url: URL, black: SIMD4<Float>, span: SIMD4<Float>,
    greenMask: Int
  ) -> [SIMD4<UInt32>] {
    let w = texture.width / 2
    let h = texture.height / 2
    let scale = min(1, 768.0 / Double(max(w, h)))
    let tw = max(1, Int(Double(w) * scale))
    let th = max(1, Int(Double(h) * scale))
    guard min(tw, th) >= 32 else { return [] }
    let greens = (0..<4).filter { greenMask & (1 << $0) != 0 }
    guard greens.count == 2 else { return [] }
    let pitch = texture.width
    var rows = [UInt16](repeating: 0, count: 2 * pitch)
    var values = [UInt16](repeating: 0, count: tw * th)
    var histogram = [Int](repeating: 0, count: 1024)
    for y in 0..<th {
      let rawY = 2 * min(h - 1, (2 * y + 1) * h / (2 * th))
      rows.withUnsafeMutableBytes { storage in
        texture.getBytes(
          storage.baseAddress!, bytesPerRow: 2 * pitch,
          from: MTLRegionMake2D(0, rawY, pitch, 2), mipmapLevel: 0)
      }
      for x in 0..<tw {
        let rawX = 2 * min(w - 1, (2 * x + 1) * w / (2 * tw))
        let g = greens.reduce(Float(0)) { sum, phase in
          sum + (Float(rows[(phase / 2) * pitch + rawX + phase % 2]) - black[phase]) / span[phase]
        }
        let v = Int(min(65535, max(0, g * 32767.5)))
        values[y * tw + x] = UInt16(v)
        histogram[v >> 6] += 1
      }
    }
    var total = 0
    let white =
      histogram.indices.first { i in
        total += histogram[i]
        return total * 100 >= values.count * 98
      } ?? 1023
    let denominator = Float(max(64, (white + 1) * 64))
    let pixels = values.map { UInt8(min(255, 255 * sqrt(Float($0) / denominator))) }
    guard let provider = CGDataProvider(data: Data(pixels) as CFData),
      let image = CGImage(
        width: tw, height: th, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: tw,
        space: CGColorSpaceCreateDeviceGray(), bitmapInfo: [], provider: provider,
        decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    else { return [] }
    var orientation: CGImagePropertyOrientation = .up
    if let source = CGImageSourceCreateWithURL(url as CFURL, nil),
      let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
      let value = properties[kCGImagePropertyOrientation] as? UInt32
    {
      orientation = CGImagePropertyOrientation(rawValue: value) ?? .up
    }
    let request = VNDetectFaceLandmarksRequest()
    do {
      try VNImageRequestHandler(cgImage: image, orientation: orientation).perform([request])
    } catch { return [] }

    func sensorPoint(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
      // Vision uses an upright, bottom-left coordinate system.
      let u = x
      let v = 1 - y
      switch orientation {
      case .upMirrored: return CGPoint(x: 1 - u, y: v)
      case .down: return CGPoint(x: 1 - u, y: 1 - v)
      case .downMirrored: return CGPoint(x: u, y: 1 - v)
      case .leftMirrored: return CGPoint(x: v, y: u)
      case .right: return CGPoint(x: v, y: 1 - u)
      case .rightMirrored: return CGPoint(x: 1 - v, y: 1 - u)
      case .left: return CGPoint(x: 1 - v, y: u)
      default: return CGPoint(x: u, y: v)
      }
    }
    var boxes = [SIMD4<UInt32>]()
    for face in request.results ?? [] {
      let faceBox = face.boundingBox
      for eye in [face.landmarks?.leftEye, face.landmarks?.rightEye] {
        guard let points = eye?.normalizedPoints, !points.isEmpty else { continue }
        let xy = points.map {
          sensorPoint(faceBox.minX + $0.x * faceBox.width, faceBox.minY + $0.y * faceBox.height)
        }
        let xs = xy.map { $0.x * CGFloat(w) }
        let ys = xy.map { $0.y * CGFloat(h) }
        let left = xs.min()!
        let right = xs.max()!
        let top = ys.min()!
        let bottom = ys.max()!
        let margin = max(2, 0.32 * max(right - left, bottom - top))
        func bound(_ x: CGFloat, _ limit: Int) -> UInt32 { UInt32(max(0, min(CGFloat(limit), x))) }
        boxes.append(
          SIMD4(
            bound(floor(left - margin), w), bound(floor(top - margin), h),
            bound(ceil(right + margin), w), bound(ceil(bottom + margin), h)))
      }
    }
    return boxes
  }
}

import Foundation
import Metal
import simd

private func quantile(_ values: [Float], _ fraction: Float) -> Float {
  guard !values.isEmpty else { return 0 }
  let sorted = values.sorted()
  return sorted[Int(Float(sorted.count - 1) * fraction + 0.5)]
}

func middle(_ values: [Float]) -> Float { quantile(values, 0.5) }

struct PatchSite: Codable {
  let x, y: Int  // Upper-left RAW coordinates of the measured interior.
  let width, height: Int
}

struct PatchFrame {
  // A Bayer cell supplies two independent green samples. All geometry below
  // uses cell units internally and is converted to native pixels in the report.
  static let side = 36
  static let inset = 9
  static let interior = side - 2 * inset
  static let search = 6
  let green, smooth, coarse: [Float]
  let level, sigma, haar, signal, corner: Float
  let usable: Bool

  init(_ texture: MTLTexture, _ site: PatchSite, _ sensor: Sensor, _ phases: [Int]) {
    let n = Self.side
    let w = n * 2
    let border = Self.inset
    var raw = [UInt16](repeating: 0, count: w * w)
    raw.withUnsafeMutableBytes {
      texture.getBytes(
        $0.baseAddress!, bytesPerRow: 2 * w,
        from: MTLRegionMake2D(site.x - 2 * border, site.y - 2 * border, w, w), mipmapLevel: 0)
    }
    var luma = [Float](repeating: 0, count: n * n)
    var detail = [Float]()
    var clipped = 0
    for y in 0..<n {
      for x in 0..<n {
        let interior = x >= border && y >= border && x < n - border && y < n - border
        for phase in phases {
          let index = (2 * y + phase / 2) * w + 2 * x + phase % 2
          let v = (Float(raw[index]) - sensor.black[phase]) / sensor.span[phase]
          luma[y * n + x] += 0.5 * v
          if interior {
            if v >= 0.98 { clipped += 1 }
            let cross =
              Int(raw[index]) - Int(raw[index + 2]) - Int(raw[index + 2 * w])
              + Int(raw[index + 2 * w + 2])
            detail.append(Float(abs(cross)) * 0.5 / sensor.span[phase])
          }
        }
      }
    }
    green = luma
    // A mean absolute deviation keeps sub-DN changes measurable on
    // 12-bit files; bound hot-pixel influence at the 98th percentile.
    let cap = quantile(detail, 0.98)
    haar = detail.reduce(0) { $0 + min($1, cap) } / (Float(detail.count) * 0.797885)
    var blurred = luma
    for y in 1..<n - 1 {
      for x in 1..<n - 1 {
        let i = y * n + x
        let axis = luma[i - 1] + luma[i + 1] + luma[i - n] + luma[i + n]
        let diagonals = luma[i - n - 1] + luma[i - n + 1] + luma[i + n - 1] + luma[i + n + 1]
        blurred[i] = (4 * luma[i] + 2 * axis + diagonals) / 16
      }
    }
    smooth = blurred
    var wide = blurred
    for y in 2..<n - 2 {
      for x in 2..<n - 2 {
        let i = y * n + x
        let d = 2 * n
        let axis = blurred[i - 2] + blurred[i + 2] + blurred[i - d] + blurred[i + d]
        let diagonals =
          blurred[i - d - 2] + blurred[i - d + 2] + blurred[i + d - 2] + blurred[i + d + 2]
        wide[i] = (4 * blurred[i] + 2 * axis + diagonals) / 16
      }
    }
    coarse = wide
    var levels = [Float]()
    var xx: Float = 0
    var xy: Float = 0
    var yy: Float = 0
    for y in border..<n - border {
      for x in border..<n - border {
        let i = y * n + x
        let gx = (blurred[i + 1] - blurred[i - 1]) * 0.5
        let gy = (blurred[i + n] - blurred[i - n]) * 0.5
        xx += gx * gx
        xy += gx * gy
        yy += gy * gy
        levels.append(luma[i])
      }
    }
    let brightness = middle(levels)
    level = brightness
    let variance =
      phases.reduce(Float(0)) { $0 + sensor.shot[$1] * max(0, brightness) + sensor.read[$1] } * 0.25
    sigma = sqrt(max(variance, 0.25 / (sensor.span.max() * sensor.span.max())))
    usable = clipped < levels.count / 10 && brightness > -3 * sigma
    let count = Float(levels.count)
    signal = sqrt((xx + yy) / count)
    corner = sqrt(max(0, (xx + yy - hypotf(xx - yy, 2 * xy)) / (2 * count)))
  }

  static func at(_ plane: [Float], _ x: Float, _ y: Float) -> Float {
    let i = Int(y) * side + Int(x)
    let u = x - Float(Int(x))
    let v = y - Float(Int(y))
    return (1 - v) * (plane[i] + u * (plane[i + 1] - plane[i])) + v
      * (plane[i + side] + u * (plane[i + side + 1] - plane[i + side]))
  }

  func track(_ other: PatchFrame) -> SIMD2<Float>? {
    let n = Self.side
    let border = Self.inset
    let limit = Self.search
    let noise = max(sigma, other.sigma)
    guard usable, other.usable, corner > noise * 0.30, signal > noise * 0.85 else { return nil }
    var best = Float.greatestFiniteMagnitude
    var bx = 0
    var by = 0
    var costs = [Float]()
    for dy in -limit...limit {
      for dx in -limit...limit {
        var cost: Float = 0
        for y in stride(from: border, to: n - border, by: 2) {
          for x in stride(from: border, to: n - border, by: 2) {
            let i = y * n + x
            cost += abs(smooth[i] - other.smooth[i + dy * n + dx])
          }
        }
        costs.append(cost)
        if cost < best {
          best = cost
          bx = dx
          by = dy
        }
      }
    }
    guard abs(bx) < limit, abs(by) < limit else { return nil }
    let side = 2 * limit + 1
    var second = Float.greatestFiniteMagnitude
    for (i, cost) in costs.enumerated()
    where max(abs(i % side - limit - bx), abs(i / side - limit - by)) >= 2 {
      second = min(second, cost)
    }
    let samples = Float(Self.interior * Self.interior / 4)
    guard second - best > max(noise * 0.10 * samples, best * 0.06) else { return nil }
    var shift = SIMD2<Float>(Float(bx), Float(by))
    for _ in 0..<4 {
      var xx: Float = 0
      var xy: Float = 0
      var yy: Float = 0
      var rx: Float = 0
      var ry: Float = 0
      for y in stride(from: border, to: n - border, by: 2) {
        for x in stride(from: border, to: n - border, by: 2) {
          let u = Float(x) + shift.x
          let v = Float(y) + shift.y
          let residual = Self.at(other.smooth, u, v) - smooth[y * n + x]
          let gx = 0.5 * (Self.at(other.smooth, u + 1, v) - Self.at(other.smooth, u - 1, v))
          let gy = 0.5 * (Self.at(other.smooth, u, v + 1) - Self.at(other.smooth, u, v - 1))
          let weight = min(1, (2 * noise + 0.12 * signal) / max(1e-9, abs(residual)))
          xx += weight * gx * gx
          xy += weight * gx * gy
          yy += weight * gy * gy
          rx += weight * gx * residual
          ry += weight * gy * residual
        }
      }
      let det = xx * yy - xy * xy
      guard det > 1e-20 else { return nil }
      let step = SIMD2<Float>((yy * rx - xy * ry) / det, (xx * ry - xy * rx) / det)
      shift -= simd_clamp(step, SIMD2(repeating: -0.65), SIMD2(repeating: 0.65))
      guard max(abs(shift.x), abs(shift.y)) < Float(limit) else { return nil }
      if simd_length(step) < 0.015 { break }
    }
    return shift
  }

  // Compare both samples halfway between their grids. This applies equal
  // interpolation blur to both sides, including at a sharp stationary edge.
  func evidence(_ other: PatchFrame, shift: SIMD2<Float>, perX: SIMD2<Float>, perY: SIMD2<Float>)
    -> (strict: Float, fine: Float, bias: Float)
  {
    var outliers = 0
    var fineOutliers = 0
    var residuals = [Float]()
    for y in Self.inset..<Self.side - Self.inset {
      for x in Self.inset..<Self.side - Self.inset {
        let u = Float(x)
        let v = Float(y)
        let mid = Float(Self.side - 1) * 0.5
        let half = (shift + perX * (u - mid) + perY * (v - mid)) * 0.5
        guard max(abs(half.x), abs(half.y)) < Float(Self.inset - 1) else { continue }
        let a = Self.at(smooth, u - half.x, v - half.y)
        let b = Self.at(other.smooth, u + half.x, v + half.y)
        // Allow subpixel flow error at very steep edges. The noise of
        // the separable 1-2-1 lowpass is 3/8 of input sigma.
        let i = y * Self.side + x
        let grad =
          0.5 * hypotf(smooth[i + 1] - smooth[i - 1], smooth[i + Self.side] - smooth[i - Self.side])
        let floor = 2.0 * hypotf(sigma, other.sigma) + 0.20 * grad
        if abs(b - a) > floor {
          // Check that disagreement survives a second spatial scale.
          // Sampling a stationary high-contrast boundary on fractional
          // CFA phases can otherwise look like a thin displaced contour.
          let aw = Self.at(coarse, u - half.x, v - half.y)
          let bw = Self.at(other.coarse, u + half.x, v + half.y)
          // A discontinuous edge can fall on either side of a photosite.
          // Compare intensity intervals within one native pixel on each
          // sampling grid. Only disjoint, noise-separated intervals vote.
          let ax = u - half.x
          let ay = v - half.y
          let bx = u + half.x
          let by = v + half.y
          func envelope(_ plane: [Float], _ x: Float, _ y: Float, _ center: Float) -> (Float, Float)
          {
            let left = Self.at(plane, x - 0.5, y)
            let right = Self.at(plane, x + 0.5, y)
            let top = Self.at(plane, x, y - 0.5)
            let bottom = Self.at(plane, x, y + 0.5)
            return (min(center, left, right, top, bottom), max(center, left, right, top, bottom))
          }
          let tolerance = 1.2 * hypotf(sigma, other.sigma)
          let coarseSlope =
            0.5
            * hypotf(coarse[i + 1] - coarse[i - 1], coarse[i + Self.side] - coarse[i - Self.side])
          if abs(aw - bw) > tolerance + coarseSlope / 3 { fineOutliers += 1 }
          if abs(aw - bw) > tolerance {
            let (amin, amax) = envelope(coarse, ax, ay, aw)
            let (bmin, bmax) = envelope(other.coarse, bx, by, bw)
            if max(amin - bmax, bmin - amax) > tolerance { outliers += 1 }
          }
        }
        residuals.append(b - a)
      }
    }
    let count = Float(max(1, residuals.count))
    let strict = Float(outliers) / count
    let fine = Float(fineOutliers) / count
    return (strict, fine, middle(residuals))
  }
}

struct ScenePatch {
  let site: PatchSite
  let frames: [PatchFrame]
  var reference: Int
  var anchor: PatchFrame { frames[reference] }
  var motion: Float = 0
  var staticTracks = 0
  var offsets: [SIMD2<Float>?] = []

  // Other captures supply the direction of genuine texture and of a
  // conflicting moving edge. The output is always read on the anchor grid.
  func comparison(_ output: PatchFrame) -> (contrast: Float?, trail: Float?) {
    var textureResponse: Float = 0
    var anchorResponse: Float = 0
    var ghostDot: Float = 0
    var ghostEnergy: Float = 0
    let n = PatchFrame.side
    let peers = offsets.indices.filter {
      $0 != reference && offsets[$0] != nil && frames[$0].usable
    }
    guard !peers.isEmpty else { return (nil, nil) }
    for y in PatchFrame.inset..<n - PatchFrame.inset {
      for x in PatchFrame.inset..<n - PatchFrame.inset {
        let i = y * n + x
        var gradients = SIMD2<Float>(repeating: 0)
        var differences = [Float]()
        for f in peers {
          let d = offsets[f]!
          let u = Float(x) + d.x
          let v = Float(y) + d.y
          let p = frames[f].green
          gradients.x += 0.5 * (PatchFrame.at(p, u + 1, v) - PatchFrame.at(p, u - 1, v))
          gradients.y += 0.5 * (PatchFrame.at(p, u, v + 1) - PatchFrame.at(p, u, v - 1))
          differences.append(PatchFrame.at(frames[f].smooth, u, v) - anchor.smooth[i])
        }
        gradients /= Float(peers.count)
        let a = anchor.green
        let o = output.green
        let ga = SIMD2<Float>(a[i + 1] - a[i - 1], a[i + n] - a[i - n]) * 0.5
        let go = SIMD2<Float>(o[i + 1] - o[i - 1], o[i + n] - o[i - n]) * 0.5
        textureResponse += simd_dot(gradients, go)
        anchorResponse += simd_dot(gradients, ga)
        let alternative = middle(differences)
        if abs(alternative) > 3 * anchor.sigma {
          ghostDot += (output.smooth[i] - anchor.smooth[i]) * alternative
          ghostEnergy += alternative * alternative
        }
      }
    }
    let count = Float(PatchFrame.interior * PatchFrame.interior)
    let contrast: Float? =
      anchorResponse > 1.2 * count * anchor.sigma * anchor.sigma
      ? textureResponse / anchorResponse : nil
    let trail: Float? =
      ghostEnergy > count * anchor.sigma * anchor.sigma ? max(0, ghostDot / ghostEnergy) : nil
    return (contrast, trail)
  }
}

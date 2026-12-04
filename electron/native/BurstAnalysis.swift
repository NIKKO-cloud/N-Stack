import Foundation
import Metal
import simd

struct StrengthMeasurement: Codable {
  let level: Int
  let noiseRatio, textureRatio, weakestTextureRatio, trailFraction: Float?
}

struct SampleRegion: Codable {
  let kind: String
  let area: PatchSite
}

struct BurstAdvice: Codable {
  var version = 1
  let frames: Int
  var route = "review"
  var confidence = "low"
  var reasons = [String]()
  var referenceIndex: Int?
  var referenceName: String?
  var referenceChanged = false
  var sharpnessEvidenceRegions = 0
  var referenceSharpnessFraction: Float?
  var inputGreenNoiseFraction: Float?
  var matchedFrames = 0
  var sampledRegions = 0
  var motionRegions = 0
  var peakMotionFraction: Float?
  var staticFeatureRegions = 0
  var maxCameraShiftPixels: Float?
  var averageRetention: [String: Float]?
  var fullFrameCheck: FullFrameMotionCheck?
  var regions = [SampleRegion]()
  var probeDomain = "linear-native-RAW"
  var failedProbeLevel: Int?
  var probeIssue: String?
  var originalHQ22: StrengthMeasurement?
  var probes = [StrengthMeasurement]()
  var comparisonRange: [Int]?
  var recommendedStrength: Int?
  var settings: WorkerSettings?
}

struct CameraField {
  var dx, dy: SIMD3<Float>  // Constant, horizontal and vertical terms, in Bayer cells.
  func at(_ p: SIMD2<Float>) -> SIMD2<Float> {
    let v = SIMD3<Float>(1, p.x, p.y)
    return SIMD2(simd_dot(dx, v), simd_dot(dy, v))
  }

  // Fit translation first. Accept rotation/shear only if distributed matches
  // explain substantially more of the image. A moving object can own many corners.
  static func fit(_ coordinates: [SIMD2<Float>], _ tracks: [SIMD2<Float>?]) -> CameraField? {
    let ids = tracks.indices.filter { tracks[$0] != nil }
    guard ids.count >= 5 else { return nil }
    let tx = middle(ids.map { tracks[$0]!.x })
    let ty = middle(ids.map { tracks[$0]!.y })
    var best = CameraField(dx: SIMD3(tx, 0, 0), dy: SIMD3(ty, 0, 0))
    func loss(_ field: CameraField) -> Float {
      ids.reduce(Float(0)) {
        $0 + min(0.36, simd_length_squared(field.at(coordinates[$1]) - tracks[$1]!))
      }
    }
    func solve(_ subset: [Int]) -> CameraField? {
      var normal = simd_float3x3(diagonal: .zero)
      var ax = SIMD3<Float>.zero
      var ay = ax
      for i in subset {
        let p = SIMD3<Float>(1, coordinates[i].x, coordinates[i].y)
        normal += simd_float3x3(columns: (p, p * p.y, p * p.z))
        ax += p * tracks[i]!.x
        ay += p * tracks[i]!.y
      }
      guard normal.determinant > 0.03 else { return nil }
      return CameraField(dx: normal.inverse * ax, dy: normal.inverse * ay)
    }
    let baseline = loss(best)
    var bestLoss = baseline
    // A fixed seed makes the same burst and all strength comparisons repeatable.
    var state: UInt32 = 1729
    func sample() -> Int {
      state = 1_664_525 &* state &+ 1_013_904_223
      return ids[Int(state >> 8) % ids.count]
    }
    for _ in 0..<100 {
      guard let candidate = solve([sample(), sample(), sample()]) else { continue }
      let cost = loss(candidate)
      if cost < 0.78 * baseline && cost < bestLoss {
        best = candidate
        bestLoss = cost
      }
    }
    let inliers = ids.filter { simd_length(best.at(coordinates[$0]) - tracks[$0]!) < 0.65 }
    let quadrants = Set(
      inliers.map { (coordinates[$0].x > 0 ? 1 : 0) + (coordinates[$0].y > 0 ? 2 : 0) })
    guard inliers.count >= 5, inliers.count * 2 >= ids.count, quadrants.count >= 3 else {
      return nil
    }
    if bestLoss < baseline, let refined = solve(inliers) {
      best = refined
    } else {
      best.dx.x = middle(inliers.map { tracks[$0]!.x })
      best.dy.x = middle(inliers.map { tracks[$0]!.y })
    }
    return best
  }
  // Joint direct registration also uses one-dimensional edges. Different
  // orientations can constrain both axes even when the only corners move.
  static func background(_ patches: [ScenePatch], _ positions: [SIMD2<Float>], frame: Int)
    -> CameraField?
  {
    struct Site {
      let patch, x, y: Int
      let value, sigma, gx, gy: Float
    }
    let n = PatchFrame.side
    var sites = [Site]()
    for (p, patch) in patches.enumerated() where patch.frames[frame].usable {
      let a = patch.anchor
      for y in stride(from: PatchFrame.inset, to: n - PatchFrame.inset, by: 3) {
        for x in stride(from: PatchFrame.inset, to: n - PatchFrame.inset, by: 3) {
          let i = y * n + x
          let gx = (a.smooth[i + 1] - a.smooth[i - 1]) * 0.5
          let gy = (a.smooth[i + n] - a.smooth[i - n]) * 0.5
          let sigma = hypotf(a.sigma, patch.frames[frame].sigma) * 0.375
          guard hypotf(gx, gy) > sigma else { continue }
          sites.append(Site(patch: p, x: x, y: y, value: a.smooth[i], sigma: sigma, gx: gx, gy: gy))
        }
      }
    }
    guard sites.count >= 48 else { return nil }
    let limit = PatchFrame.search
    var costs = [(dx: Int, dy: Int, loss: Float)]()
    for dy in -limit...limit {
      for dx in -limit...limit {
        var loss: Float = 0
        for s in sites {
          let plane = patches[s.patch].frames[frame].smooth
          let i = (s.y + dy) * n + s.x + dx
          let scale = s.sigma + 0.25 * hypotf(s.gx, s.gy)
          loss += min(6, abs(plane[i] - s.value) / scale)
        }
        costs.append((dx, dy, loss))
      }
    }
    guard let best = costs.min(by: { $0.loss < $1.loss }), max(abs(best.dx), abs(best.dy)) < limit
    else { return nil }
    let second =
      costs.filter { max(abs($0.dx - best.dx), abs($0.dy - best.dy)) >= 2 }.map(\.loss).min() ?? 0
    guard second - best.loss > 0.10 * Float(sites.count) else { return nil }
    var shift = SIMD2<Float>(Float(best.dx), Float(best.dy))
    var quadrants = Set<Int>()
    for _ in 0..<5 {
      var xx: Float = 0
      var yy: Float = 0
      var xy: Float = 0
      var rx: Float = 0
      var ry: Float = 0
      var support = 0
      quadrants.removeAll()
      for s in sites {
        let plane = patches[s.patch].frames[frame].smooth
        let u = Float(s.x) + shift.x
        let v = Float(s.y) + shift.y
        let residual = PatchFrame.at(plane, u, v) - s.value
        let scale = s.sigma + 0.15 * hypotf(s.gx, s.gy)
        let z = residual / (3 * scale)
        guard abs(z) < 1 else { continue }
        support += 1
        quadrants.insert((positions[s.patch].x > 0 ? 1 : 0) + (positions[s.patch].y > 0 ? 2 : 0))
        let gx = (PatchFrame.at(plane, u + 1, v) - PatchFrame.at(plane, u - 1, v)) * 0.5
        let gy = (PatchFrame.at(plane, u, v + 1) - PatchFrame.at(plane, u, v - 1)) * 0.5
        let weight = powf(1 - z * z, 2) / (scale * scale)
        xx += weight * gx * gx
        yy += weight * gy * gy
        xy += weight * gx * gy
        rx += weight * gx * residual
        ry += weight * gy * residual
      }
      let det = xx * yy - xy * xy
      guard quadrants.count >= 3, support >= max(32, sites.count / 3),
        det > 0.009 * (xx + yy) * (xx + yy)
      else { return nil }
      let step = SIMD2<Float>((yy * rx - xy * ry) / det, (xx * ry - xy * rx) / det)
      shift -= simd_clamp(step, SIMD2(repeating: -0.5), SIMD2(repeating: 0.5))
      guard max(abs(shift.x), abs(shift.y)) < Float(limit) else { return nil }
      if simd_length(step) < 0.012 { break }
    }
    return CameraField(dx: SIMD3(shift.x, 0, 0), dy: SIMD3(shift.y, 0, 0))
  }

}

enum BurstAnalysis {
  static let pilots = [1, 7, 13, 19, 22]

  private static func retention(_ shifts: [SIMD2<Float>], period: Float) -> Float {
    (0..<12).map { angle in
      let a = Float(angle) * .pi / 12
      let axis = SIMD2<Float>(cosf(a), sinf(a))
      var sum = SIMD2<Float>.zero
      for d in shifts {
        let k = 2 * Float.pi * simd_dot(axis, d) / period
        sum += SIMD2(cosf(k), sinf(k))
      }
      return simd_length(sum) / Float(shifts.count)
    }.min() ?? 0
  }

  private static func sharpReference(_ patches: [ScenePatch], candidates: [Int]) -> (
    Int, Float, Int
  ) {
    let central = candidates[0]
    var sites = 0
    var ref = central
    var bestRatio: Float = 1
    // Compare paired areas with signal on both frames. Unrelated noisy
    // flat patches and a single moving edge cannot change the anchor.
    for f in candidates where f != central {
      var ratios = [Float]()
      for p in patches {
        let a = p.frames[central]
        let b = p.frames[f]
        guard a.usable, b.usable, min(a.signal / a.sigma, b.signal / b.sigma) > 1.3 else {
          continue
        }
        let energyA = a.signal * a.signal - 0.1171875 * a.sigma * a.sigma
        let energyB = b.signal * b.signal - 0.1171875 * b.sigma * b.sigma
        ratios.append(energyB / energyA)
      }
      sites = max(sites, ratios.count)
      guard ratios.count >= 6, ratios.filter({ $0 > 1.10 }).count * 3 >= 2 * ratios.count else {
        continue
      }
      let improvement = middle(ratios)
      if improvement > max(1.20, bestRatio * 1.05) {
        bestRatio = improvement
        ref = f
      }
    }
    return (ref, bestRatio, sites)
  }

  private static func ranked(_ measurements: [StrengthMeasurement], protectMotion: Bool)
    -> [StrengthMeasurement]
  {
    let eligible = measurements.filter { p in
      guard p.noiseRatio != nil, let t = p.textureRatio, (0.90...1.10).contains(t) else {
        return false
      }
      if let weak = p.weakestTextureRatio, weak < 0.90 { return false }
      if protectMotion {
        guard let ghost = p.trailFraction, ghost <= 0.18 else { return false }
      }
      return true
    }
    guard let best = eligible.compactMap(\.noiseRatio).min() else { return [] }
    // Prefer the weakest strength giving comparable measured noise.
    return eligible.filter { $0.noiseRatio! <= best + 0.04 }.sorted { $0.level < $1.level }
  }

  static func run(
    _ inputs: [URL], measure: Bool, gain: Bool,
    cache: BurstWorkCache? = nil, preliminary: (BurstAdvice) -> Void = { _ in },
    progress: (String) -> Void
  ) throws -> BurstAdvice {
    let work = try BurstFiles()
    defer { withExtendedLifetime(work) {} }
    let status = ProcessingProgress()
    progress("Reading RAW frames")
    guard inputs.count >= 2 else { throw AlignmentError.less_than_two_images }
    cache?.select(inputs)
    let prepared = try RawInputCache.prepare(inputs, in: work.root, progress: status)
    cache?.prepare(prepared)
    cache?.recommendation = nil
    var report = BurstAdvice(frames: inputs.count)
    guard Set(prepared.keys).count == inputs.count else {
      report.reasons = ["duplicateInputs"]
      return report
    }
    defer { if cache == nil { textureCache.removeAllObjects() } }
    let images = try cache?.read(prepared) ?? load_images(prepared.dngs, keys: prepared.keys, textureCache: textureCache)
    let exposure = burstExposure(images)
    let pattern = images.calibration[0].pattern
    let cfa = (0..<4).map { (pattern >> ($0 * 3)) & 7 }
    let phases = cfa.indices.filter { cfa[$0] == 1 }
    guard hasMatchingBayerLayout(images) else {
      report.reasons = ["unsupportedCFA"]
      return report
    }
    let w = images.textures[0].width
    let h = images.textures[0].height
    guard min(w, h) >= 2 * PatchFrame.side + 16 else {
      report.reasons = ["smallImage"]
      return report
    }
    var models = [Sensor]()
    var scores = [Int: (sharpness: Float, clipped: Float)]()
    for f in inputs.indices {
      guard var model = burstSensor(images, f) else {
        report.reasons = ["missingCalibration"]
        return report
      }
      scores[f] = sampleSensor(images.textures[f], images.calibration[f], &model)
      models.append(model)
    }
    let candidates = referenceCandidates(captureOrder(images, inputs), exposure: exposure.bias)
    let base = candidates[0]
    progress("Measuring camera and local motion")
    let size = 2 * PatchFrame.side
    let inset = 2 * PatchFrame.inset
    let cols = min(12, w / size + 2)
    let rows = min(9, h / size + 2)
    var patches = [ScenePatch]()
    var positions = [SIMD2<Float>]()
    for row in 0..<rows {
      for col in 0..<cols {
        let x = ((w - size) * (2 * col + 1) / (2 * cols)) & ~1
        let y = ((h - size) * (2 * row + 1) / (2 * rows)) & ~1
        let site = PatchSite(
          x: x + inset, y: y + inset, width: 2 * PatchFrame.interior,
          height: 2 * PatchFrame.interior)
        let frames = inputs.indices.map {
          PatchFrame(images.textures[$0], site, models[$0], phases)
        }

        patches.append(ScenePatch(site: site, frames: frames, reference: base))
        positions.append(
          SIMD2(Float(2 * x + size) / Float(w) - 1, Float(2 * y + size) / Float(h) - 1))
      }
    }
    let leastClipped = candidates.map { scores[$0]!.clipped }.min()!
    let safe = candidates.filter { exposure.uniform || scores[$0]!.clipped <= leastClipped + 0.001 }
    let (ref, bestRatio, evidenceSites) = sharpReference(patches, candidates: safe)
    report.sharpnessEvidenceRegions = evidenceSites
    let usable = patches.indices.filter { patches[$0].frames[ref].usable }
    positions = usable.map { positions[$0] }
    patches = usable.map { i in
      var patch = patches[i]
      patch.reference = ref
      return patch
    }
    report.referenceIndex = ref
    report.referenceChanged = ref != exposure.reference
    report.referenceName = inputs[ref].lastPathComponent
    if report.sharpnessEvidenceRegions >= 6 {
      report.referenceSharpnessFraction = 1 / bestRatio
    } else {
      report.reasons.append("limitedSharpnessEvidence")
    }
    if report.referenceChanged {
      report.reasons.append(
        ref == base && exposure.uniform ? "captureOrderReference" : "sharperOrSaferReference")
    }
    var recipe = WorkerSettings(
      mode: "compare", strength: 13, from: 1, to: 22, step: 1, algorithm: "Higher quality",
      tile: "Medium", search: "Medium", exposure: "Off", bitDepth: "Native",
      motionProtection: false, staticDetail: false, postMergeGain: gain,
      referenceIndex: ref, sourceFingerprint: prepared.fingerprint)
    guard exposure.uniform else {
      report.route = "alignedHQ"
      report.reasons.append("bracketedExposure")
      report.settings = recipe
      return report
    }
    report.sampledRegions = patches.count
    let noise = patches.map { $0.anchor.sigma }
    if !noise.isEmpty { report.inputGreenNoiseFraction = middle(noise) }
    guard !patches.isEmpty else {
      report.reasons.append("noUsableSamples")
      return report
    }
    let identity = CameraField(dx: .zero, dy: .zero)
    var cameras = [CameraField?](repeating: nil, count: inputs.count)
    cameras[ref] = identity
    var bad = [[Float]](repeating: [], count: patches.count)
    var supported = [Int](repeating: 0, count: patches.count)
    var varyingLight = false
    var fractional = [Float]()
    for f in inputs.indices {
      if f == ref {
        for p in patches.indices { patches[p].offsets.append(.zero) }
        continue
      }
      let tracks = patches.map { $0.anchor.track($0.frames[f]) }
      cameras[f] =
        CameraField.fit(positions, tracks) ?? CameraField.background(patches, positions, frame: f)
      var biases = [Float]()
      for p in patches.indices {
        guard let model = cameras[f] else {
          patches[p].offsets.append(nil)
          continue
        }
        let guess = model.at(positions[p])
        guard max(abs(guess.x), abs(guess.y)) < Float(PatchFrame.search),
          patches[p].frames[f].usable
        else {
          patches[p].offsets.append(nil)
          continue
        }
        // Global geometry is the independent background witness. A local
        // match following a leaf must not register away the evidence of sway.
        patches[p].offsets.append(guess)
        let m = patches[p].anchor.evidence(
          patches[p].frames[f], shift: guess,
          perX: SIMD2(model.dx.y, model.dy.y) * (4 / Float(w)),
          perY: SIMD2(model.dx.z, model.dy.z) * (4 / Float(h)))
        // A strong broad residual survives both scales. For smaller residuals
        // require a local feature that moves independently of camera geometry.
        let localShift = tracks[p].map { simd_length($0 - guess) } ?? 0
        let includeFine = m.fine >= 0.22 || (localShift > 0.50 && m.strict >= 0.015)
        let affected = includeFine ? max(m.strict, m.fine) : m.strict
        bad[p].append(affected)
        biases.append(m.bias / max(patches[p].anchor.sigma, patches[p].frames[f].sigma))
        if let t = tracks[p], simd_length(t - guess) < 0.48 && affected < 0.08 {
          supported[p] += 1
          fractional.append(simd_length(t - SIMD2(t.x.rounded(), t.y.rounded())))
        }
      }
      if abs(middle(biases)) > 2.0 { varyingLight = true }
    }
    report.matchedFrames = cameras.compactMap { $0 }.count - 1
    for p in patches.indices {
      let sorted = bad[p].sorted(by: >)
      patches[p].motion = sorted.isEmpty ? 0 : sorted[min(1, sorted.count - 1)]
      patches[p].staticTracks = supported[p]
    }
    // Worst sampled location and orientation, including affine variation.
    if cameras.allSatisfy({ $0 != nil }) {
      var bands = [String: Float]()
      var maximum: Float = 0
      for p in positions {
        let d = cameras.map { 2 * $0!.at(p) }
        maximum = max(maximum, d.map(simd_length).max() ?? 0)
        for period in [5, 8, 16] {
          let key = String(period)
          bands[key] = min(bands[key] ?? 1, retention(d, period: Float(period)))
        }
      }
      report.averageRetention = bands
      report.maxCameraShiftPixels = maximum
    }
    let reliable = report.matchedFrames == inputs.count - 1 && inputs.count >= 3
    let moving = patches.indices.filter { patches[$0].motion >= 0.08 }
    let stable = patches.indices.filter {
      patches[$0].staticTracks >= max(2, (inputs.count - 1) / 2) && patches[$0].motion < 0.04
    }
    report.peakMotionFraction = patches.map(\.motion).max()
    report.motionRegions = moving.count
    report.staticFeatureRegions = stable.count
    // Some large excursions defeat the sparse camera fit. Several independent
    // registered frames can still establish local motion, but cannot certify averaging.
    let partialMotion = report.matchedFrames >= max(3, inputs.count / 2) && moving.count >= 3
    if varyingLight || !(reliable || partialMotion) {
      report.reasons.append(varyingLight ? "illuminationChanged" : "insufficientDistributedMatches")
      return report
    }
    if !reliable { report.reasons.append("partialCameraCoverage") }
    let averageCandidate =
      reliable && (report.averageRetention?["5"] ?? 0) >= 0.97
      && (report.maxCameraShiftPixels ?? 99) < 0.45 && moving.isEmpty
      && !bad.contains(where: { ($0.max() ?? 0) >= 0.14 })
    if averageCandidate {
      progress("Checking the full RAW frame for local motion")
      do {
        report.fullFrameCheck = try FullFrameMotionCheck.scan(
          images.textures, models: models, reference: ref, cameras: cameras)
      } catch {
        report.reasons.append("fullFrameCheckIncomplete")
        return report
      }
    }
    let safeAverage = report.fullFrameCheck?.changedWindows == 0
    let witnesses = report.fullFrameCheck?.witnesses ?? []
    if safeAverage {
      report.route = "tripodAverage"
      report.confidence = "high"
      report.recommendedStrength = 23
      report.reasons.append("stationaryAtMeasuredScales")
      recipe = WorkerSettings(
        mode: "single", strength: 23, from: 1, to: 22, step: 1,
        algorithm: "Higher quality", tile: "Medium", search: "Medium",
        exposure: "Off", bitDepth: "Native", referenceIndex: ref,
        sourceFingerprint: prepared.fingerprint)
    } else {
      // One strongly affected area or several recurring, more subtle
      // disagreements justify changing the default recipe.
      let localMotion =
        !witnesses.isEmpty || moving.count >= max(3, (patches.count + 24) / 25)
        || (report.peakMotionFraction ?? 0) >= 0.25
      report.route = localMotion ? "motionProtectedHQ" : "alignedHQ"
      report.confidence = "moderate"
      report.reasons.append(localMotion ? "localizedTemporalDisagreement" : "alignmentPreferred")
      recipe.motionProtection = localMotion
      recipe.staticDetail = stable.count >= 5 && middle(fractional) > 0.17
      if recipe.staticDetail == true { report.reasons.append("repeatableSubpixelFeatures") }
    }
    report.settings = recipe
    let flat = patches.indices.filter {
      let a = patches[$0].anchor
      return patches[$0].motion < 0.03 && !bad[$0].isEmpty && a.signal < 0.9 * a.sigma
    }.sorted { patches[$0].anchor.level < patches[$1].anchor.level }
    // For measuring contrast an edge constrains its normal even when it
    // cannot supply a 2D track for subpixel refinement.
    let detail = patches.indices.filter {
      let a = patches[$0].anchor
      return bad[$0].count >= max(2, report.matchedFrames / 2) && patches[$0].motion < 0.04
        && a.signal > 1.3 * a.sigma
    }.sorted {
      patches[$0].anchor.signal / patches[$0].anchor.sigma > patches[$1].anchor.signal
        / patches[$1].anchor.sigma
    }
    let mixedDetail = Array(detail.prefix(2)) + Array(detail.dropFirst(detail.count / 2)) + detail
    func select(_ sorted: [Int]) -> [Int] {
      var picked = [Int]()
      for i in sorted {
        if picked.allSatisfy({ simd_length(positions[$0] - positions[i]) > 0.24 }) {
          picked.append(i)
        }
        if picked.count == 4 { break }
      }
      return picked
    }
    let flats = select(flat)
    let details = select(mixedDetail)
    let motions =
      recipe.motionProtection == true
      ? select(moving.sorted { patches[$0].motion > patches[$1].motion }) : []
    for (label, indices) in [("shadow", flats), ("texture", details), ("motionEdge", motions)] {
      report.regions += indices.map { SampleRegion(kind: label, area: patches[$0].site) }
    }
    report.regions += witnesses.map { SampleRegion(kind: "motionEdge", area: $0.area) }
    guard measure else { return report }
    guard safeAverage || !(flats.isEmpty && details.isEmpty && motions.isEmpty && witnesses.isEmpty) else {
      report.reasons.append("insufficientComparisonRegions")
      return report
    }
    var initial = report
    initial.recommendedStrength = nil
    initial.settings = nil
    preliminary(initial)
    let fullFrameProbes = witnesses.map {
      MotionTrailProbe($0, textures: images.textures, models: models, reference: ref)
    }
    let options = try recipe.options()
    let shared = cache?.intermediates(options.recipe.geometry) ?? BurstIntermediates(alignment: BurstAlignmentCache(cachesPhaseIndices: true))
    shared.images = images
    let protectMotion = recipe.motionProtection == true
    var measuredOutputs = [Int: MergedRAW]()
    func probe(_ level: Int, originalHQ: Bool = false) throws -> (StrengthMeasurement, MergedRAW) {
      progress(
        originalHQ ? "Measuring original HQ at level 22" : "Measuring level " + String(level))
      return try autoreleasepool {
        let merged = try renderBurstRAW(
          inputs: prepared, progress: status,
          merging_algorithm: originalHQ ? "Higher quality" : options.algorithm,
          tile_size: options.tile, search_distance: options.search, noise_reduction: Double(level),
          exposure_control: "Off", output_bit_depth: "Native", cacheMergedTexture: false,
          shared: shared,
          staticDetail: originalHQ ? false : options.staticDetail,
          postMergeGain: options.postMergeGain, referenceIndex: options.referenceIndex)
        try synchronizeRAW(merged.pixels)
        func output(_ p: Int) -> PatchFrame {
          PatchFrame(merged.pixels, patches[p].site, models[ref], phases)
        }
        let ratios = flats.compactMap { p -> Float? in
          let base = patches[p].anchor.haar
          return base > 0 ? output(p).haar / base : nil
        }
        let contrasts = details.compactMap { p in patches[p].comparison(output(p)).contrast }
        let ghosts = motions.compactMap { p in patches[p].comparison(output(p)).trail }
          + fullFrameProbes.compactMap { $0.trail(merged.pixels, sensor: models[ref]) }
        let measurement = StrengthMeasurement(
          level: level, noiseRatio: ratios.isEmpty ? nil : middle(ratios),
          textureRatio: contrasts.isEmpty ? nil : middle(contrasts),
          weakestTextureRatio: contrasts.min(), trailFraction: ghosts.max())
        return (measurement, merged)
      }
    }
    func measured(_ level: Int, originalHQ: Bool = false) -> StrengthMeasurement? {
      do {
        let (sample, raw) = try probe(level, originalHQ: originalHQ)
        if !originalHQ, var remaining = cache?.probeByteBudget, remaining > 0 {
          let possible = safeAverage ? [sample] : ranked(report.probes + [sample], protectMotion: protectMotion)
          var kept = [Int: MergedRAW]()
          for option in possible {
            if let image = option.level == level ? raw : measuredOutputs[option.level], image.pixels.allocatedSize <= remaining {
              kept[option.level] = image
              remaining -= image.pixels.allocatedSize
            }
          }
          measuredOutputs = kept
        }
        return sample
      } catch {
        report.failedProbeLevel = level
        report.probeIssue = BurstRun.failureText(error)
        report.reasons.append("incompleteStrengthMeasurements")
        report.confidence = "low"
        report.recommendedStrength = nil
        return nil
      }
    }
    func keepRecommendation(_ level: Int) {
      // Only textures survive the probe workspace. Export reopens the current
      // revision of the source frame for DNG metadata.
      if let raw = measuredOutputs[level] {
        cache?.recommendation = (BurstOutputKey(recipe: options.recipe, level: level, reference: ref), raw)
      }
    }
    if safeAverage {
      guard let average = measured(23) else { return report }
      report.probes = [average]
      if let t = average.weakestTextureRatio, t < 0.90 {
        report.route = "review"
        report.confidence = "low"
        report.recommendedStrength = nil
        report.settings = nil
        report.reasons.append("averageLosesMeasuredTexture")
      } else {
        keepRecommendation(23)
      }
      return report
    }
    if report.route == "motionProtectedHQ" {
      guard let control = measured(22, originalHQ: true) else { return report }
      report.originalHQ22 = control
    }
    for level in pilots {
      guard let sample = measured(level) else { return report }
      report.probes.append(sample)
    }
    if let first = ranked(report.probes, protectMotion: protectMotion).first {
      for level in [first.level - 2, first.level + 2]
      where (1...22).contains(level) && !pilots.contains(level) {
        guard let sample = measured(level) else { return report }
        report.probes.append(sample)
      }
      report.probes.sort { $0.level < $1.level }
      let near = ranked(report.probes, protectMotion: protectMotion)
      if let best = near.first {
        report.recommendedStrength = best.level
        recipe.strength = best.level
        recipe.mode = "single"
        let nearby = near.filter { $0.level <= best.level + 4 }
        report.comparisonRange = [best.level, nearby.last!.level]
        report.settings = recipe
        keepRecommendation(best.level)
      }
    } else {
      report.reasons.append("inspectTradeoff")
    }
    return report
  }
}

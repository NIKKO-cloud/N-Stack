import Foundation
import Metal

struct BurstCalibration {
  var shot = SIMD4<Float>(repeating: 0)
  var read = SIMD4<Float>(repeating: 0)
  var phaseBlack = SIMD4<Float>(repeating: -1)
  var greenMask = 0
  var pattern = -1
  var capture = ""
}

enum BackgroundRecovery: String {
  case off
  case fixed = "clean-fixed"
  case edges = "clean-edges"
  case auto = "clean-auto"
  case guided = "clean"
  case guideOnly = "guided-hq"
  case anchorOnly = "anchor-hq"
  case motion = "motion-hq"
  var invalidBurst: AlignmentError {
    switch self {
    case .off: return .invalid_static_detail_burst
    case .motion: return .invalid_motion_burst
    default: return .invalid_clean_burst
    }
  }
  var usesGuide: Bool { self == .guided || self == .guideOnly }
}

final class CleanGeometry {
  var fields = [FrameAlignmentKey: TileAlignment]()
  var padding = SIMD2<Int32>(repeating: 0)
}

// Shared memory layout with BackgroundRecovery.metal. Values are in black-subtracted,
// white-normalized sensor units. Noise is evaluated at a common signal estimate.
struct Sensor {
  var black, span, shot, read, white: SIMD4<Float>
}
private struct Strip {
  var width, height, top, rows, count, anchor, step, mode: Int32
  var pad: SIMD2<Int32>
  var writeTop, writeEnd, minimumSupport: Int32
}

private func median(_ values: [Float]) -> Float {
  guard !values.isEmpty else { return 0 }
  let ordered = values.sorted()
  return (ordered[(ordered.count - 1) / 2] + ordered[ordered.count / 2]) * 0.5
}

// Robust Haar differences on sparse patches supply an empirical noise model for cameras
// without NoiseProfile. Sampling is independent of the target's temporal residual.
func sampleSensor(
  _ texture: MTLTexture, _ metadata: BurstCalibration, _ sensor: inout Sensor
) -> (sharpness: Float, clipped: Float) {
  let width = 20
  guard texture.width >= width, texture.height >= width else { return (0, 1) }
  var clipped = 0
  var sampled = 0
  var measurements = [[(Float, Float)]](repeating: [], count: 4)
  var edges = [(Float, Float, Int)]()
  var pixels = [UInt16](repeating: 0, count: width * width)
  for row in 1...7 {
    for col in 1...9 {
      let x = ((texture.width - width) * col / 10) & ~1
      let y = ((texture.height - width) * row / 8) & ~1
      pixels.withUnsafeMutableBytes {
        texture.getBytes(
          $0.baseAddress!, bytesPerRow: 2 * width,
          from: MTLRegionMake2D(x, y, width, width), mipmapLevel: 0)
      }
      for phase in 0..<4 {
        let black = sensor.black[phase]
        let span = sensor.span[phase]
        var detail = [Float]()
        var gradients = [Float]()
        var light = [Float]()
        for j in stride(from: phase / 2, to: width - 2, by: 2) {
          for i in stride(from: phase % 2, to: width - 2, by: 2) {
            let p = j * width + i
            let a = (Float(pixels[p]) - black) / span
            let b = (Float(pixels[p + 2]) - black) / span
            let c = (Float(pixels[p + 2 * width]) - black) / span
            let d = (Float(pixels[p + 2 * width + 2]) - black) / span
            sampled += 1
            if a >= 0.985 { clipped += 1 }
            guard max(a, b, c, d) < 0.985 else { continue }
            detail.append(abs(a - b - c + d) * 0.5)
            gradients.append((a - b) * (a - b) + (a - c) * (a - c))
            light.append(max(0, (a + b + c + d) * 0.25))
          }
        }
        guard light.count >= 24 else { continue }
        let brightness = median(light)
        let sigma = median(detail) / 0.67449
        measurements[phase].append((brightness, sigma * sigma))
        if metadata.greenMask & (1 << phase) != 0 {
          edges.append((median(gradients), brightness, phase))
        }
      }
    }
  }
  for c in 0..<4 where !(sensor.shot[c] > 0 && sensor.read[c] >= 0) {
    let samples = measurements[c].sorted { $0.0 < $1.0 }
    guard samples.count >= 8 else { continue }
    let n = samples.count / 3
    func estimate(_ group: ArraySlice<(Float, Float)>) -> (Float, Float) {
      let v = group.map { $0.1 }.sorted()
      return (median(group.map { $0.0 }), v[v.count / 3])
    }
    let dark = estimate(samples.prefix(n))
    let bright = estimate(samples.suffix(n))
    let slope = bright.0 - dark.0 > 0.025 ? max(0, (bright.1 - dark.1) / (bright.0 - dark.0)) : 0
    sensor.shot[c] = slope
    sensor.read[c] = max(1 / (sensor.span[c] * sensor.span[c]), dark.1 - slope * dark.0)
  }
  let sharpness = median(
    edges.map { energy, light, c in max(0, energy - 4 * (sensor.shot[c] * light + sensor.read[c])) }
  )
  return (sharpness, Float(clipped) / Float(max(1, sampled)))
}

func burstSensor(_ images: LoadedBurstImages, _ i: Int) -> Sensor? {
  let raw = images.blackLevels[i]
  let m = images.calibration[i]
  var black = SIMD4<Float>(
    Float(max(0, raw[0])), Float(max(0, raw[2])), Float(max(0, raw[1])), Float(max(0, raw[3])))
  for phase in 0..<4 where m.phaseBlack[phase] > 0 { black[phase] = m.phaseBlack[phase] }
  let span = SIMD4<Float>(repeating: Float(images.whiteLevels[i])) - black
  guard span.min() > 0 else {
    return nil
  }
  return Sensor(black: black, span: span, shot: m.shot, read: m.read, white: black + span)
}

func captureOrder(_ images: LoadedBurstImages, _ urls: [URL]) -> [Int] {
  let dates = images.calibration.map(\.capture)
  let useDates = dates.allSatisfy { !$0.isEmpty }
  return urls.indices.sorted { a, b in
    if useDates && dates[a] != dates[b] { return dates[a] < dates[b] }
    let comparison = urls[a].lastPathComponent.localizedStandardCompare(urls[b].lastPathComponent)
    return comparison == .orderedSame ? a < b : comparison == .orderedAscending
  }
}

func referenceCandidates(_ order: [Int], exposure: [Int]) -> [Int] {
  let middle = order.count / 2
  let lowest = exposure.min()!
  // Start with the shortest exposure group even if sparse sampling misses a small highlight.
  // Rank the nearest five eligible captures, including when the middle capture is overexposed.
  return order.indices.filter { exposure[order[$0]] == lowest }
    .sorted {
      abs($0 - middle) == abs($1 - middle) ? $0 < $1 : abs($0 - middle) < abs($1 - middle)
    }
    .prefix(5).map { order[$0] }
}

func chooseReference(_ candidates: [Int], scores: [Int: (sharpness: Float, clipped: Float)],
                     bracketed: Bool, fallback defaultReference: Int) -> Int {
  let minimumClipped = candidates.compactMap { scores[$0]?.clipped }.min() ?? 0
  let safe = candidates.filter {
    !bracketed || (scores[$0]?.clipped ?? 1) <= minimumClipped + 0.001
  }
  let threshold = (safe.compactMap { scores[$0]?.sharpness }.max() ?? 0) * 0.95
  return safe.first { (scores[$0]?.sharpness ?? 0) >= threshold } ?? defaultReference
}

private final class RecoveryKernels {
  let pack, classify, context, restore: MTLComputePipelineState
  let guide, refine, ringField: MTLComputePipelineState
  let motionScores, motionMerge: MTLComputePipelineState
  init() throws {
    let lib: MTLLibrary
    if mfl.functionNames.contains("backgroundPack") {
      lib = mfl
    } else if let url = Bundle.main.url(forResource: "BackgroundRecovery", withExtension: "metal") {
      lib = try device.makeLibrary(source: String(contentsOf: url), options: nil)
    } else {
      throw ImageIOError.metal_error
    }
    func pipeline(_ name: String) throws -> MTLComputePipelineState {
      guard let fn = lib.makeFunction(name: name) else { throw ImageIOError.metal_error }
      return try device.makeComputePipelineState(function: fn)
    }
    pack = try pipeline("backgroundPack")
    classify = try pipeline("backgroundClassify")
    context = try pipeline("backgroundContext")
    restore = try pipeline("backgroundRestore")
    ringField = try pipeline("backgroundRingField")
    guide = try pipeline("backgroundGuide")
    refine = try pipeline("backgroundRefine")
    motionScores = try pipeline("motionScores")
    motionMerge = try pipeline("motionMerge")
  }
}
private let recoveryPipelines = Result { try RecoveryKernels() }

final class BackgroundCleaner {
  let geometry = CleanGeometry()
  var staticGuide: StaticDetailGuide?
  var guidedPasses = [Int: [Int: TileAlignment]]()
  let mode: BackgroundRecovery
  let reference: Int
  private let images: LoadedBurstImages
  private let sensors: [Sensor]
  private let minimumSupport: Int32
  private let order: [Int]
  private let kernels: RecoveryKernels
  private let referenceURL: URL
  private lazy var eyeRegions = ReferenceEyes.regions(
    in: images.textures[reference], url: referenceURL,
    black: sensors[reference].black, span: sensors[reference].span,
    greenMask: images.calibration[reference].greenMask)

  init(
    _ images: LoadedBurstImages, urls: [URL], mode: BackgroundRecovery, exposure: [Int],
    defaultReference: Int, fixedReference: Int? = nil
  ) throws {
    self.images = images
    self.mode = mode
    kernels = try recoveryPipelines.get()
    let order = captureOrder(images, urls)
    self.order = order
    let bracketed = exposure.contains { $0 != exposure[0] }
    minimumSupport = bracketed ? Int32(urls.count / 2 + 1) : 3
    let candidates = referenceCandidates(order, exposure: exposure)
    let scoreReference = fixedReference == nil && (mode == .auto || mode == .anchorOnly || mode.usesGuide)
    var models = [Sensor]()
    var scores = [Int: (sharpness: Float, clipped: Float)]()
    for i in urls.indices {
      let m = images.calibration[i]
      guard var model = burstSensor(images, i) else { throw mode.invalidBurst }
      if m.shot.min() <= 0 || (scoreReference && candidates.contains(i)) {
        scores[i] = sampleSensor(images.textures[i], m, &model)
      }
      models.append(model)
    }
    if let fixedReference {
      reference = fixedReference
    } else if scoreReference {
      reference = chooseReference(candidates, scores: scores, bracketed: bracketed, fallback: defaultReference)
    } else {
      reference = defaultReference
    }
    if bracketed {
      for i in models.indices {
        // Express samples and their shot/read variance in the reference's linear units.
        // Keep the physical saturation threshold separate from the scaled span.
        let gain = exp2(Float(exposure[reference] - exposure[i]) / 100)
        guard gain.isFinite && gain > 0 else {
          throw mode.invalidBurst
        }
        models[i].span /= gain
        models[i].shot *= gain
        models[i].read *= gain * gain
      }
    }
    sensors = models
    referenceURL = urls[reference]
  }

  private func run(
    _ cmd: MTLCommandBuffer, _ pipeline: MTLComputePipelineState, _ width: Int, _ height: Int,
    _ bindings: (MTLComputeCommandEncoder) -> Void
  ) throws {
    guard let e = cmd.makeComputeCommandEncoder() else { throw ImageIOError.metal_error }
    e.setComputePipelineState(pipeline)
    bindings(e)
    let w = min(pipeline.threadExecutionWidth, 16)
    let h = min(8, pipeline.maxTotalThreadsPerThreadgroup / w)
    e.dispatchThreads(
      MTLSize(width: width, height: height, depth: 1),
      threadsPerThreadgroup: MTLSize(width: w, height: h, depth: 1))
    e.endEncoding()
  }

  private func buffer(_ size: Int) throws -> MTLBuffer {
    guard size > 0, size <= device.maxBufferLength,
      let b = device.makeBuffer(length: size, options: .storageModePrivate)
    else { throw ImageIOError.metal_error }
    return b
  }

  func prepareStaticGuide(_ coarse: [Int: TileAlignment], padding: SIMD2<Int32>) throws {
    staticGuide = try StaticDetailGuide(raw: images.textures, sensors: sensors, reference: reference,
                                        order: order, coarse: coarse, padding: padding)
  }

  func refine(_ coarse: [Int: TileAlignment], padding: SIMD2<Int32>) throws -> [Int: TileAlignment]
  {
    let n = order.count
    let anchor = order.firstIndex(of: reference)!
    let fields = order.map { coarse[$0] }
    guard let first = coarse.values.first else { throw ImageIOError.metal_error }
    let cw = images.textures[reference].width / 2
    let ch = images.textures[reference].height / 2
    let sortedSensors = order.map { sensors[$0] }
    guard
      let meta = device.makeBuffer(
        bytes: sortedSensors, length: n * MemoryLayout<Sensor>.stride, options: .storageModeShared)
    else { throw ImageIOError.metal_error }
    let gw = first.vectors.width
    let gh = first.vectors.height
    let step = first.layout.tile_size / 2
    var info = Strip(
      width: Int32(cw), height: Int32(ch), top: 0, rows: 0, count: Int32(n), anchor: Int32(anchor),
      step: Int32(step), mode: mode == .fixed ? 0 : 1, pad: padding, writeTop: 0, writeEnd: 0,
      minimumSupport: minimumSupport)
    let guideCount = min(5, n)
    var guideIDs = (0..<guideCount).map { Int32(($0 * (n - 1)) / (guideCount - 1)) }
    if !guideIDs.contains(Int32(anchor)) { guideIDs[guideCount / 2] = Int32(anchor) }
    var refined = [Int: TileAlignment]()
    let guide = try buffer(gw * gh * guideCount * 16 * MemoryLayout<Float>.stride)
    guard let prep = command_queue.makeCommandBuffer() else { throw ImageIOError.metal_error }
    for (g, id) in guideIDs.enumerated() {
      var index = SIMD4<Int32>(id, Int32(g), Int32(gw), Int32(gh))
      try run(prep, kernels.guide, gw, gh) { e in
        e.setTexture(images.textures[order[Int(id)]], index: 0)
        e.setTexture(fields[Int(id)]?.vectors ?? first.vectors, index: 1)
        e.setBuffer(guide, offset: 0, index: 0)
        e.setBuffer(meta, offset: 0, index: 1)
        e.setBytes(&info, length: MemoryLayout<Strip>.stride, index: 2)
        e.setBytes(&index, length: 16, index: 3)
      }
    }
    for f in 0..<n where f != anchor {
      let descriptor = MTLTextureDescriptor.texture2DDescriptor(
        pixelFormat: .rg16Sint, width: gw, height: gh, mipmapped: false)
      descriptor.usage = [.shaderRead, .shaderWrite]
      descriptor.storageMode = .private
      guard let vectors = device.makeTexture(descriptor: descriptor) else {
        throw ImageIOError.metal_error
      }
      refined[order[f]] = TileAlignment(vectors: vectors, layout: first.layout)
      var index = SIMD4<Int32>(Int32(f), Int32(guideCount), Int32(gw), Int32(gh))

      try run(prep, kernels.refine, gw, gh) { e in
        e.setTexture(images.textures[order[f]], index: 0)
        e.setTexture(fields[f]?.vectors ?? first.vectors, index: 1)
        e.setBuffer(guide, offset: 0, index: 0)
        e.setBuffer(meta, offset: 0, index: 1)
        e.setBytes(&info, length: MemoryLayout<Strip>.stride, index: 2)
        e.setBytes(&index, length: 16, index: 3)
        e.setTexture(vectors, index: 2)
        e.setBytes(&guideIDs, length: guideIDs.count * 4, index: 5)

      }
    }
    prep.commit()
    prep.waitUntilCompleted()
    if let error = prep.error { throw error }
    return refined
  }

  func apply(to output: MTLTexture, hotPixels: MTLTexture) throws {
    let n = order.count
    let anchor = order.firstIndex(of: reference)!
    let fields = order.map {
      geometry.fields[FrameAlignmentKey(frame: $0, reference: reference, pass: .frequency(3))]
    }
    guard let first = fields.compactMap({ $0 }).first,
      fields.enumerated().allSatisfy({ $0.offset == anchor || $0.element != nil })
    else { throw ImageIOError.metal_error }
    let cw = output.width / 2
    let ch = output.height / 2
    guard cw > 0, ch > 0 else { return }
    let protectMotion = mode == .motion
    let eyes = mode == .fixed || protectMotion ? [] : eyeRegions
    var eyeCount = UInt32(eyes.count)
    let boxes = eyes.isEmpty ? [SIMD4<UInt32>.zero] : eyes
    guard
      let eyeBuffer = device.makeBuffer(
        bytes: boxes, length: boxes.count * MemoryLayout<SIMD4<UInt32>>.stride,
        options: .storageModeShared)
    else { throw ImageIOError.metal_error }
    let sortedSensors = order.map { sensors[$0] }
    guard
      let meta = device.makeBuffer(
        bytes: sortedSensors, length: n * MemoryLayout<Sensor>.stride, options: .storageModeShared)
    else { throw ImageIOError.metal_error }
    let gw = first.vectors.width
    let gh = first.vectors.height
    let step = first.layout.tile_size / 2
    var info = Strip(
      width: Int32(cw), height: Int32(ch), top: 0, rows: 0, count: Int32(n), anchor: Int32(anchor),
      step: Int32(step), mode: mode == .fixed ? 0 : 1, pad: geometry.padding, writeTop: 0,
      writeEnd: 0, minimumSupport: minimumSupport)
    let prepare = protectMotion ? nil : command_queue.makeCommandBuffer()
    guard protectMotion || prepare != nil else { throw ImageIOError.metal_error }
    var backgroundFields = [Int: MTLTexture]()
    for (f, source) in fields.enumerated() {
      guard let source = source else { continue }
      guard let prepare = prepare else {
        backgroundFields[f] = source.vectors
        continue
      }
      let descriptor = MTLTextureDescriptor.texture2DDescriptor(
        pixelFormat: .rg16Sint, width: gw, height: gh, mipmapped: false)
      descriptor.usage = [.shaderRead, .shaderWrite]
      descriptor.storageMode = .private
      guard let field = device.makeTexture(descriptor: descriptor) else {
        throw ImageIOError.metal_error
      }
      try run(prepare, kernels.ringField, gw, gh) { e in
        e.setTexture(source.vectors, index: 0)
        e.setTexture(field, index: 1)
      }
      backgroundFields[f] = field
    }
    prepare?.commit()
    let halo = protectMotion ? 2 : 16
    let bytesPerCell = protectMotion ? n * 10 + 2 : n * 8 + 36
    let stripe = max(8, min(128, (48 * 1024 * 1024) / (cw * bytesPerCell) - 2 * halo))
    let maxRows = min(ch, stripe + 2 * halo)
    let observations = try buffer(cw * maxRows * n * 8)
    // Motion protection stores one half-precision residual per frame and one activity value
    // per cell. Background recovery instead stores a two-state decision and its spatial vote.
    let evidence = try buffer(cw * maxRows * (protectMotion ? n * 2 : 32))
    let spatial = try buffer(cw * maxRows * (protectMotion ? 2 : 4))
    for begin in stride(from: 0, to: ch, by: stripe) {
      let end = min(ch, begin + stripe)
      let top = max(0, begin - halo)
      let rows = min(ch, end + halo) - top
      info.top = Int32(top)
      info.rows = Int32(rows)
      info.writeTop = Int32(begin)
      info.writeEnd = Int32(end)
      guard let cmd = command_queue.makeCommandBuffer() else { throw ImageIOError.metal_error }
      for f in 0..<n {
        var index = SIMD4<Int32>(Int32(f), 0, Int32(gw), Int32(gh))
        try run(cmd, kernels.pack, cw, rows) { e in
          e.setTexture(images.textures[order[f]], index: 0)
          e.setTexture(hotPixels, index: 1)
          e.setTexture(backgroundFields[f] ?? first.vectors, index: 2)
          e.setBuffer(meta, offset: 0, index: 1)
          e.setBytes(&info, length: MemoryLayout<Strip>.stride, index: 2)
          e.setBytes(&index, length: 16, index: 3)
          e.setBuffer(observations, offset: 0, index: 4)
        }
      }
      func bindEvidence(_ e: MTLComputeCommandEncoder) {
        e.setBuffer(observations, offset: 0, index: 0)
        e.setBuffer(meta, offset: 0, index: 1)
        e.setBytes(&info, length: MemoryLayout<Strip>.stride, index: 2)
        e.setBuffer(evidence, offset: 0, index: 3)
      }
      try run(cmd, protectMotion ? kernels.motionScores : kernels.classify, cw, rows) { e in
        bindEvidence(e)
        if protectMotion { e.setBuffer(spatial, offset: 0, index: 4) }
      }
      if !protectMotion {
        try run(cmd, kernels.context, cw, rows) { e in
          bindEvidence(e)
          e.setBuffer(spatial, offset: 0, index: 4)
        }
      }
      try run(cmd, protectMotion ? kernels.motionMerge : kernels.restore, cw, end - begin) { e in
        bindEvidence(e)
        e.setBuffer(spatial, offset: 0, index: 4)
        if !protectMotion {
          e.setBuffer(eyeBuffer, offset: 0, index: 5)
          e.setBytes(&eyeCount, length: MemoryLayout<UInt32>.stride, index: 6)
        }
        e.setTexture(output, index: 0)
      }
      cmd.commit()
      cmd.waitUntilCompleted()
      if let error = cmd.error ?? prepare?.error { throw error }
    }
    if protectMotion {
      print("Motion-safe HQ, reference \(reference), \(n) frames")
    } else {
      print(
        "Background recovery \(mode.rawValue), reference \(reference), \(n) frames, \(eyeCount) detected eye regions"
      )
    }
  }
}

import Foundation
import Metal
import simd

private struct MotionWindowState {
  var seen: UInt32
  var score: Float
  var frame, phase: UInt32
}

struct MotionWitness: Codable {
  let area: PatchSite
  let frameIndex, cfaPhase: Int
  let score: Float

  // The four-by-four samples of this CFA phase span seven native RAW pixels.
  func samples(_ texture: MTLTexture, _ sensor: Sensor) -> [Float] {
    var raw = [UInt16](repeating: 0, count: 49)
    raw.withUnsafeMutableBytes {
      texture.getBytes($0.baseAddress!, bytesPerRow: 14,
        from: MTLRegionMake2D(area.x, area.y, 7, 7), mipmapLevel: 0)
    }
    return (0..<16).map { i in
      (Float(raw[(i / 4) * 14 + (i % 4) * 2]) - sensor.black[cfaPhase]) / sensor.span[cfaPhase]
    }
  }
}

struct FullFrameMotionCheck: Codable {
  let comparedFrames, checkedWindows, changedWindows: Int
  let witnesses: [MotionWitness]

  private static let pipeline = Result { () throws -> MTLComputePipelineState in
    guard let function = mfl.makeFunction(name: "checkAverageMotion") else { throw ImageIOError.metal_error }
    return try device.makeComputePipelineState(function: function)
  }

  static func scan(_ textures: [MTLTexture], models: [Sensor], reference: Int,
                   cameras: [CameraField?]) throws -> Self {
    let anchor = textures[reference]
    let w = anchor.width, h = anchor.height
    let cols = (w - 8 + 3) / 4 + 1, rows = (h - 8 + 3) / 4 + 1
    let count = cols * rows
    let stateSize = count * MemoryLayout<MotionWindowState>.stride
    let kernel = try pipeline.get()
    guard let buffer = device.makeBuffer(length: stateSize, options: .storageModeShared) else {
      throw ImageIOError.metal_error
    }
    buffer.contents().initializeMemory(as: UInt8.self, repeating: 0, count: stateSize)
    var anchorSensor = models[reference]
    for model in models {
      guard (0..<4).allSatisfy({ phase in
        let shot = model.shot[phase], read = model.read[phase]
        return shot.isFinite && read.isFinite && shot >= 0 && read >= 0 && (shot > 0 || read > 0)
      }) else { throw AlignmentError.invalid_motion_burst }
    }
    // Reuse a single window map across the burst. Completing each pass bounds
    // command-buffer latency and makes votes from different frames independent writes.
    for f in textures.indices where f != reference {
      guard var camera = cameras[f], let cmd = command_queue.makeCommandBuffer(),
        let e = cmd.makeComputeCommandEncoder() else { throw ImageIOError.metal_error }
      var sensor = models[f], index = UInt32(f)
      e.setComputePipelineState(kernel)
      e.setTexture(anchor, index: 0)
      e.setTexture(textures[f], index: 1)
      e.setBuffer(buffer, offset: 0, index: 0)
      e.setBytes(&anchorSensor, length: MemoryLayout<Sensor>.stride, index: 1)
      e.setBytes(&sensor, length: MemoryLayout<Sensor>.stride, index: 2)
      e.setBytes(&camera.dx, length: MemoryLayout<SIMD3<Float>>.stride, index: 3)
      e.setBytes(&camera.dy, length: MemoryLayout<SIMD3<Float>>.stride, index: 4)
      e.setBytes(&index, length: MemoryLayout<UInt32>.stride, index: 5)
      let width = min(16, kernel.threadExecutionWidth)
      e.dispatchThreads(MTLSize(width: cols, height: rows, depth: 1), threadsPerThreadgroup:
        MTLSize(width: width, height: min(8, kernel.maxTotalThreadsPerThreadgroup / width), depth: 1))
      e.endEncoding()
      cmd.commit()
      cmd.waitUntilCompleted()
      guard cmd.status == .completed else { throw cmd.error ?? ImageIOError.metal_error }
    }
    let states = buffer.contents().bindMemory(to: MotionWindowState.self, capacity: count)
    var changed = 0
    // Bound the number of ranking candidates even if a large subject changed.
    // Equal scores keep the first position in sensor scan order.
    var bins = [Int: Int]()
    for i in 0..<count where states[i].score > 0 {
      changed += 1
      let key = (i / cols / 8) * ((cols + 7) / 8) + (i % cols / 8)
      if let old = bins[key], states[old].score >= states[i].score { continue }
      bins[key] = i
    }
    let ranked = bins.values.sorted {
      states[$0].score == states[$1].score ? $0 < $1 : states[$0].score > states[$1].score
    }
    var witnesses = [MotionWitness]()
    for i in ranked {
      let state = states[i], phase = Int(state.phase)
      func origin(_ tile: Int, _ size: Int, _ offset: Int) -> Int {
        2 * min(2 * tile, (size + 1 - offset) / 2 - 4) + offset
      }
      let x = origin(i % cols, w, phase % 2), y = origin(i / cols, h, phase / 2)
      guard witnesses.allSatisfy({ max(abs($0.area.x - x), abs($0.area.y - y)) >= 8 }) else { continue }
      witnesses.append(MotionWitness(area: PatchSite(x: x, y: y, width: 7, height: 7),
        frameIndex: Int(state.frame), cfaPhase: phase, score: state.score))
      if witnesses.count == 4 { break }
    }
    return Self(comparedFrames: textures.count - 1, checkedWindows: count,
                changedWindows: changed, witnesses: witnesses)
  }
}

// Grade the actual location, colour and frame that vetoed the average. The
// existing green-patch median can miss a red target or a single-frame excursion.
struct MotionTrailProbe {
  let witness: MotionWitness
  private let anchor, differences: [Float]
  private let interior: ArraySlice<Int>

  init(_ witness: MotionWitness, textures: [MTLTexture], models: [Sensor], reference: Int) {
    self.witness = witness
    let base = witness.samples(textures[reference], models[reference])
    anchor = base
    let other = witness.samples(textures[witness.frameIndex], models[witness.frameIndex])
    let delta = zip(other, base).map(-)
    differences = delta
    // Trim the extremes so a defective photosite cannot dominate the projection.
    interior = delta.indices.sorted { delta[$0] < delta[$1] }[2..<14]
  }

  func trail(_ texture: MTLTexture, sensor: Sensor) -> Float? {
    let output = witness.samples(texture, sensor)
    var dot: Float = 0, energy: Float = 0
    for i in interior {
      dot += (output[i] - anchor[i]) * differences[i]
      energy += differences[i] * differences[i]
    }
    return energy > 0 ? max(0, dot / energy) : nil
  }
}

import Foundation
import Metal

private final class DetailKernels {
  let luma, gradients, features, direct, triangle, blocks, resample, merge: MTLComputePipelineState

  init() throws {
    func library(_ name: String, containing kernel: String) throws -> MTLLibrary {
      if mfl.functionNames.contains(kernel) { return mfl }
      guard let url = Bundle.main.url(forResource: name, withExtension: "metal") else {
        throw ImageIOError.metal_error
      }
      return try device.makeLibrary(source: String(contentsOf: url), options: nil)
    }
    let guide = try library("StaticDetail", containing: "detailTriangle")
    let frequency = try library("StaticDetailMerge", containing: "merge_static_frequency_domain")
    func pipeline(_ name: String, in lib: MTLLibrary) throws -> MTLComputePipelineState {
      guard let fn = lib.makeFunction(name: name) else { throw ImageIOError.metal_error }
      return try device.makeComputePipelineState(function: fn)
    }
    luma = try pipeline("detailLuma", in: guide)
    gradients = try pipeline("detailGradients", in: guide)
    features = try pipeline("detailFeatures", in: guide)
    direct = try pipeline("detailDirect", in: guide)
    triangle = try pipeline("detailTriangle", in: guide)
    blocks = try pipeline("detailBlocks", in: guide)
    resample = try pipeline("detailResample", in: guide)
    merge = try pipeline("merge_static_frequency_domain", in: frequency)
  }
}
private let detailKernels = Result { try DetailKernels() }

private func detailTexture(_ format: MTLPixelFormat, _ w: Int, _ h: Int) throws -> MTLTexture {
  let desc = MTLTextureDescriptor.texture2DDescriptor(
    pixelFormat: format, width: w, height: h, mipmapped: false)
  desc.usage = [.shaderRead, .shaderWrite]
  desc.storageMode = .private
  guard let texture = device.makeTexture(descriptor: desc) else { throw ImageIOError.metal_error }
  return texture
}

private func encodeDetail(
  _ cmd: MTLCommandBuffer, _ kernel: MTLComputePipelineState,
  _ textures: [MTLTexture], _ bindings: (MTLComputeCommandEncoder) -> Void = { _ in }
) throws {
  guard let e = cmd.makeComputeCommandEncoder(), let out = textures.last else {
    throw ImageIOError.metal_error
  }
  e.setComputePipelineState(kernel)
  for (i, t) in textures.enumerated() { e.setTexture(t, index: i) }
  bindings(e)
  let width = min(16, kernel.threadExecutionWidth)
  e.dispatchThreads(
    MTLSize(width: out.width, height: out.height, depth: 1),
    threadsPerThreadgroup: MTLSize(
      width: width, height: min(8, kernel.maxTotalThreadsPerThreadgroup / width), depth: 1))
  e.endEncoding()
}

private func finishDetail(_ cmd: MTLCommandBuffer) throws {
  cmd.commit()
  cmd.waitUntilCompleted()
  if let error = cmd.error { throw error }
}

// Only compact absolute displacement maps survive construction. Full-resolution
// guide planes are streamed, with two witnesses for leave-one-frame-out checks.
final class StaticDetailGuide {
  private let kernels: DetailKernels
  private let layout: SIMD4<Int32>  // first-pass padding in RAW pixels, step in Bayer cells
  private let maps: [Int: MTLTexture]
  private let sensorSize: SIMD2<Int32>
  private let white: [SIMD4<Float>]
  private let anchorIndex: Int
  var mergePipeline: MTLComputePipelineState { kernels.merge }

  init(
    raw: [MTLTexture], sensors: [Sensor], reference: Int, order: [Int],
    coarse: [Int: TileAlignment], padding: SIMD2<Int32>
  ) throws {
    guard let first = coarse.values.first else { throw ImageIOError.metal_error }
    let k = try detailKernels.get()
    let grid = SIMD4<Int32>(padding.x, padding.y, Int32(first.layout.tile_size / 2), 0)
    let w = first.vectors.width
    let h = first.vectors.height
    func command() throws -> MTLCommandBuffer {
      guard let cmd = command_queue.makeCommandBuffer() else { throw ImageIOError.metal_error }
      return cmd
    }
    func plane(_ f: Int, _ cmd: MTLCommandBuffer) throws -> MTLTexture {
      let mosaic = raw[f]
      let light = try detailTexture(.rg16Float, mosaic.width / 2, mosaic.height / 2)
      let result = try detailTexture(.rgba16Float, light.width, light.height)
      var sensor = sensors[f]
      try encodeDetail(cmd, k.luma, [mosaic, light]) {
        $0.setBytes(&sensor, length: MemoryLayout<Sensor>.stride, index: 0)
      }
      try encodeDetail(cmd, k.gradients, [light, result])
      return result
    }
    func gridBytes(_ e: MTLComputeCommandEncoder) {
      var value = grid
      e.setBytes(&value, length: 16, index: 0)
    }
    // Shot/read variance of the mean of the four calibrated CFA samples.
    func noise(_ f: Int) -> SIMD2<Float> {
      let s = sensors[f]
      let shot = (s.shot.x + s.shot.y + s.shot.z + s.shot.w) / 16
      let read = (s.read.x + s.read.y + s.read.z + s.read.w) / 16
      return SIMD2(shot, max(read, 0.25 / (s.span.max() * s.span.max())))
    }
    let setup = try command()
    let anchor = try plane(reference, setup)
    let features = try detailTexture(.rgba16Float, w, h)
    var anchorNoise = noise(reference)
    try encodeDetail(setup, k.features, [anchor, features]) {
      gridBytes($0)
      $0.setBytes(&anchorNoise, length: 8, index: 1)
    }
    try finishDetail(setup)
    func pair(_ f: Int, _ cmd: MTLCommandBuffer) throws -> (plane: MTLTexture, field: MTLTexture) {
      guard let field = coarse[f] else { throw ImageIOError.metal_error }
      let src = try plane(f, cmd)
      let direct = try detailTexture(.rgba32Float, w, h)
      var model = noise(reference) + noise(f)
      try encodeDetail(cmd, k.direct, [anchor, src, features, field.vectors, direct]) {
        gridBytes($0)
        $0.setBytes(&model, length: 8, index: 1)
      }
      return (src, direct)
    }
    let others = order.filter { $0 != reference }
    guard let early = others.first, let late = others.last, early != late else {
      throw ImageIOError.metal_error
    }
    var witnesses = [Int: (plane: MTLTexture, field: MTLTexture)]()
    for f in [early, late] {
      let cmd = try command()
      witnesses[f] = try pair(f, cmd)
      try finishDetail(cmd)
    }
    var result = [Int: MTLTexture]()
    for (index, f) in others.enumerated() {
      let cmd = try command()
      let current = try witnesses[f] ?? pair(f, cmd)
      let witnessID = index < others.count / 2 ? late : early
      guard let witness = witnesses[witnessID], f != witnessID else {
        throw ImageIOError.metal_error
      }
      let joint = try detailTexture(.rgba32Float, w, h)
      var model = noise(f) + noise(witnessID)
      try encodeDetail(
        cmd, k.triangle, [witness.plane, current.plane, witness.field, current.field, joint]
      ) {
        gridBytes($0)
        $0.setBytes(&model, length: 8, index: 1)
      }
      try finishDetail(cmd)
      result[f] = joint
    }
    kernels = k
    layout = grid
    maps = result
    sensorSize = SIMD2(Int32(raw[reference].width), Int32(raw[reference].height))
    // prepare_texture equalizes exposure around the black level. A saturated
    // donor can thus be below the anchor's white level in the prepared image.
    white = sensors.map { s in
      s.black + (s.white - s.black - SIMD4<Float>(repeating: 2)) * ((s.white - s.black) / s.span)
    }
    anchorIndex = reference
  }

  func correct(
    _ source: MTLTexture, reference: MTLTexture, frame: Int, field: TileAlignment,
    padding: SIMD2<Int32>, crop: SIMD2<Int32>, tiles: TileInfo
  ) throws -> (image: MTLTexture, shifts: MTLTexture) {
    guard let map = maps[frame], let cmd = command_queue.makeCommandBuffer() else {
      throw ImageIOError.metal_error
    }
    let shifts = try detailTexture(.rg16Float, tiles.n_tiles_x, tiles.n_tiles_y)
    let corrected = try detailTexture(source.pixelFormat, source.width, source.height)
    corrected.label = source.label
    var grid = layout
    var geometry = SIMD4<Int32>(padding.x, padding.y, crop.x, crop.y)
    var size = sensorSize
    var anchorWhite = white[anchorIndex]
    var sourceWhite = white[frame]
    try encodeDetail(cmd, kernels.blocks, [reference, source, map, field.vectors, shifts]) {
      $0.setBytes(&grid, length: 16, index: 0)
      $0.setBytes(&geometry, length: 16, index: 1)
      $0.setBytes(&size, length: 8, index: 2)
      $0.setBytes(&anchorWhite, length: 16, index: 3)
      $0.setBytes(&sourceWhite, length: 16, index: 4)
    }
    try encodeDetail(cmd, kernels.resample, [source, shifts, corrected])
    try finishDetail(cmd)
    return (corrected, shifts)
  }
}

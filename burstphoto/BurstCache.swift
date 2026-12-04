import Foundation
import Metal

final class BurstAlignmentCache {
    let cachesPhaseIndices: Bool
    private let byteLimit = Int(min(96 * 1024 * 1024, ProcessInfo.processInfo.physicalMemory / 128))
    private var bytes = 0
    private(set) var fields = [FrameAlignmentKey: TileAlignment]()
    private(set) var phases = [FrequencyPhaseKey: MTLTexture]()
    var remainingBytes: Int { byteLimit - bytes }

    init(cachesPhaseIndices: Bool = false) {
        self.cachesPhaseIndices = cachesPhaseIndices
    }

    func store(_ field: TileAlignment, at key: FrameAlignmentKey) {
        guard fields[key] == nil, field.vectors.allocatedSize <= remainingBytes else { return }
        fields[key] = field
        bytes += field.vectors.allocatedSize
    }

    func store(_ phase: MTLTexture, at key: FrequencyPhaseKey) {
        phases[key] = phase
        bytes += phase.allocatedSize
    }
}

// Owned by the serial burst queue. A source revision scopes all cached work.
final class BurstWorkCache {
    private var sources = [URL]()
    private var rawKeys = [String]()
    private let cachesPhaseIndices: Bool
    private var geometries = [(key: BurstGeometry, alignment: BurstAlignmentCache)]()
    private let textures = NSCache<NSString, ImageCacheWrapper>()
    private var singleFusion: (key: FusionKey, texture: MTLTexture)?
    private var pressured = false
    var recommendation: (key: BurstOutputKey, raw: MergedRAW)?

    var probeByteBudget: Int {
        pressured ? 0 : Int(min(256 * 1024 * 1024, ProcessInfo.processInfo.physicalMemory / 64))
    }

    init(cachesPhaseIndices: Bool = true) {
        self.cachesPhaseIndices = cachesPhaseIndices
        textures.totalCostLimit = Int(min(768 * 1024 * 1024, ProcessInfo.processInfo.physicalMemory / 16))
    }

    func select(_ inputs: [URL]) {
        guard sources != inputs else { return }
        discard()
        sources = inputs
    }

    func prepare(_ inputs: PreparedInputs) {
        guard rawKeys != inputs.keys else { return }
        discard()
        rawKeys = inputs.keys
    }

    func read(_ inputs: PreparedInputs) throws -> RawBurst {
        prepare(inputs)
        let images = try load_images(inputs.dngs, keys: inputs.keys, textureCache: pressured ? nil : textures)
        return RawBurst(inputs, images: images)
    }

    func alignment(for geometry: BurstGeometry, inputs: PreparedInputs) -> BurstAlignmentCache {
        prepare(inputs)
        if pressured { return BurstAlignmentCache() }
        let entry: (key: BurstGeometry, alignment: BurstAlignmentCache)
        if let index = geometries.firstIndex(where: { $0.key == geometry }) {
            entry = geometries.remove(at: index)
        } else {
            if geometries.count == 2 { geometries.removeFirst() }
            entry = (geometry, BurstAlignmentCache(cachesPhaseIndices: cachesPhaseIndices))
        }
        geometries.append(entry)
        return entry.alignment
    }

    func copySingleFusion(for key: FusionKey, inputs: PreparedInputs) -> MTLTexture? {
        guard inputs.keys == rawKeys, let singleFusion, singleFusion.key == key else { return nil }
        return copyFusionTexture(singleFusion.texture)
    }

    func keepSingleFusion(_ texture: MTLTexture, key: FusionKey, inputs: PreparedInputs) {
        guard inputs.keys == rawKeys, !pressured, let snapshot = copyFusionTexture(texture) else { return }
        singleFusion = (key, snapshot)
    }

    func discardSingleFusion() { singleFusion = nil }

    func memoryPressure(_ event: DispatchSource.MemoryPressureEvent) {
        pressured = event.contains(.warning) || event.contains(.critical)
        if pressured { discard() }
    }

    func discard() {
        textures.removeAllObjects()
        rawKeys.removeAll()
        geometries.removeAll()
        recommendation = nil
        discardSingleFusion()
    }
}

// Private to one comparison. A may save a snapshot and B may consume it once.
final class PairFusionCache {
    enum Stage: Equatable { case complete, beforeMotion }

    struct Snapshot {
        let texture: MTLTexture
        let padding: SIMD2<Int32>?
        let fields: [FrameAlignmentKey: TileAlignment]
    }

    let stage: Stage
    private var entry: (key: FusionKey, snapshot: Snapshot)?

    init?(_ recipes: [MergeRecipe]?) {
        guard let recipes, recipes.count == 2 else { return nil }
        let a = recipes[0], b = recipes[1]
        guard a.tile == b.tile, a.search == b.search, (a.exposure == .off) == (b.exposure == .off),
              a.staticDetail == b.staticDetail, a.postMergeGain == b.postMergeGain else { return nil }
        if a.algorithm == b.algorithm {
            stage = .complete
        } else if Set([a.algorithm, b.algorithm]) == [.hq, .motionHQ] {
            stage = .beforeMotion
        } else {
            return nil
        }
    }

    func take(for key: FusionKey, side: ComparisonSide?) -> Snapshot? {
        guard side == .b else { return nil }
        defer { entry = nil }
        guard let entry, entry.key == reuseKey(key) else { return nil }
        return entry.snapshot
    }

    func save(_ texture: MTLTexture, key: FusionKey, side: ComparisonSide?, at stage: Stage, geometry: CleanGeometry? = nil) {
        guard side == .a, self.stage == stage, let match = reuseKey(key),
              let snapshot = copyFusionTexture(texture) else { return }
        entry = (match, Snapshot(texture: snapshot, padding: geometry?.padding, fields: geometry?.fields ?? [:]))
    }

    private func reuseKey(_ fusion: FusionKey) -> FusionKey? {
        guard stage == .beforeMotion else { return fusion }
        guard fusion.method == .frequency, [.off, .motion].contains(fusion.recovery) else { return nil }
        var key = fusion
        key.recovery = .off
        return key
    }
}

private func copyFusionTexture(_ source: MTLTexture) -> MTLTexture? {
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: source.pixelFormat, width: source.width,
                                                               height: source.height, mipmapped: false)
    descriptor.usage = source.usage
    descriptor.storageMode = source.storageMode
    guard let texture = device.makeTexture(descriptor: descriptor),
          let command = command_queue.makeCommandBuffer(), let copy = command.makeBlitCommandEncoder() else { return nil }
    texture.label = source.label
    copy.copy(from: source, to: texture)
    copy.endEncoding()
    command.commit()
    return texture
}

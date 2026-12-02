// Included in a disposable copy of frequency.swift by instrument.py.
// Record the exact fields passed to the Bayer warp, or replay a known field.
private func studyFields(_ coarse: [Int: TileAlignment], _ guided: [Int: TileAlignment],
                         reference: Int, pass: Int, padX: Int, padY: Int) throws -> [Int: TileAlignment] {
    let environment = ProcessInfo.processInfo.environment
    guard environment["GUIDE_FIELDS"] != nil || environment["GUIDE_REPLAY"] != nil else { return guided }
    var result = guided
    for (frame, refined) in guided {
        guard let original = coarse[frame] else { throw ImageIOError.metal_error }
        let w = refined.vectors.width, h = refined.vectors.height
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rg16Sint, width: w, height: h, mipmapped: false)
        descriptor.storageMode = .shared
        descriptor.usage = [.shaderRead, .shaderWrite]
        let name = "p\(pass)-f\(frame)"
        if let directory = environment["GUIDE_FIELDS"] {
            var header = [Int32(w), Int32(h), Int32(padX), Int32(padY), Int32(original.layout.tile_size / 2), Int32(reference)]
            var data = header.withUnsafeMutableBytes { Data($0) }
            for texture in [original.vectors, refined.vectors] {
                guard let copy = device.makeTexture(descriptor: descriptor),
                      let command = command_queue.makeCommandBuffer(),
                      let blit = command.makeBlitCommandEncoder() else { throw ImageIOError.metal_error }
                let origin = MTLOriginMake(0, 0, 0)
                blit.copy(from: texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: origin, sourceSize: MTLSizeMake(w, h, 1),
                          to: copy, destinationSlice: 0, destinationLevel: 0, destinationOrigin: origin)
                blit.endEncoding()
                command.commit()
                command.waitUntilCompleted()
                if let error = command.error { throw error }
                var plane = [Int16](repeating: 0, count: w * h * 2)
                plane.withUnsafeMutableBytes {
                    copy.getBytes($0.baseAddress!, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
                    data.append(contentsOf: $0)
                }
            }
            try data.write(to: URL(fileURLWithPath: directory).appendingPathComponent(name + ".bin"))
        }
        if let directory = environment["GUIDE_REPLAY"] {
            let data = try Data(contentsOf: URL(fileURLWithPath: directory).appendingPathComponent(name + ".i16"))
            guard data.count == w * h * 4, let field = device.makeTexture(descriptor: descriptor) else { throw ImageIOError.metal_error }
            data.withUnsafeBytes {
                field.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: w * 4)
            }
            result[frame] = TileAlignment(vectors: field, layout: original.layout)
        }
    }
    return result
}

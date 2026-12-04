import CoreImage
import Combine
import Darwin
import Foundation

struct PreviewArea: Hashable {
    let width: Int
    let height: Int
    var zoom: CGFloat?
    var centerX: CGFloat = 0.5
    var centerY: CGFloat = 0.5

    // Zoom measures display pixels per source pixel, including on Retina.
    func scale(for source: CGSize) -> CGFloat {
        zoom ?? min(1, CGFloat(width) / source.width, CGFloat(height) / source.height)
    }

    func visiblePixels(in source: CGSize, pixelAligned: Bool = true) -> CGRect {
        let scale = scale(for: source)
        let w = min(source.width, CGFloat(width) / scale)
        let h = min(source.height, CGFloat(height) / scale)
        let x = min(source.width - w, max(0, centerX * source.width - w / 2))
        let y = min(source.height - h, max(0, centerY * source.height - h / 2))
        let snap = pixelAligned && scale == 1
        return CGRect(x: snap ? x.rounded() : x, y: snap ? y.rounded() : y, width: w, height: h)
    }
}

struct RenderedPreview<Image> {
    let fileURL: URL
    let image: Image
    let sourceSize: CGSize
    // Integral source pixels, measured from the top-left.
    let pixels: CGRect
    let sampleScale: CGFloat

    func covers(_ area: PreviewArea) -> Bool {
        sampleScale >= min(1, area.scale(for: sourceSize)) &&
            pixels.contains(area.visiblePixels(in: sourceSize))
    }
}

typealias PreviewFrame = RenderedPreview<CGImage>

enum PreviewError: LocalizedError {
    case cannotDecode(String)
    case changedDuringOpen(String)
    case sizeMismatch

    var errorDescription: String? {
        switch self {
        case .cannotDecode(let file): return "The full-resolution RAW preview could not be decoded for \(file)."
        case .changedDuringOpen(let file): return "\(file) changed while it was being opened. Reopen it after the write finishes."
        case .sizeMismatch: return "These DNGs have different pixel dimensions. View A or B alone, or choose a matching pair."
        }
    }
}

// Owned by one comparison window. Disk access happens on its serial render queue.
final class PreviewDocuments {
    private let candidates: BurstFiles?
    private let access: FileAccess
    private var copies: BurstFiles?
    private var snapshots = [URL: URL]()

    init(urls: [URL], candidates: BurstFiles?) {
        self.candidates = candidates
        access = FileAccess(candidates == nil ? urls : [])
    }

    func snapshot(_ original: URL) throws -> URL {
        if candidates != nil { return original }
        if let saved = snapshots[original] { return saved }
        defer { withExtendedLifetime(access) {} }
        let storage: BurstFiles
        if let existing = copies {
            storage = existing
        } else {
            storage = try BurstFiles()
            copies = storage
        }
        let fm = FileManager.default
        for _ in 0..<2 {
            let input = try FileHandle(forReadingFrom: original)
            defer { try? input.close() }
            let fd = input.fileDescriptor
            let before = try FileRevision(descriptor: fd)
            guard before.isRegular, before.size > 0 else { throw PreviewError.cannotDecode(original.lastPathComponent) }
            let snapshot = storage.root.appendingPathComponent(UUID().uuidString + ".dng")
            do {
                // Bind to the actual open file across a rename. An APFS clone
                // has independent bytes as soon as the clone operation returns.
                if fclonefileat(fd, AT_FDCWD, snapshot.path, UInt32(CLONE_NOOWNERCOPY)) != 0 {
                    let error = errno
                    guard [EXDEV, ENOTSUP, ENOSYS, ENOTTY, EINVAL, EPERM, EACCES].contains(error) else {
                        throw POSIXError(POSIXErrorCode(rawValue: error) ?? .EIO)
                    }
                    let outputFD = Darwin.open(snapshot.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
                    guard outputFD >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                    let output = FileHandle(fileDescriptor: outputFD, closeOnDealloc: true)
                    guard fcopyfile(fd, output.fileDescriptor, nil, copyfile_flags_t(COPYFILE_DATA)) == 0 else {
                        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    }
                    try output.close()
                    guard try FileRevision(descriptor: fd) == before else {
                        try fm.removeItem(at: snapshot)
                        continue
                    }
                }
                snapshots[original] = snapshot
                return snapshot
            } catch {
                try? fm.removeItem(at: snapshot)
                throw error
            }
        }
        throw PreviewError.changedDuringOpen(original.lastPathComponent)
    }
}

final class DNGRenderer {
    final class Resources {
        fileprivate let context = CIContext(options: [.cacheIntermediates: false])
        fileprivate var recent = [(key: DecoderKey, decoder: Decoder)]()
        fileprivate var lastAccess: DecoderKey?
        private let normalPixelBudget = min(128_000_000, Double(ProcessInfo.processInfo.physicalMemory) / 128)
        private var budgetScale = 1.0

        fileprivate func remember(_ decoder: Decoder, for key: DecoderKey, after previous: DecoderKey?, reference: URL) {
            let pixelBudget = normalPixelBudget * budgetScale
            guard decoder.pixels <= pixelBudget else { return }
            // If both RAW decoders exceed the budget, keep a recently used A
            // for the next split-view crop. Repeated B-only crops can cache B.
            if key.source != reference, let previous, previous.owner == key.owner, previous.source == reference,
               let anchor = recent.first(where: { $0.key == previous }),
               anchor.decoder.pixels + decoder.pixels > pixelBudget { return }
            while recent.count >= 2 || recent.reduce(decoder.pixels, { $0 + $1.decoder.pixels }) > pixelBudget {
                recent.removeFirst()
            }
            recent.append((key, decoder))
        }

        func memoryPressure(_ event: DispatchSource.MemoryPressureEvent) {
            budgetScale = event.contains(.critical) ? 0 : event.contains(.warning) ? 0.5 : 1
            if budgetScale < 1 { reclaim() }
        }

        func reclaim() {
            recent.removeAll()
            lastAccess = nil
            context.clearCaches()
        }
    }

    fileprivate struct DecoderKey: Equatable {
        let owner: UUID
        let file: URL
        let source: URL
        let guide: URL?
    }

    fileprivate struct Decoder {
        let image: CIImage
        let bounds: CGRect
        let defaults: [String: Any]
        let scale: CGFloat
        var pixels: Double { Double(bounds.width * bounds.height) }
    }

    #if ELECTRON_WORKER
    struct Raster {
        let width: Int
        let height: Int
        let bytes: Data
    }
    #endif

    private let documents: PreviewDocuments
    private let resources: Resources
    private let keepsDecoders: Bool
    private let matchReferenceAppearance: Bool
    private let owner = UUID()
    private struct Settings {
        let size: CGSize
        let values: [String: Any]
    }
    private var settings = [URL: Settings]()
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

    init(documents: PreviewDocuments, resources: Resources? = nil, matchReferenceAppearance: Bool = true) {
        self.documents = documents
        self.resources = resources ?? Resources()
        keepsDecoders = resources != nil
        self.matchReferenceAppearance = matchReferenceAppearance
    }

    deinit {
        let count = resources.recent.count
        resources.recent.removeAll { $0.key.owner == owner }
        if count > 0 && resources.recent.isEmpty { resources.reclaim() }
    }

    private func neutralize(_ filter: CIFilter, with values: [String: Any]) {
        // RAW decoders expose different subsets of these controls.
        let active = (filter.value(forKey: "activeKeys") as? Set<String>) ?? Set(filter.inputKeys)
        let disabled = ["inputLuminanceNoiseReductionAmount", "inputColorNoiseReductionAmount",
                        "inputNoiseReductionAmount", "inputNoiseReductionSharpnessAmount",
                        "inputNoiseReductionDetailAmount", "inputMoireAmount", "inputLocalToneMapAmount",
                        "inputEnableSharpening", "inputEnableChromaticNoiseTracking", "inputAllowDraftMode"]
        for key in disabled where active.contains(key) && filter.inputKeys.contains(key) {
            filter.setValue(0, forKey: key)
        }
        for (key, value) in values where active.contains(key) && filter.inputKeys.contains(key) {
            filter.setValue(value, forKey: key)
        }
    }

    private func decoder(for url: URL, snapshot: URL, reference: URL, area: PreviewArea) throws -> Decoder {
        // Shared only by the worker's serial preview queue. Keep the active
        // pair's RAW recipes across crops, without retaining decoded RGB images.
        let guide = matchReferenceAppearance && url != reference ? settings[reference] : nil
        let key = DecoderKey(owner: owner, file: snapshot, source: url, guide: guide == nil ? nil : reference)
        let previous = resources.lastAccess
        resources.lastAccess = key
        if let index = resources.recent.firstIndex(where: { $0.key == key }) {
            let hit = resources.recent.remove(at: index)
            if hit.decoder.scale == min(1, area.scale(for: hit.decoder.bounds.size)) {
                resources.recent.append(hit)
                return hit.decoder
            }
        }
        guard let filter = CIFilter(imageURL: snapshot, options: nil) else {
            throw PreviewError.cannotDecode(url.lastPathComponent)
        }
        let knownSize = settings[url]?.size
        var defaults = [String: Any]()
        if knownSize == nil {
            for key in ["inputNeutralTemperature", "inputNeutralTint", "inputBaselineExposure", "inputEV",
                        "inputBoost", "inputBoostShadowAmount"] where filter.inputKeys.contains(key) {
                defaults[key] = filter.value(forKey: key)
            }
        }
        // The scheduler renders A first. Only a successfully rendered, matching
        // reference supplies its exposure and white balance to B.
        if let guide = guide,
           (knownSize ?? filter.outputImage?.extent.integral.size) == guide.size {
            neutralize(filter, with: guide.values)
        } else {
            neutralize(filter, with: [:])
        }
        guard let raw = filter.outputImage else { throw PreviewError.cannotDecode(url.lastPathComponent) }
        let bounds = raw.extent.integral
        guard !bounds.isInfinite, !bounds.isNull, bounds.width.isFinite, bounds.height.isFinite,
              bounds.width > 0, bounds.height > 0 else { throw PreviewError.cannotDecode(url.lastPathComponent) }
        let scale = min(1, area.scale(for: bounds.size))
        var decoded = raw
        if scale < 1, filter.inputKeys.contains("inputScaleFactor") {
            filter.setValue(scale, forKey: "inputScaleFactor")
            guard let reduced = filter.outputImage else { throw PreviewError.cannotDecode(url.lastPathComponent) }
            decoded = reduced
        }
        let decoder = Decoder(image: decoded, bounds: bounds, defaults: defaults, scale: scale)
        // The first render of guided B probes its dimensions before setting
        // the guide. Later renders can configure the filter before its first output.
        if keepsDecoders && (guide == nil || knownSize != nil) {
            resources.remember(decoder, for: key, after: previous, reference: reference)
        }
        return decoder
    }

    private func render<Image>(_ url: URL, reference: URL, in area: PreviewArea,
                               bitmap: (CIImage, CGRect) throws -> Image) throws -> RenderedPreview<Image> {
        let snapshot = try documents.snapshot(url)
        let decoder = try decoder(for: url, snapshot: snapshot, reference: reference, area: area)
        let bounds = decoder.bounds
        let width = bounds.width, height = bounds.height
        let displayScale = area.scale(for: bounds.size)
        var visible = area.visiblePixels(in: bounds.size)
        if area.zoom != nil {
            // Keep a small margin for nearby pans. Size the margin in display
            // pixels so high zoom never grows the decoded bitmap.
            visible = visible.insetBy(dx: -min(CGFloat(area.width) / 6, 192) / displayScale,
                                      dy: -min(CGFloat(area.height) / 6, 192) / displayScale)
        }
        let pixels = visible.integral
            .intersection(CGRect(origin: .zero, size: bounds.size))
        let region = CGRect(x: pixels.minX / width, y: pixels.minY / height,
                            width: pixels.width / width, height: pixels.height / height)
        let scale = decoder.scale
        let decoded = decoder.image
        let extent = decoded.extent
        let crop: CGRect
        if scale == 1 {
            crop = CGRect(x: bounds.minX + pixels.minX, y: bounds.maxY - pixels.maxY,
                          width: pixels.width, height: pixels.height)
        } else {
            crop = CGRect(x: extent.minX + region.minX * extent.width,
                          y: extent.minY + (1 - region.maxY) * extent.height,
                          width: region.width * extent.width, height: region.height * extent.height)
        }
        // Render only visible source pixels. AppKit can enlarge these without
        // allocating a bigger RAW image at 200%, 400%, etc.
        let transform = CGAffineTransform(scaleX: scale * width / extent.width, y: scale * height / extent.height)
        let display = decoded.cropped(to: crop)
            .transformed(by: CGAffineTransform(translationX: -crop.minX, y: -crop.minY))
            .transformed(by: transform)
        let image = try bitmap(display, display.extent.integral)
        if settings[url] == nil { settings[url] = Settings(size: bounds.size, values: decoder.defaults) }
        return RenderedPreview(fileURL: snapshot, image: image, sourceSize: bounds.size, pixels: pixels, sampleScale: scale)
    }

    func render(_ url: URL, reference: URL, in area: PreviewArea) throws -> PreviewFrame {
        try render(url, reference: reference, in: area) { image, extent in
            guard let bitmap = resources.context.createCGImage(image, from: extent, format: .RGBA8,
                                                               colorSpace: colorSpace, deferred: false) else {
                throw PreviewError.cannotDecode(url.lastPathComponent)
            }
            return bitmap
        }
    }

    #if ELECTRON_WORKER
    func renderRaster(_ url: URL, reference: URL, in area: PreviewArea) throws -> RenderedPreview<Raster> {
        try render(url, reference: reference, in: area) { image, extent in
            guard extent.width > 0, extent.height > 0, extent.width * extent.height <= 20_971_520 else {
                throw PreviewError.cannotDecode(url.lastPathComponent)
            }
            let width = Int(extent.width), height = Int(extent.height)
            let stride = width * 4
            var bytes = Data(count: stride * height)
            try bytes.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
                let destination = CIRenderDestination(bitmapData: buffer.baseAddress!, width: width,
                                                       height: height, bytesPerRow: stride, format: .RGBA8)
                destination.colorSpace = colorSpace
                destination.alphaMode = .premultiplied
                destination.isFlipped = true
                let task = try resources.context.startTask(toRender: image, from: extent, to: destination, at: .zero)
                _ = try task.waitUntilCompleted()
            }
            return Raster(width: width, height: height, bytes: bytes)
        }
    }
    #endif
}

#if !ELECTRON_WORKER
struct PreviewRequest: Equatable {
    let active: URL
    let other: URL
    let reference: URL
    let area: PreviewArea
    let sideBySide: Bool
}

final class PreviewPair: ObservableObject {
    private struct Failure {
        let message: String
        let area: PreviewArea?
    }
    @Published private(set) var overviews = [URL: PreviewFrame]()
    @Published private var crops = [URL: PreviewFrame]()
    @Published private var failures = [URL: Failure]()
    private let worker = DispatchQueue(label: "photo.burst.dng-preview", qos: .userInitiated)
    private let renderer: DNGRenderer
    private var requested: PreviewRequest?
    private var rendering = false
    private var wakeup: DispatchWorkItem?
    private var detailAfter = DispatchTime.now()

    init(documents: PreviewDocuments) {
        renderer = DNGRenderer(documents: documents)
    }

    func uses(reference: URL) -> Bool { requested?.reference == reference }

    func crop(for file: URL) -> PreviewFrame? { crops[file] }

    func sizeMismatch(_ file: URL, reference: URL, sideBySide: Bool) -> Bool {
        guard sideBySide, reference != file, let a = overviews[reference], let b = overviews[file] else { return false }
        return a.sourceSize != b.sourceSize
    }

    func error(for file: URL, in area: PreviewArea) -> String? {
        guard let failure = failures[file], failure.area == nil || failure.area == area else { return nil }
        return failure.message
    }

    func isReady(_ file: URL, in area: PreviewArea) -> Bool {
        crops[file]?.covers(area) == true || overviews[file]?.covers(area) == true
    }

    func show(_ request: PreviewRequest) {
        guard requested != request else { return }
        let previous = requested
        requested = request
        let files = Set([request.active, request.other])
        if previous?.reference != request.reference {
            crops.removeAll()
            overviews.removeAll()
            failures.removeAll()
            detailAfter = .now()
        } else if previous.map({ Set([$0.active, $0.other]) }) != files {
            crops = crops.filter { files.contains($0.key) }
            overviews = overviews.filter { files.contains($0.key) }
            failures = failures.filter { files.contains($0.key) }
            detailAfter = .now()
        } else if request.area != previous?.area {
            detailAfter = .now() + .milliseconds(100)
        }
        schedule()
    }

    // At most one decode batch and one wakeup. Mouse events only update the
    // desired viewport while the worker is busy. Finished pixels can serve
    // any later viewport they cover, even if the zoom percentage changed.
    private func schedule() {
        guard !rendering, let request = requested else { return }
        let second = request.active == request.reference ? request.other : request.active
        let files = request.sideBySide && second != request.reference ? [request.reference, second] : [request.active]
        let available = files.filter { error(for: $0, in: request.area) == nil }
        let needOverview = available.filter { overviews[$0] == nil }
        if !needOverview.isEmpty {
            let fit = request.area.zoom == nil ? request.area :
                PreviewArea(width: min(1280, request.area.width), height: min(1280, request.area.height))
            render(needOverview, reference: request.reference, area: fit, overview: true)
            return
        }
        let needed = available.filter {
            !sizeMismatch($0, reference: request.reference, sideBySide: request.sideBySide) && !isReady($0, in: request.area)
        }
        guard !needed.isEmpty else { return }
        if DispatchTime.now() < detailAfter {
            if wakeup == nil {
                let item = DispatchWorkItem { [weak self] in
                    self?.wakeup = nil
                    self?.schedule()
                }
                wakeup = item
                DispatchQueue.main.asyncAfter(deadline: detailAfter, execute: item)
            }
            return
        }
        render(needed, reference: request.reference, area: request.area, overview: false)
    }

    private func render(_ files: [URL], reference: URL, area: PreviewArea, overview: Bool) {
        rendering = true
        let renderer = self.renderer
        worker.async { [weak self] in
            let results = files.map { file in
                (file, Result { try autoreleasepool { try renderer.render(file, reference: reference, in: area) } })
            }
            DispatchQueue.main.async { [weak self] in
                guard let self = self, let latest = self.requested else { return }
                self.rendering = false
                guard latest.reference == reference else { self.schedule(); return }
                // Publish A/B detail together and discard files already left
                // behind. A slow render never queues another stale gesture.
                for (file, result) in results where file == latest.active || file == latest.other {
                    switch result {
                    case .success(let frame):
                        if self.failures[file] != nil { self.failures.removeValue(forKey: file) }
                        if overview || area.zoom == nil { self.overviews[file] = frame }
                        else { self.crops[file] = frame }
                    case .failure(let error):
                        self.failures[file] = Failure(message: error.localizedDescription, area: overview ? nil : area)
                    }
                }
                self.schedule()
            }
        }
    }

    deinit { wakeup?.cancel() }
}
#endif

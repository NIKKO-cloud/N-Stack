import SwiftUI
import UniformTypeIdentifiers
import Combine

private final class ComparisonSelection: ObservableObject {
    let count: Int
    let exportRequested = PassthroughSubject<Void, Never>()
    @Published var first = 0
    @Published var second: Int
    @Published var showingB: Bool
    @Published var sideBySide: Bool

    init(count: Int) {
        self.count = count
        second = min(1, count - 1)
        sideBySide = count > 1
        showingB = count > 1
    }

    var active: Int { showingB ? second : first }
    var other: Int { showingB ? first : second }

    func select(_ isB: Bool) {
        if showingB != isB { showingB = isB }
    }

    func step(_ direction: Int) {
        let next = active + direction
        guard (0..<count).contains(next) else { return }
        if !sideBySide && next == other { showingB.toggle() }
        else if showingB { second = next }
        else { first = next }
    }
}

private final class ComparisonKeyWindow: NSWindow {
    var navigate: ((Int) -> Void)?
    var switchPair: (() -> Void)?
    var exportDNG: (() -> Void)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        if event.type == .keyDown, isKeyWindow, attachedSheet == nil, NSApp.modalWindow == nil, modifiers == .command,
           event.charactersIgnoringModifiers?.lowercased() == "s", let exportDNG = exportDNG {
            if !event.isARepeat { exportDNG() }
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, attachedSheet == nil, !(firstResponder is NSTextView),
           event.modifierFlags.intersection([.command, .shift, .option, .control]).isEmpty {
            switch event.keyCode {
            case 123: navigate?(-1); return
            case 124: navigate?(1); return
            case 49 where switchPair != nil: switchPair?(); return
            default: break
            }
        }
        super.sendEvent(event)
    }
}

final class ComparisonWindow: NSWindowController, NSWindowDelegate {
    static let identifier = NSUserInterfaceItemIdentifier("BurstPhotoComparison")
    private static var windows = [ComparisonWindow]()

    static func present(_ files: [ComparisonFile], temporary: BurstFiles? = nil, issue: String? = nil) {
        guard !files.isEmpty else { return }
        let selection = ComparisonSelection(count: files.count)
        let window = ComparisonKeyWindow(contentRect: NSRect(x: 0, y: 0, width: 860, height: 580),
                                         styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.navigate = selection.step
        window.exportDNG = { selection.exportRequested.send() }
        if files.count > 1 { window.switchPair = { selection.showingB.toggle() } }
        let owner = ComparisonWindow(window: window)
        window.identifier = identifier
        window.title = "Compare DNGs"
        window.isReleasedWhenClosed = false
        window.delegate = owner
        window.contentMinSize = NSSize(width: 550, height: 350)
        window.contentView = NSHostingView(rootView: ComparisonView(files: files, temporary: temporary, issue: issue, selection: selection))
        window.center()
        windows.append(owner)
        owner.showWindow(nil)
        window.makeKeyAndOrderFront(nil)
    }

    static func openFiles() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "dng") ?? .rawImage]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.prompt = "Compare"
        guard panel.runModal() == .OK else { return }
        open(panel.urls)
    }

    static func open(_ urls: [URL]) {
        let files = urls.filter { $0.isFileURL && $0.pathExtension.lowercased() == "dng" }.sorted {
            $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
        }
        present(files.map { ComparisonFile(url: $0, level: nil) })
    }

    func windowWillClose(_ notification: Notification) {
        Self.windows.removeAll { $0 === self }
    }

    static func closeAll() {
        for controller in windows { controller.close() }
    }
}

enum DNGExport {
    static let pending = DispatchGroup()

    static func copy(_ source: URL, to destination: URL) throws {
        if source.standardizedFileURL == destination.standardizedFileURL { return }
        // Atomic replacement keeps an existing selected file intact on a failed save.
        try Data(contentsOf: source, options: .alwaysMapped).write(to: destination, options: .atomic)
    }
}

private struct ComparisonView: View {
    private enum Layout { case a, both, b }
    private static let chinese = Locale.preferredLanguages.first?.hasPrefix("zh") == true
    let files: [ComparisonFile]
    let issue: String?
    private let hasFinishedCandidates: Bool
    @StateObject private var previews: PreviewPair
    @ObservedObject private var selection: ComparisonSelection
    @State private var zoom: CGFloat?
    @State private var focus = CGPoint(x: 0.5, y: 0.5)
    @State private var hoveredSide: Bool?
    @State private var saving = false
    @State private var saved: URL?
    @State private var saveError: String?
    @Environment(\.displayScale) private var displayScale

    init(files: [ComparisonFile], temporary: BurstFiles?, issue: String?, selection: ComparisonSelection) {
        self.files = files
        self.issue = issue
        hasFinishedCandidates = temporary != nil
        self.selection = selection
        _previews = StateObject(wrappedValue: PreviewPair(documents: PreviewDocuments(urls: files.map(\.url), candidates: temporary)))
    }

    private var selected: ComparisonFile { files[selection.active] }

    private var reference: URL {
        let a = files[selection.first].url
        return selection.sideBySide || previews.overviews[a] != nil ? a : selected.url
    }

    private var exportSource: URL? {
        // Completed candidates are already immutable. They can be exported
        // even while the preview loads or if Core Image cannot decode them.
        if hasFinishedCandidates { return selected.url }
        guard previews.uses(reference: reference),
              !previews.sizeMismatch(selected.url, reference: reference, sideBySide: selection.sideBySide)
        else { return nil }
        return previews.overviews[selected.url]?.fileURL
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                if files.count > 1 {
                    choice("A", index: $selection.first, isB: false)
                    Divider().frame(height: 20)
                    choice("B", index: $selection.second, isB: true)
                } else {
                    Text(selected.url.lastPathComponent).lineLimit(1).truncationMode(.middle)
                        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading).padding(12)
                }
                exportButton.padding(.trailing, 12)
            }
            Divider()
            GeometryReader { geometry in canvas(geometry.size) }
            Divider()
            HStack(spacing: 8) {
                if files.count > 1 { layoutPicker }
                zoomMenu
                Spacer()
                if let url = saved {
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                }
            }.padding(12)
            if let issue = issue {
                Text(issue).font(.caption).foregroundColor(.secondary).padding(.bottom, 8)
            }
        }
        .onReceive(selection.exportRequested) { _ in exportDNG() }
        .alert(isPresented: Binding(get: { saveError != nil }, set: { if !$0 { saveError = nil } })) {
            Alert(title: Text(Self.chinese ? "无法导出 DNG" : "Could not export DNG"), message: Text(saveError ?? ""), dismissButton: .default(Text("OK")))
        }
    }

    private var exportButton: some View {
        let side = files.count > 1 ? (selection.showingB ? "B " : "A ") : ""
        let title = (Self.chinese ? "导出 " : "Export ") + side + "DNG…"
        return Button(action: exportDNG) {
            HStack(spacing: 5) {
                Image(systemName: "square.and.arrow.up").accessibilityHidden(true)
                Text(saving ? (Self.chinese ? "正在导出…" : "Exporting…") : title).lineLimit(1)
            }
        }
        .fixedSize().layoutPriority(1)
        .disabled(saving || exportSource == nil)
        .help(title + " (⌘S) · " + selected.url.lastPathComponent)
    }

    private var layoutPicker: some View {
        Picker("View", selection: Binding<Layout>(
            get: { selection.sideBySide ? .both : (selection.showingB ? .b : .a) },
            set: { layout in
                selection.sideBySide = layout == .both
                if layout != .both { selection.select(layout == .b) }
            }
        )) {
            Text("A").tag(Layout.a)
            Text("Side by side").tag(Layout.both)
            Text("B").tag(Layout.b)
        }
        .labelsHidden().pickerStyle(SegmentedPickerStyle()).frame(width: 172)
        .help("View A, both images side by side, or B. Space switches the active image.")
    }

    private var zoomMenu: some View {
        Menu {
            Button("Fit") {
                zoom = nil
                focus = CGPoint(x: 0.5, y: 0.5)
            }
            ForEach([50, 100, 200, 400], id: \.self) { percent in
                Button("\(percent)%") { zoom = CGFloat(percent) / 100 }
            }
        } label: {
            Text(zoom.map { "\(Int(($0 * 100).rounded()))%" } ?? "Fit")
                .font(.body.monospacedDigit())
        }
        .frame(width: 78)
        .accessibilityLabel("Zoom")
        .help("Pinch or use the mouse wheel to zoom. Drag the image to pan. At 100%, each image pixel fills one display pixel.")
    }

    private func area(for size: CGSize) -> PreviewArea {
        PreviewArea(width: max(1, Int((size.width * displayScale).rounded())),
                    height: max(1, Int((size.height * displayScale).rounded())),
                    zoom: zoom, centerX: focus.x, centerY: focus.y)
    }

    private func canvas(_ size: CGSize) -> some View {
        // Both panes begin on physical pixel boundaries and get exactly the
        // same pixel dimensions, including when the window has an odd width.
        let widthPixels = Int((size.width * displayScale).rounded())
        let halfWidth = CGFloat(max(0, (widthPixels - 1) / 2)) / displayScale
        let pane = CGSize(width: selection.sideBySide ? halfWidth : size.width, height: size.height)
        let view = area(for: pane)
        let request = PreviewRequest(active: selected.url, other: files[selection.other].url, reference: reference,
                                     area: view, sideBySide: selection.sideBySide)
        return HStack(spacing: 0) {
            if selection.sideBySide {
                panel(isB: false, size: pane, view: view)
                Color(NSColor.separatorColor).frame(width: max(0, size.width - 2 * halfWidth))
                panel(isB: true, size: pane, view: view)
            } else {
                panel(isB: selection.showingB, size: pane, view: view)
            }
        }
        .frame(width: size.width, height: size.height)
        .onAppear { previews.show(request) }
        .onChange(of: request) { previews.show($0) }
    }

    private func panel(isB: Bool, size: CGSize, view: PreviewArea) -> some View {
        let index = isB ? selection.second : selection.first
        let file = files[index].url
        let current = previews.uses(reference: reference)
        let mismatch = current && previews.sizeMismatch(file, reference: reference, sideBySide: selection.sideBySide)
        let overview = current && !mismatch ? previews.overviews[file] : nil
        let crop = current && !mismatch ? previews.crop(for: file) : nil
        let error = mismatch ? PreviewError.sizeMismatch.localizedDescription : (current ? previews.error(for: file, in: view) : nil)
        return ZStack {
            PreviewSurface(area: view, displayScale: displayScale, overview: overview, detail: crop,
                           hasNeighbors: files.count > 1, activate: { selection.select(isB) },
                           navigate: { selection.select(isB); selection.step($0) },
                           pan: { if let source = overview?.sourceSize { pan($0, in: size, source: source) } },
                           magnify: { if let source = overview?.sourceSize { zoomBy($0, at: $1, in: size, source: source) } },
                           click: { if let source = overview?.sourceSize { inspect($0, in: size, source: source) } })
                .frame(width: size.width, height: size.height)
            if let error = error {
                Text(error).multilineTextAlignment(.center).padding().allowsHitTesting(false)
            } else if crop == nil && overview == nil {
                ProgressView().controlSize(.small).allowsHitTesting(false)
            } else if !previews.isReady(file, in: view) {
                ProgressView().controlSize(.small).padding(10)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                    .accessibilityLabel("Loading image detail").allowsHitTesting(false)
            }
            if hoveredSide == isB && files.count > 1 {
                HStack {
                    if index > 0 { edgeHint("chevron.left") }
                    Spacer()
                    if index + 1 < files.count { edgeHint("chevron.right") }
                }.padding(.horizontal, 8).allowsHitTesting(false)
            }
        }
        .frame(width: size.width, height: size.height)
        .clipped().contentShape(Rectangle()).onHover { inside in
            if inside { hoveredSide = isB }
            else if hoveredSide == isB { hoveredSide = nil }
        }
    }

    private func edgeHint(_ symbol: String) -> some View {
        Image(systemName: symbol).font(.body.weight(.semibold)).foregroundColor(.white)
            .frame(width: 28, height: 28).background(Circle().fill(Color.black.opacity(0.5)))
            .accessibilityHidden(true)
    }

    private func setFocus(_ pixel: CGPoint, in view: PreviewArea, source: CGSize) {
        var target = view
        target.centerX = pixel.x / source.width
        target.centerY = pixel.y / source.height
        let visible = target.visiblePixels(in: source, pixelAligned: false)
        focus = CGPoint(x: visible.midX / source.width, y: visible.midY / source.height)
    }

    private func pan(_ delta: CGSize, in size: CGSize, source: CGSize) {
        let view = area(for: size)
        let visible = view.visiblePixels(in: source, pixelAligned: false)
        let ratio = displayScale / view.scale(for: source)
        setFocus(CGPoint(x: visible.midX - delta.width * ratio, y: visible.midY - delta.height * ratio),
                 in: view, source: source)
    }

    private func zoomBy(_ factor: CGFloat, at cursor: CGPoint, in size: CGSize, source: CGSize) {
        var view = area(for: size)
        let old = view.scale(for: source)
        let visible = view.visiblePixels(in: source)
        let fitScale = min(CGFloat(view.width) / source.width, CGFloat(view.height) / source.height)
        let new = max(min(0.05, fitScale), min(16, old * factor))
        guard new != old else { return }
        let adjustment = displayScale * (1 / old - 1 / new)
        let center = CGPoint(x: visible.midX + (cursor.x - size.width / 2) * adjustment,
                             y: visible.midY + (cursor.y - size.height / 2) * adjustment)
        view.zoom = new
        zoom = new
        setFocus(center, in: view, source: source)
    }

    private func inspect(_ cursor: CGPoint, in size: CGSize, source: CGSize) {
        guard zoom == nil else { return }
        var view = area(for: size)
        let ratio = displayScale / view.scale(for: source)
        let pixel = CGPoint(x: source.width / 2 + (cursor.x - size.width / 2) * ratio,
                            y: source.height / 2 + (cursor.y - size.height / 2) * ratio)
        guard CGRect(origin: .zero, size: source).contains(pixel) else { return }
        view.zoom = 1
        zoom = 1
        setFocus(pixel, in: view, source: source)
    }

    private func choice(_ title: String, index: Binding<Int>, isB: Bool) -> some View {
        let active = selection.showingB == isB
        return HStack(spacing: 8) {
            Button(action: { selection.select(isB) }) {
                Text(title).font(.headline).foregroundColor(active ? .white : .primary)
                    .frame(width: 25, height: 22)
                    .background(RoundedRectangle(cornerRadius: 4)
                        .fill(active ? Color.accentColor : Color.secondary.opacity(0.15)))
            }
            .buttonStyle(PlainButtonStyle()).accessibilityLabel("Select image " + title)
            .help("Select \(title) for browsing and saving")
            Picker(title, selection: Binding(get: { index.wrappedValue }, set: { value in
                index.wrappedValue = value
                selection.select(isB)
            })) {
                ForEach(files.indices, id: \.self) { i in Text(files[i].label).lineLimit(1).tag(i) }
            }
            .labelsHidden().frame(minWidth: 0, maxWidth: .infinity)
            .accessibilityLabel(Text("Image \(title)")).help(files[index.wrappedValue].url.lastPathComponent)
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
        .frame(minWidth: 0, maxWidth: .infinity)
    }

    private func exportDNG() {
        guard !saving, NSApp.modalWindow == nil, let source = exportSource else { return }
        let session = previews
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "dng") ?? .rawImage]
        panel.nameFieldStringValue = selected.url.lastPathComponent
        panel.prompt = Self.chinese ? "导出" : "Export"
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        saving = true
        let destinationAccess = FileAccess([destination])
        DispatchQueue.global(qos: .userInitiated).async(group: DNGExport.pending) {
            let result = Result { try withExtendedLifetime((session, destinationAccess)) {
                try DNGExport.copy(source, to: destination)
            } }
            DispatchQueue.main.async {
                saving = false
                switch result {
                case .success: saved = destination
                case .failure(let failure): saveError = failure.localizedDescription
                }
            }
        }
    }
}

// Drawing and hit testing use one fixed-size native view per pane.
private struct PreviewSurface: NSViewRepresentable {
    let area: PreviewArea
    let displayScale: CGFloat
    let overview: PreviewFrame?
    let detail: PreviewFrame?
    let hasNeighbors: Bool
    let activate: () -> Void
    let navigate: (Int) -> Void
    let pan: (CGSize) -> Void
    let magnify: (CGFloat, CGPoint) -> Void
    let click: (CGPoint) -> Void

    func makeNSView(context: Context) -> Surface { Surface() }
    func updateNSView(_ view: Surface, context: Context) { view.update(self) }

    final class Surface: NSView {
        private var actions: PreviewSurface?
        private var overviewBitmap: NSBitmapImageRep?
        private var detailBitmap: NSBitmapImageRep?
        private var start: CGPoint?
        private var last = CGPoint.zero
        private var dragging = false
        override var isFlipped: Bool { true }
        override var isOpaque: Bool { true }
        override var acceptsFirstResponder: Bool { true }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        func update(_ next: PreviewSurface) {
            let newOverview = actions?.overview?.image !== next.overview?.image
            let newDetail = actions?.detail?.image !== next.detail?.image
            let moved = actions?.area != next.area || actions?.displayScale != next.displayScale
            if newOverview { overviewBitmap = next.overview.map { NSBitmapImageRep(cgImage: $0.image) } }
            if newDetail { detailBitmap = next.detail.map { NSBitmapImageRep(cgImage: $0.image) } }
            actions = next
            if newOverview || newDetail || moved { needsDisplay = true }
        }

        override func draw(_ dirtyRect: NSRect) {
            NSColor.underPageBackgroundColor.setFill()
            dirtyRect.fill()
            guard let state = actions else { return }
            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            if let detail = state.detail, detail.covers(state.area), let bitmap = detailBitmap {
                draw(detail, bitmap: bitmap, state: state)
                return
            }
            if let overview = state.overview, let bitmap = overviewBitmap {
                draw(overview, bitmap: bitmap, state: state)
                if overview.covers(state.area) { return }
            }
            if let detail = state.detail, let bitmap = detailBitmap,
               detail.sampleScale > (state.overview?.sampleScale ?? 0) {
                draw(detail, bitmap: bitmap, state: state)
            }
        }

        private func draw(_ frame: PreviewFrame, bitmap: NSBitmapImageRep, state: PreviewSurface) {
            let visible = state.area.visiblePixels(in: frame.sourceSize)
            let part = visible.intersection(frame.pixels)
            guard !part.isEmpty else { return }
            // NSImageRep uses a bottom-left source origin. The view and camera
            // coordinates are top-left. Both rectangles cover only visible pixels.
            let sx = bitmap.size.width / frame.pixels.width
            let sy = bitmap.size.height / frame.pixels.height
            let sample = CGRect(x: (part.minX - frame.pixels.minX) * sx,
                                y: (frame.pixels.maxY - part.maxY) * sy,
                                width: part.width * sx, height: part.height * sy)
            let scale = state.area.scale(for: frame.sourceSize)
            let points = scale / state.displayScale
            let target = CGRect(x: bounds.midX + (part.minX - visible.midX) * points,
                                y: bounds.midY + (part.minY - visible.midY) * points,
                                width: part.width * points, height: part.height * points)
            NSGraphicsContext.current?.imageInterpolation = frame.sampleScale == 1 && scale >= 1 ? .none : .low
            bitmap.draw(in: target, from: sample, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        }

        private func point(_ event: NSEvent) -> CGPoint { convert(event.locationInWindow, from: nil) }

        override func mouseDown(with event: NSEvent) {
            window?.makeFirstResponder(self)
            actions?.activate()
            let p = point(event)
            start = p
            last = p
            dragging = false
        }

        override func mouseDragged(with event: NSEvent) {
            guard let start = start else { return }
            let p = point(event)
            guard dragging || hypot(p.x - start.x, p.y - start.y) >= 3 else { return }
            dragging = true
            actions?.pan(CGSize(width: p.x - last.x, height: p.y - last.y))
            last = p
        }

        override func mouseUp(with event: NSEvent) {
            defer { start = nil; dragging = false }
            guard start != nil, !dragging, let actions = actions else { return }
            let p = point(event)
            guard bounds.contains(p) else { return }
            let edge = min(52, bounds.width * 0.12)
            if actions.hasNeighbors && p.x <= edge { actions.navigate(-1) }
            else if actions.hasNeighbors && p.x >= bounds.width - edge { actions.navigate(1) }
            else { actions.click(p) }
        }

        override func magnify(with event: NSEvent) {
            actions?.activate()
            actions?.magnify(max(0.1, 1 + event.magnification), point(event))
        }

        override func scrollWheel(with event: NSEvent) {
            let delta = event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 0.01 : 0.15)
            guard delta != 0, event.momentumPhase.isEmpty else { return }
            actions?.activate()
            actions?.magnify(exp(min(1, max(-1, delta))), point(event))
        }
    }
}

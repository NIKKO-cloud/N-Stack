import SwiftUI
import AppKit

class AppSettings: ObservableObject {
    @AppStorage("tile_size") var tile_size: String = "Medium" { willSet { objectWillChange.send() } }
    @AppStorage("search_distance") var search_distance: String = "Medium" { willSet { objectWillChange.send() } }
    @AppStorage("merging_algorithm") var merging_algorithm: String = "Fast" { willSet { objectWillChange.send() } }
    @AppStorage("noise_reduction") var noise_reduction: Double = 13.0 { willSet { objectWillChange.send() } }
    @AppStorage("static_detail") var staticDetail = false { willSet { objectWillChange.send() } }
    var supportsStaticDetail: Bool { ["Higher quality", "Motion-safe HQ"].contains(merging_algorithm) }
    @AppStorage("compare_noise_levels") var compareLevels = false { willSet { objectWillChange.send() } }
    @AppStorage("compare_start") var rangeStart = 1 { willSet { objectWillChange.send() } }
    @AppStorage("compare_end") var rangeEnd = 22 { willSet { objectWillChange.send() } }
    @AppStorage("compare_step") var rangeStep = 4 { willSet { objectWillChange.send() } }

    var noiseRange: NoiseRange { NoiseRange(start: rangeStart, end: rangeEnd, step: rangeStep) }

    @AppStorage("exposure_control") var exposure_control: String = " Linear (full bit range)" { willSet { objectWillChange.send() } }
    @AppStorage("output_bit_depth") var output_bit_depth: String = "Native" { willSet { objectWillChange.send() } }
}

class AppDelegate: NSObject, NSApplicationDelegate {
    
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // ensures that the app is terminated when the window is closed
        // https://stackoverflow.com/a/65743682/6495494
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard DNGExport.pending.wait(timeout: .now()) == .timedOut else { return .terminateNow }
        DNGExport.pending.notify(queue: .main) { sender.reply(toApplicationShouldTerminate: true) }
        return .terminateLater
    }
    
    func applicationDidFinishLaunching(_ notification: Notification) {
        // ensure that tabs cannot be created
        // let _ = NSApplication.shared.windows.map { $0.tabbingMode = .disallowed }
        NSWindow.allowsAutomaticWindowTabbing = false
        let cutoff = Date()
        let alone = Bundle.main.bundleIdentifier.map { id in
            let copies = NSRunningApplication.runningApplications(withBundleIdentifier: id)
            return copies.count == 1 && copies[0].processIdentifier == ProcessInfo.processInfo.processIdentifier
        } ?? false
        BurstFiles.recover(legacyBefore: alone ? cutoff : nil)
        
        initialize_xmp_sdk()
    }

    func applicationWillTerminate(_ notification: Notification) {
        ComparisonWindow.closeAll()
        terminate_xmp_sdk()
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        ComparisonWindow.open(urls)
    }
}

extension Scene {
    // disables window resizability on macos 13
    // https://developer.apple.com/forums/thread/719389?answerId=735997022#735997022
    func windowResizabilityContentSize() -> some Scene {
        if #available(macOS 13.0, *) {
            return windowResizability(.contentSize)
        } else {
            return self
        }
    }
}

@main
struct burstphotoApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject var settings = AppSettings()
    
    var body: some Scene {
        WindowGroup {
            ContentView(settings: settings)
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.willUpdateNotification), perform: { _ in disable_window_resizing()})
        }
        .windowStyle(HiddenTitleBarWindowStyle())
        .windowResizabilityContentSize()
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Compare DNG Files…") { ComparisonWindow.openFiles() }
                    .keyboardShortcut("o")
            }
            CommandGroup(replacing: .help) {
                Button(action: {NSWorkspace.shared.open(URL(string: "https://github.com/NIKKO-cloud/N-Stack#readme")!)}) {
                    Text("N Stack Help")
                }
            }
        }
    }
    
    func disable_window_resizing() {
        for window in NSApplication.shared.windows where window.identifier != ComparisonWindow.identifier {
            // hides the "full screen" green button
            if let zoom_button = window.standardWindowButton(NSWindow.ButtonType.zoomButton) {
                zoom_button.isHidden = true
            }
            
            // disables full screen mode
            window.collectionBehavior = .fullScreenNone
        }
    }
}

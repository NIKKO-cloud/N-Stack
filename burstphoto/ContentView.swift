import SwiftUI


enum AppState {
    case main, processing, image_saved
}

struct MyAlert {
    var show: Bool = false
    var title: String?
    var message: String?
    var dismiss_button: Alert.Button?
}


struct ContentView: View {
    @ObservedObject var settings: AppSettings
    @State private var app_state = AppState.main
    @StateObject var progress = ProcessingProgress()
    @State var my_alert = MyAlert()
    @State private var out_url = URL(fileURLWithPath: "")
    @State var drop_active = false
    
    var body: some View {
        let dropDelegate = MyDropDelegate(settings: settings, app_state: $app_state, progress: progress,
                                          active: $drop_active, my_alert: $my_alert, out_url: $out_url)
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(nsImage: NSImage(named: "drop_icon")!)
                    .resizable().renderingMode(.template).scaledToFit()
                    .foregroundColor(drop_active ? .accentColor : .secondary)
                    .frame(width: 51, height: 51)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    switch app_state {
                    case .main:
                        Text("Drop a RAW burst here").font(.headline)
                        Text("DNG, NEF, ARW, CR2…").font(.caption).foregroundColor(.secondary)
                    case .processing:
                        ProcessingView(progress: progress)
                    case .image_saved:
                        Text("DNG saved").font(.headline)
                        HStack {
                            Button("Preview") { ComparisonWindow.open([out_url]) }
                            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([out_url]) }
                        }.controlSize(.small).help(out_url.lastPathComponent)
                    }
                }
                Spacer(minLength: 4)
                if app_state != .processing {
                    Button("Open DNGs…") { ComparisonWindow.openFiles() }.controlSize(.small)
                }
                HelpButton()
            }
            .padding(.horizontal, 14)
            .frame(maxWidth: .infinity).frame(height: 78)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.035)))
            .overlay(RoundedRectangle(cornerRadius: 8)
                .strokeBorder(drop_active ? Color.accentColor : Color.secondary.opacity(0.4),
                              style: StrokeStyle(lineWidth: 1, dash: [4, 4])).allowsHitTesting(false))

            ProcessingControls(settings: settings)
                .disabled(app_state == .processing)
        }
        .padding(20)
        .frame(width: 472)
        .fixedSize(horizontal: false, vertical: true)
        .contentShape(Rectangle())
        .onDrop(of: ["public.file-url"], delegate: dropDelegate)
        .alert(isPresented: $my_alert.show, content: {
            return Alert(
                title: Text(my_alert.title!),
                message: Text(my_alert.message!),
                dismissButton: my_alert.dismiss_button!
            )
        })
        .onReceive(progress.$show_nonbayer_hq_alert.removeDuplicates(), perform: { val in
            if val {
                my_alert.title = "Higher quality not supported"
                my_alert.message = "You have selected the \"Higher quality\" merging algorithm but your camera only supports the \"Fast\" algorithm. Press OK to use the \"Fast\" algorithm."
                my_alert.dismiss_button = .default(Text("OK"))
                my_alert.show = true
                settings.merging_algorithm = "Fast"
            }
        })
        .onReceive(progress.$show_nonbayer_exposure_alert.removeDuplicates(), perform: { val in
            if val {
                my_alert.title = "Exposure control not supported"
                my_alert.message = "You have selected exposure control other than \"Off\", which is not supported for your camera. Press OK to disable exposure control."
                my_alert.dismiss_button = .default(Text("OK"))
                my_alert.show = true
                settings.exposure_control = " Off"
            }
        })
        .onReceive(progress.$show_nonbayer_bit_depth_alert.removeDuplicates(), perform: { val in
            if val {
                my_alert.title = "16 bit output bit depth not supported"
                my_alert.message = "You have selected \"Scale to 16 bit\" as output bit depth but your camera only supports the \"Native\" output bit depth. Press OK to use the \"Native\" output bit depth."
                my_alert.dismiss_button = .default(Text("OK"))
                my_alert.show = true
                settings.output_bit_depth = "Native"
            }
        })
        .onReceive(progress.$show_exposure_bit_depth_alert.removeDuplicates(), perform: { val in
            if val {
                my_alert.title = "16 bit output bit depth not supported"
                my_alert.message = "You have selected the combination \"Scale to 16 bit\" as output bit depth and exposure control \"Off\", which is not supported. Press OK to use the \"Native\" output bit depth."
                my_alert.dismiss_button = .default(Text("OK"))
                my_alert.show = true
                settings.output_bit_depth = "Native"
            }
        })
    }
}


struct ProcessingView: View {
    @ObservedObject var progress: ProcessingProgress

    func progress_int_to_str(_ int: Int) -> String {
        
        if progress.includes_conversion && progress.int < 10000000 {
            return "Converting images to DNG..."
        } else if progress.int < 20000000 {
            return "Loading images..."
        } else if progress.int < 100000000 {
            
            // use a very high number for the 100% mark to minimize any rounding errors
            let percent = round(Double(progress.int-20000000)/800000*10)/10.0
                       
            return "Processing images (\(percent)%)..."
            
        } else {
            return "Saving processed image..."
        }
    }
    
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let level = progress.levelStatus {
                Text(level).font(.headline)
            }
            ProgressView(progress_int_to_str(progress.int), value: Double(progress.int), total: 110000000)
        }
    }
}


private struct ProcessingControls: View {
    @ObservedObject var settings: AppSettings
    @State private var skipHaptic = false
    private let sizes = ["Small", "Medium", "Large"]
    private let exposures = [" Off", " Linear (full bit range)", " Linear (relative +1 EV)",
                             " Non-linear (target ±0 EV)", " Non-linear (target +1 EV)"]
    private var strengthLimit: Double { settings.merging_algorithm == "Motion-safe HQ" || (settings.supportsStaticDetail && settings.staticDetail) ? 22 : 23 }
    private var strength: Binding<Double> {
        Binding(get: { min(settings.noise_reduction, strengthLimit) }, set: { settings.noise_reduction = $0 })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("Output mode", selection: $settings.compareLevels) {
                Text("Single DNG").tag(false)
                Text("Compare levels").tag(true)
            }
            .labelsHidden().pickerStyle(SegmentedPickerStyle())

            VStack(alignment: .leading, spacing: 5) {
                if settings.compareLevels {
                    HStack(spacing: 10) {
                        levelPicker("From", selection: Binding(get: { settings.rangeStart }, set: {
                            settings.rangeStart = $0
                            settings.rangeEnd = max($0, settings.rangeEnd)
                        }))
                        levelPicker("To", selection: Binding(get: { settings.rangeEnd }, set: {
                            settings.rangeEnd = $0
                            settings.rangeStart = min(settings.rangeStart, $0)
                        }))
                        levelPicker("Step", selection: $settings.rangeStep)
                    }
                    Text(settings.noiseRange.levels.map(String.init).joined(separator: " · "))
                        .font(.caption).foregroundColor(.secondary).lineLimit(2)
                        .accessibilityLabel("Noise levels to process")
                        .accessibilityValue(settings.noiseRange.levels.map(String.init).joined(separator: ", "))
                } else {
                    HStack(spacing: 8) {
                        Text("Noise reduction")
                        Slider(value: strength, in: 1...strengthLimit, step: 1)
                            .accessibilityLabel("Noise reduction")
                            .onChange(of: settings.noise_reduction) { _ in
                                if !skipHaptic { NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now) }
                                skipHaptic = false
                            }
                        Text(strength.wrappedValue == 23 ? "Max" : String(Int(strength.wrappedValue)))
                            .font(.body.monospacedDigit()).frame(minWidth: 24, alignment: .trailing)
                        Stepper("Noise reduction", value: strength, in: 1...strengthLimit,
                                onEditingChanged: { skipHaptic = $0 }).labelsHidden()
                    }
                    Text(strength.wrappedValue == 23
                         ? "Simple average without alignment."
                         : settings.merging_algorithm == "Motion-safe HQ"
                           ? "Uses the selected strength in still areas and protects moving edges."
                           : "Lower levels preserve moving detail. Higher levels reduce more noise.")
                        .font(.caption).foregroundColor(.secondary)
                }
            }
            .frame(maxWidth: .infinity, minHeight: 58, alignment: .leading)

            Divider()
            settingRow("Exposure control") {
                Picker("Exposure control", selection: $settings.exposure_control) {
                    ForEach(exposures, id: \.self) { Text($0.trimmingCharacters(in: .whitespaces)).tag($0) }
                }
                .labelsHidden().pickerStyle(MenuPickerStyle())
            }
            settingRow("Tile size") { segments("Tile size", sizes, selection: $settings.tile_size) }
            settingRow("Search distance") { segments("Search distance", sizes, selection: $settings.search_distance) }
            settingRow("Merging algorithm") {
                Picker("Merging algorithm", selection: $settings.merging_algorithm) {
                    ForEach(["Fast", "Higher quality", "Motion-safe HQ", "Clean background"], id: \.self) { Text($0).tag($0) }
                }
                .labelsHidden().pickerStyle(MenuPickerStyle())
            }
            if settings.supportsStaticDetail {
                Toggle("Refine static detail", isOn: $settings.staticDetail)
                    .help("Use matching RAW texture across at least three frames to refine static detail. Single-level output compares the same HQ mode with the refinement off and on.")
            }
            settingRow("Output bit depth") {
                segments("Output bit depth", ["Native", "Scale to 16 bit"], selection: $settings.output_bit_depth)
            }
        }
    }

    private func levelPicker(_ label: String, selection: Binding<Int>) -> some View {
        Picker(label, selection: selection) {
            ForEach(1...22, id: \.self) { Text(String($0)).tag($0) }
        }
        .pickerStyle(MenuPickerStyle())
    }

    private func settingRow<Control: View>(_ name: String, @ViewBuilder control: () -> Control) -> some View {
        HStack {
            Text(name)
            Spacer(minLength: 8)
            control().frame(width: 248)
        }
    }

    private func segments(_ name: String, _ options: [String], selection: Binding<String>) -> some View {
        Picker(name, selection: selection) {
            ForEach(options, id: \.self) { Text($0).tag($0) }
        }
        .labelsHidden().pickerStyle(SegmentedPickerStyle())
    }
}

struct MyDropDelegate: DropDelegate {
    @ObservedObject var settings: AppSettings
    @Binding var app_state: AppState
    @ObservedObject var progress: ProcessingProgress
    @Binding var active: Bool
    @Binding var my_alert: MyAlert
    @Binding var out_url: URL
    
    
    func validateDrop(info: DropInfo) -> Bool {
        return app_state != .processing && info.hasItemsConforming(to: ["public.file-url"])
    }
    
    func dropEntered(info: DropInfo) {
        self.active = true
        if (app_state != .processing) {
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        }
    }
    
    func dropExited(info: DropInfo) {
        self.active = false
        if (app_state != .processing) {
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        }
    }
    
    func performDrop(info: DropInfo) -> Bool {
        let providers = info.itemProviders(for: ["public.file-url"])
        guard app_state != .processing, !providers.isEmpty else { return false }
        active = false
        app_state = .processing
        progress.levelStatus = nil
        progress.int = 0
        progress.includes_conversion = false
        progress.show_nonbayer_hq_alert = false
        progress.show_nonbayer_exposure_alert = false
        progress.show_nonbayer_bit_depth_alert = false
        progress.show_exposure_bit_depth_alert = false
        let options = BurstOptions(settings)

        // Finder resolves providers asynchronously and can fail individual items.
        // Collect on the main queue before handing one immutable burst to the worker.
        let group = DispatchGroup()
        var dropped = [URL]()
        for provider in providers {
            group.enter()
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                DispatchQueue.main.async {
                    if let url = url, url.isFileURL { dropped.append(url) }
                    group.leave()
                }
            }
        }
        group.notify(queue: .main) {
            guard dropped.count == providers.count else {
                showError("One or more dropped files could not be opened. Try dropping the burst again.")
                return
            }
            let sources = dropped
            BurstRun.queue.async {
                let access = FileAccess(sources)
                let result = Result { try withExtendedLifetime(access) {
                    let inputs = try burstInputFiles(sources)
                    return try BurstRun.process(inputs, options: options, progress: progress)
                } }
                DispatchQueue.main.async {
                    switch result {
                    case .success(let batch):
                        if options.presentsComparison {
                            app_state = .main
                            ComparisonWindow.present(batch.files, temporary: batch.temporary, issue: batch.issue)
                        } else if let file = batch.files.first {
                            out_url = file.url
                            app_state = .image_saved
                        }
                    case .failure(let error):
                        showError(BurstRun.failureText(error))
                    }
                }
            }
        }
        return true
    }

    private func showError(_ message: String) {
        app_state = .main
        my_alert = MyAlert(show: true, title: "Burst could not be processed", message: message,
                           dismiss_button: .default(Text("OK")))
    }
}


struct HelpButton: View {
    // https://blog.urtti.com/creating-a-macos-help-button-in-swiftui
    let action: () -> Void = {NSWorkspace.shared.open(URL(string: "https://burst.photo/help/")!)}

    var body: some View {
        Button(action: action, label: {
            ZStack {
                Circle()
                    .strokeBorder(Color(NSColor.separatorColor), lineWidth: 0.5)
                    .background(Circle().foregroundColor(Color(NSColor.controlColor)))
                    .shadow(color: Color(NSColor.separatorColor).opacity(0.3), radius: 1)
                    .frame(width: 25, height: 25)
                Text("?").font(.system(size: 18, weight: .medium)).opacity(0.8)
            }
        })
        .buttonStyle(PlainButtonStyle())
    }
}

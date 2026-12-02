import Foundation

@main
struct MyProgram {
    private static let usage =
        "Usage: burst-cli {fast|hq|motion-hq|clean-fixed|clean-edges|clean-auto|anchor-hq|guided-hq|clean} INPUT_DIRECTORY OUTPUT_DIRECTORY [strength 1...22, or 23 for unaligned average in fast/hq] [Off|LinearFullRange|Linear1EV|Curve0EV|Curve1EV] [--static-detail (hq, anchor-hq, motion-hq)]"

    static func main() {
        do { try process(Array(CommandLine.arguments.dropFirst())) } catch {
            FileHandle.standardError.write(Data(("\(error)\n").utf8))
            exit(EXIT_FAILURE)
        }
    }

    private static func process(_ arguments: [String]) throws {
        if arguments == ["--help"] || arguments.isEmpty {
            print(usage)
            return
        }
        var args = arguments
        let staticDetail = args.last == "--static-detail"
        if staticDetail { args.removeLast() }
        guard (3...5).contains(args.count) else { throw CLIError(message: usage) }
        let mode: BackgroundRecovery
        switch args[0] {
        case "fast", "hq": mode = .off
        default:
            guard let selected = BackgroundRecovery(rawValue: args[0]), selected != .off else {
                throw CLIError(message: usage)
            }
            mode = selected
        }
        let level = args.count >= 4 ? Int(args[3]) : 13
        let exposure = args.count == 5 ? args[4] : "Off"
        guard let level = level, (1...23).contains(level),
            ["Off", "LinearFullRange", "Linear1EV", "Curve0EV", "Curve1EV"].contains(exposure)
        else { throw CLIError(message: usage) }
        if staticDetail && (!["hq", "motion-hq", "anchor-hq"].contains(args[0]) || level == 23) {
            throw CLIError(message: "--static-detail supports hq, motion-hq and anchor-hq at strengths 1 to 22.")
        }
        if mode == .motion && level == 23 {
            throw CLIError(message: "Motion-safe HQ uses aligned strengths 1 to 22. Level 23 is the unaligned average in fast and hq.")
        }
        let source = URL(fileURLWithPath: args[1], isDirectory: true).standardizedFileURL
        let output = URL(fileURLWithPath: args[2], isDirectory: true).standardizedFileURL
        guard source.resolvingSymlinksInPath() != output.resolvingSymlinksInPath() else {
            throw CLIError(message: "Select separate input and output directories.")
        }
        initialize_xmp_sdk()
        defer { terminate_xmp_sdk() }
        let temporary = try BurstFiles()
        defer { withExtendedLifetime(temporary) {} }
        let files = try burstInputFiles([source]).filter {
            (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        }
        if staticDetail {
            let minimum = mode == .anchorOnly ? 4 : 3
            guard files.count >= minimum else {
                throw CLIError(message: "\(args[0]) --static-detail requires at least \(minimum) distinct Bayer RAW frames.")
            }
        }
        guard files.count >= 2 else { throw AlignmentError.less_than_two_images }
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let progress = ProcessingProgress()
        let prepared = try RawInputCache.prepare(files, in: temporary.root, progress: progress)
        let result = try perform_denoising(
            inputs: prepared, progress: progress, merging_algorithm: args[0] == "fast" ? "Fast" : "Higher quality",
            noise_reduction: Double(level), exposure_control: exposure, out_dir: output.path,
            workspace: temporary.root, cacheMergedTexture: false, recovery: mode, staticDetail: staticDetail)
        print(result.path)
    }
    private struct CLIError: Error, CustomStringConvertible {
        let message: String
        var description: String { message }
    }
}

import Foundation

struct ComparisonFile: Identifiable {
    let url: URL
    let level: Int?
    var title: String? = nil
    var id: URL { url }
    var label: String { title ?? level.map { "Level \($0)" } ?? url.deletingPathExtension().lastPathComponent }
}

struct BurstExporter {
    private let workspace: URL
    private let output: URL
    private let drafts: URL
    private let compatibilityConversion: Bool
    private let grouped: Bool
    private let preserveExisting: Bool
    private let files = FileManager.default

    var batchSize: Int { grouped ? 4 : 1 }

    init(workspace: URL, output: URL, count: Int, preserveExisting: Bool) throws {
        self.workspace = workspace
        self.output = output
        self.preserveExisting = preserveExisting
        compatibilityConversion = FileManager.default.fileExists(atPath: RawInputCache.converter.path)
        grouped = count > 1 && compatibilityConversion
        drafts = grouped ? workspace.appendingPathComponent("Drafts", isDirectory: true) : output
        if grouped { try files.createDirectory(at: drafts, withIntermediateDirectories: false) }
    }

    func write(_ raw: MergedRAW, level: Int, title: String? = nil, side: ComparisonSide? = nil,
               validateSource: () throws -> Void) throws -> ComparisonFile {
        let filename = side.map { String(raw.filename.dropLast(4)) + "_" + $0.rawValue + ".dng" } ?? raw.filename
        let directory = workspace.appendingPathComponent("Output-" + UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: directory) }
        let staged = directory.appendingPathComponent(filename)

        try validateSource()
        do {
            try texture_to_dng(raw.pixels, raw.source, staged, raw.white)
        } catch {
            try validateSource()
            throw error
        }

        // A single output goes through compatibility conversion before it is
        // published. A comparison can convert several drafts together.
        let ready: URL
        if compatibilityConversion && !grouped {
            let converted = directory.appendingPathComponent("Converted", isDirectory: true)
            ready = try convertDNGOutputs([staged], to: converted)[0]
        } else {
            ready = staged
        }
        try validateSource()
        let saved = try publishDNG(ready, at: drafts.appendingPathComponent(filename), preserveExisting: preserveExisting)
        return ComparisonFile(url: saved, level: level, title: title)
    }

    func finish(_ batch: [ComparisonFile], progress: ProcessingProgress, into published: inout [ComparisonFile]) throws {
        guard grouped, !batch.isEmpty else {
            published.append(contentsOf: batch)
            return
        }
        DispatchQueue.main.async { progress.finishingOutputs = true }
        defer { DispatchQueue.main.async { progress.finishingOutputs = false } }
        try convert(batch, into: &published)
    }

    private func convert(_ batch: [ComparisonFile], into published: inout [ComparisonFile]) throws {
        let directory = workspace.appendingPathComponent("Converted-" + UUID().uuidString, isDirectory: true)
        defer { try? files.removeItem(at: directory) }
        let ready: [URL]
        do {
            ready = try convertDNGOutputs(batch.map(\.url), to: directory)
        } catch {
            guard batch.count > 1 else { throw error }
            // Recover the valid prefix in fresh directories if a batch fails.
            try? files.removeItem(at: directory)
            for candidate in batch { try convert([candidate], into: &published) }
            return
        }
        for (candidate, file) in zip(batch, ready) {
            let saved = try publishDNG(file, at: output.appendingPathComponent(file.lastPathComponent))
            published.append(ComparisonFile(url: saved, level: candidate.level, title: candidate.title))
            try? files.removeItem(at: candidate.url)
        }
    }
}

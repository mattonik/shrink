import AppKit
import Foundation
import Observation
import ShrinkCore

@MainActor
@Observable
final class AppModel {
    struct Item: Identifiable {
        enum Kind {
            case video
            case pdf
        }

        enum Source: Equatable {
            case video(VideoInfo)
            case pdf(PDFInfo)
        }

        enum State: Equatable {
            case ready
            case converting(Double)
            case done(output: URL, byteCount: Int64)
            /// Deliberately left alone; the original file is the result.
            case skipped(String)
            case failed(String)
            case cancelled
        }

        let id = UUID()
        let url: URL
        let kind: Kind
        var source: Source?
        var state: State = .ready
        /// Set when a conversion succeeded but needs a second look.
        var warning: String?
        /// How long the conversion has to go, once there is enough to judge by.
        var timeLeft: String?

        var sourceByteCount: Int64? {
            switch source {
            case .video(let info): info.byteCount
            case .pdf(let info): info.byteCount
            case nil: nil
            }
        }

        var isPending: Bool {
            switch state {
            case .ready: true
            case .converting, .done, .skipped, .failed, .cancelled: false
            }
        }

        var isFinished: Bool {
            switch state {
            case .done, .skipped, .failed, .cancelled: true
            case .ready, .converting: false
            }
        }

        /// A PDF that must not be rewritten stays that way at any setting.
        var canConvertAgain: Bool {
            if case .pdf(let info) = source, info.skipReason != nil { return false }
            return isFinished
        }
    }

    var items: [Item] = []
    var settings = EncodeSettings() { didSet { saveSettings() } }
    var pdfQuality: PDFQuality = .ebook { didSet { saveSettings() } }
    /// Where results go; nil puts each one next to its original.
    var outputFolder: URL? { didSet { saveSettings() } }
    /// Set when a dropped folder had nothing in it to convert.
    var emptyFolderNotice: String?
    /// Told how a run went, unless it was cancelled.
    var onRunFinished: ((String) -> Void)?
    var tools: ToolPaths? = ToolPaths.locate()
    var ghostscript: URL? = ToolPaths.locateGhostscript()
    var isConverting = false
    private(set) var runPosition: (index: Int, total: Int)?

    private var conversionTask: Task<Void, Never>?
    private let defaults: UserDefaults?

    /// Settings are remembered in `defaults`; without one they last as long
    /// as the model, which keeps tests from seeing each other's choices.
    init(defaults: UserDefaults? = nil) {
        self.defaults = defaults
        guard let defaults else { return }
        // Read everything before assigning: each assignment saves them all.
        let saved = EncodeSettings()
        let resolution = defaults.string(forKey: "resolution").flatMap(ResolutionPreset.init) ?? saved.resolution
        let quality = defaults.string(forKey: "quality").flatMap(Quality.init) ?? saved.quality
        let keepAudio = defaults.object(forKey: "keepAudio") as? Bool ?? saved.keepAudio
        let useHEVC = defaults.object(forKey: "useHEVC") as? Bool ?? saved.useHEVC
        let pdf = defaults.string(forKey: "pdfQuality").flatMap(PDFQuality.init) ?? .ebook
        let folder = defaults.string(forKey: "outputFolder").map { URL(filePath: $0, directoryHint: .isDirectory) }
        settings = EncodeSettings(resolution: resolution, quality: quality, keepAudio: keepAudio, useHEVC: useHEVC)
        outputFolder = folder
        pdfQuality = pdf
    }

    private func saveSettings() {
        guard let defaults else { return }
        defaults.set(settings.resolution.rawValue, forKey: "resolution")
        defaults.set(settings.quality.rawValue, forKey: "quality")
        defaults.set(settings.keepAudio, forKey: "keepAudio")
        defaults.set(settings.useHEVC, forKey: "useHEVC")
        defaults.set(pdfQuality.rawValue, forKey: "pdfQuality")
        defaults.set(outputFolder?.path, forKey: "outputFolder")
    }

    var hasAnyTool: Bool { tools != nil || ghostscript != nil }
    var hasVideos: Bool { items.contains { $0.kind == .video } }
    var hasPDFs: Bool { items.contains { $0.kind == .pdf } }

    var canConvert: Bool {
        !isConverting && items.contains { $0.isPending && $0.source != nil }
    }

    func recheckTools() {
        tools = ToolPaths.locate()
        ghostscript = ToolPaths.locateGhostscript()
    }

    /// Takes files dropped on the window. A result can be dragged out of the
    /// list, and one let go too early must not come back as a new file.
    func drop(urls: [URL]) {
        let results = items.compactMap { item in
            if case .done(let output, _) = item.state { output.standardizedFileURL } else { nil }
        }
        add(urls: urls.filter { !results.contains($0.standardizedFileURL) })
    }

    /// Adds dropped or chosen files, and everything convertible inside
    /// dropped folders.
    func add(urls: [URL]) {
        let folders = urls.filter(isPlainFolder)
        addFiles(urls.filter { !folders.contains($0) })
        guard !folders.isEmpty else { return }
        Task {
            // A big folder, or one on a network drive, takes a while to walk.
            let found = await Task.detached { folders.flatMap(convertibleFiles) }.value
            addFiles(found)
            if found.isEmpty {
                emptyFolderNotice = folders.count == 1
                    ? "“\(folders[0].lastPathComponent)” has no videos or PDFs in it."
                    : "Those folders have no videos or PDFs in them."
            }
        }
    }

    /// Skips unsupported and duplicate entries, then reads each one's details
    /// in the background.
    private func addFiles(_ urls: [URL]) {
        // Duplicates within one batch too: Open With can deliver a file twice,
        // and a second row for it would never be read.
        var seen = Set(items.map(\.url.standardizedFileURL))
        let accepted = urls
            .map(\.standardizedFileURL)
            .filter { (isVideoFile($0) || isPDFFile($0)) && seen.insert($0).inserted }
        guard !accepted.isEmpty else { return }

        let added = accepted.map { Item(url: $0, kind: isPDFFile($0) ? .pdf : .video) }
        items.append(contentsOf: added)
        read(added)
    }

    /// Makes a finished row ready for the next run, usually at other settings.
    /// It starts over from reading the file, which may have changed since, and
    /// from finding the tools, which may be what was missing.
    func convertAgain(_ item: Item) {
        guard !isConverting, item.canConvertAgain else { return }
        recheckTools()
        update(item.id) {
            $0.source = nil
            $0.warning = nil
            $0.state = .ready
        }
        read([item])
    }

    /// Four at a time: a folder can hold hundreds of files, and starting an
    /// ffprobe for each of them at once would bog the Mac down.
    private func read(_ new: [Item]) {
        var readable: [(url: URL, kind: Item.Kind)] = []
        for item in new {
            if let missing = missingToolMessage(for: item.kind) {
                update(item.id) { $0.state = .failed(missing) }
            } else {
                readable.append((item.url, item.kind))
            }
        }
        let queue = readable
        Task {
            await withTaskGroup(of: Void.self) { group in
                var rest = queue.makeIterator()
                for _ in 0..<4 {
                    guard let next = rest.next() else { break }
                    group.addTask { await self.probe(next.url, kind: next.kind) }
                }
                for await _ in group {
                    guard let next = rest.next() else { continue }
                    group.addTask { await self.probe(next.url, kind: next.kind) }
                }
            }
        }
    }

    private func missingToolMessage(for kind: Item.Kind) -> String? {
        switch kind {
        case .video where tools == nil: "Videos need ffmpeg: brew install ffmpeg"
        case .pdf where ghostscript == nil: "PDFs need Ghostscript: brew install ghostscript"
        default: nil
        }
    }

    private func probe(_ url: URL, kind: Item.Kind) async {
        do {
            switch kind {
            case .video:
                guard let tools else { return }
                let info = try await Transcoder(tools: tools).probe(url)
                update(url) { $0.source = .video(info) }
            case .pdf:
                // PDFKit parsing and the signature scan read the whole file,
                // so keep them off the main thread for large documents.
                let info = try await Task.detached { try PDFInspector.inspect(url) }.value
                update(url) { item in
                    item.source = .pdf(info)
                    if let reason = info.skipReason { item.state = .skipped(reason) }
                }
            }
        } catch {
            update(url) { $0.state = .failed(error.localizedDescription) }
        }
    }

    func remove(_ item: Item) {
        items.removeAll { $0.id == item.id }
    }

    var hasFinishedItems: Bool {
        items.contains(where: \.isFinished)
    }

    func clearFinished() {
        items.removeAll(where: \.isFinished)
    }

    func convert() {
        guard !isConverting else { return }
        let pending = items.filter { $0.isPending && $0.source != nil }.map(\.id)
        guard !pending.isEmpty else { return }

        // Settings are fixed for the whole run; the panel is disabled anyway.
        let videoSettings = settings
        let pdfQuality = pdfQuality
        let chosenFolder = outputFolder
        isConverting = true
        // Without this, a Mac on battery idles to sleep halfway through a long
        // batch and the conversion just stops until someone wakes it.
        let activity = ProcessInfo.processInfo.beginActivity(
            options: .userInitiated, reason: "Converting files")
        conversionTask = Task {
            defer {
                ProcessInfo.processInfo.endActivity(activity)
                isConverting = false
                runPosition = nil
                conversionTask = nil
            }
            for (index, id) in pending.enumerated() {
                if Task.isCancelled {
                    update(id) { if $0.isPending { $0.state = .cancelled } }
                    continue
                }
                runPosition = (index + 1, pending.count)
                guard let item = items.first(where: { $0.id == id }) else { continue }
                let folder = chosenFolder ?? item.url.deletingLastPathComponent()
                // Checked first: otherwise it only shows after the whole encode.
                guard FileManager.default.isWritableFile(atPath: folder.path) else {
                    update(id) {
                        $0.state = .failed("Can't save in \(folder.path). Choose another folder under Save to, then convert again.")
                    }
                    continue
                }
                switch item.source {
                case .video(let info):
                    guard let tools else { continue }
                    let output = outputURL(
                        videoSettings.outputFileName(for: item.url), in: folder, isShared: chosenFolder != nil, for: id)
                    await run(id, Transcoder(tools: tools).transcode(
                        input: item.url, output: output, settings: videoSettings, info: info))
                case .pdf:
                    guard let ghostscript else { continue }
                    let output = outputURL(
                        pdfQuality.outputFileName(for: item.url), in: folder, isShared: chosenFolder != nil, for: id)
                    await run(id, PDFCompressor(ghostscript: ghostscript).compress(
                        input: item.url, output: output, quality: pdfQuality))
                case nil:
                    break
                }
            }
            if !Task.isCancelled { onRunFinished?(summary(of: pending)) }
        }
    }

    /// Where a result goes, numbered like "demo-720p 2.mp4" when its name is
    /// taken: by a file in this list or another row's result, say demo.mov and
    /// demo.mp4 together, and in a chosen folder by any file at all, since a
    /// namesake there may well have come from somewhere else.
    private func outputURL(_ name: String, in folder: URL, isShared: Bool, for id: UUID) -> URL {
        var taken = Set<String>()
        for item in items {
            taken.insert(item.url.path.lowercased())  // Mac volumes ignore case
            if item.id != id, case .done(let output, _) = item.state { taken.insert(output.path.lowercased()) }
        }
        let plain = folder.appending(path: name)
        var candidate = plain
        var number = 2
        while taken.contains(candidate.path.lowercased())
            || (isShared && FileManager.default.fileExists(atPath: candidate.path))
        {
            let base = plain.deletingPathExtension().lastPathComponent
            candidate = folder.appending(path: "\(base) \(number).\(plain.pathExtension)")
            number += 1
        }
        return candidate
    }

    /// "2 converted, 31 MB saved, 1 failed"
    private func summary(of ids: [UUID]) -> String {
        var (converted, kept, failed, saved) = (0, 0, 0, Int64(0))
        for item in items where ids.contains(item.id) {
            switch item.state {
            case .done(_, let byteCount):
                converted += 1
                saved += (item.sourceByteCount ?? byteCount) - byteCount
            case .skipped: kept += 1
            case .failed: failed += 1
            case .ready, .converting, .cancelled: break
            }
        }
        var parts: [String] = []
        if converted > 0 { parts.append("\(converted) converted") }
        if saved > 0 { parts.append("\(formatBytes(saved)) saved") }
        if kept > 0 { parts.append("\(kept) kept as \(kept == 1 ? "it was" : "they were")") }
        if failed > 0 { parts.append("\(failed) failed") }
        return parts.joined(separator: ", ")
    }

    func cancel() {
        conversionTask?.cancel()
    }

    /// Cancels the run and returns once it has wound down, so quitting can
    /// wait for the tools to be stopped.
    func cancelAndWait() async {
        guard let task = conversionTask else { return }
        task.cancel()
        await task.value
    }

    /// Runs one conversion and records how it ended.
    ///
    /// No cleanup on cancel or failure, on purpose: ffmpeg and Ghostscript
    /// write into a scratch folder and only a finished result reaches the
    /// output path, so whatever is at that path then was there before and
    /// belongs to the user.
    private func run(_ id: UUID, _ events: AsyncThrowingStream<ConversionEvent, Error>) async {
        update(id) {
            $0.state = .converting(0)
            $0.timeLeft = nil
        }
        let clock = SuspendingClock()  // stands still while the Mac sleeps, as ffmpeg does
        let start = clock.now
        do {
            var outcome: ConversionOutcome?
            for try await event in events {
                switch event {
                case .progress(let fraction):
                    let elapsed = (clock.now - start) / .seconds(1)
                    update(id) {
                        $0.state = .converting(fraction)
                        $0.timeLeft = formatTimeLeft(fraction: fraction, elapsedSeconds: elapsed)
                    }
                case .finished(let result): outcome = result
                }
            }
            // A cancelled stream can end without throwing, so confirm before
            // reporting success — otherwise a cancelled file shows as done.
            try Task.checkCancellation()

            switch outcome {
            case .compressed(let output, let byteCount, let warning):
                update(id) {
                    $0.state = .done(output: output, byteCount: byteCount)
                    $0.warning = warning
                }
            case .keptOriginal(let reason):
                update(id) { $0.state = .skipped(reason) }
            case nil:
                update(id) { $0.state = .failed("The conversion stopped without a result") }
            }
        } catch is CancellationError {
            update(id) { $0.state = .cancelled }
        } catch {
            update(id) { $0.state = .failed(error.localizedDescription) }
        }
    }

    private func update(_ id: UUID, _ mutate: (inout Item) -> Void) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        mutate(&items[index])
    }

    private func update(_ url: URL, _ mutate: (inout Item) -> Void) {
        guard let index = items.firstIndex(where: { $0.url == url }) else { return }
        mutate(&items[index])
    }

    func chooseFiles() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.message = "Choose videos or PDFs to shrink, or folders of them"
        if panel.runModal() == .OK {
            add(urls: panel.urls)
        }
    }

    func chooseOutputFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = outputFolder
        panel.prompt = "Choose"
        panel.message = "Choose where to save converted files"
        if panel.runModal() == .OK { outputFolder = panel.url }
    }

    func reveal(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }
}

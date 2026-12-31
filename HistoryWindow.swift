import AVFoundation
import SwiftUI
import AppKit
import UniformTypeIdentifiers

final class TranscriptHistoryWindowController: NSWindowController, ObservableObject, AVAudioPlayerDelegate {
    enum Page: String, CaseIterable {
        case general = "General"
        case history = "History"
        case insights = "Insights"
    }

    @Published private(set) var records: [TranscriptRecord] = []
    @Published private(set) var status = ""
    @Published private(set) var playingID: Int64?
    @Published private(set) var copiedRecordID: Int64?
    private var copyFeedback: DispatchWorkItem?
    @Published private(set) var expandedTimestampEntries: Set<Int64> = []
    @Published private(set) var searchError: String?
    @Published private(set) var insightSessions: [InsightSession] = []
    @Published private(set) var insightsError: String?
    @Published var query = ""
    @Published private(set) var isTranscribingFile = false
    @Published private(set) var importStatus = ""
    @Published private(set) var importedRecordID: Int64?
    @Published private(set) var pendingImportName: String?
    @Published private(set) var pendingImportError: String?

    private let pageHost = NSView()
    private var pageControllers: [Page: NSViewController] = [:]
    @Published private(set) var currentPage: Page = .general
    private let history: TranscriptHistory
    private let currentDictionary: () -> PersonalDictionary
    private let prepareCorrection: (String) throws -> () throws -> Void
    private let onEdit: (String, String, Int64) -> Void
    private let canTranscribeFile: () -> Bool
    private var player: AVAudioPlayer?
    private var playbackQueue: ArraySlice<URL> = []

    init(
        history: TranscriptHistory,
        general: NSView,
        currentDictionary: @escaping () -> PersonalDictionary = { PersonalDictionary() },
        prepareCorrection: @escaping (String) throws -> () throws -> Void,
        onEdit: @escaping (String, String, Int64) -> Void = { _, _, _ in },
        canTranscribeFile: @escaping () -> Bool = { true }
    ) {
        self.history = history
        self.currentDictionary = currentDictionary
        self.prepareCorrection = prepareCorrection
        self.onEdit = onEdit
        self.canTranscribeFile = canTranscribeFile
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 850, height: 560),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Voice"
        window.acceptsMouseMovedEvents = true
        super.init(window: window)
        let generalController = NSViewController()
        generalController.view = general
        let historyController = NSHostingController(rootView: Group {
            HistoryPage(controller: self)
        })
        let insightsController = NSHostingController(rootView: Group {
            InsightsPage(controller: self)
        })
        pageControllers = [.general: generalController, .history: historyController, .insights: insightsController]
        let header = NSHostingView(rootView: Group {
            VoiceWindowTabs(controller: self)
        })
        let shell = NSViewController()
        let layout = NSView(frame: NSRect(origin: .zero, size: NSSize(width: 850, height: 560)))
        shell.view = layout
        for controller in pageControllers.values { shell.addChild(controller) }

        header.translatesAutoresizingMaskIntoConstraints = false
        pageHost.translatesAutoresizingMaskIntoConstraints = false
        layout.addSubview(header)
        layout.addSubview(pageHost)
        NSLayoutConstraint.activate([
            layout.widthAnchor.constraint(greaterThanOrEqualToConstant: 640),
            layout.heightAnchor.constraint(greaterThanOrEqualToConstant: 400),
            header.leadingAnchor.constraint(equalTo: layout.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: layout.trailingAnchor),
            header.topAnchor.constraint(equalTo: layout.topAnchor),
            header.heightAnchor.constraint(equalToConstant: 42),
            pageHost.leadingAnchor.constraint(equalTo: layout.leadingAnchor),
            pageHost.trailingAnchor.constraint(equalTo: layout.trailingAnchor),
            pageHost.topAnchor.constraint(equalTo: header.bottomAnchor),
            pageHost.bottomAnchor.constraint(equalTo: layout.bottomAnchor)
        ])
        window.contentViewController = shell
        window.appearance = NSAppearance(named: .darkAqua)
        mountPage(.general)
        window.contentMinSize = NSSize(width: 640, height: 400)
        window.setContentSize(NSSize(width: 850, height: 560))
        reload()
    }

    required init?(coder: NSCoder) { nil }

    func select(page: Page) {
        if page == .history { reload() }
        if currentPage != page {
            currentPage = page
            mountPage(page)
        }
        if page == .insights { reloadInsights() }
    }

    private func mountPage(_ page: Page) {
        guard let view = pageControllers[page]?.view else { return }
        for old in pageHost.subviews { old.removeFromSuperview() }
        pageHost.fill(with: view)
    }

    func show(page: Page) {
        select(page: page)
        if window?.isVisible == false { window?.center() }
        showWindow(nil)
        if page == .insights { reloadInsights() }
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func chooseAudioFile() {
        guard !isTranscribingFile, let window, checkFileTranscriptionAvailable() else { return }
        let panel = NSOpenPanel()
        panel.title = "Transcribe Audio File"
        panel.prompt = "Transcribe"
        panel.allowedContentTypes = [.audio]
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.beginSheetModal(for: window) { [weak self] response in
            if response == .OK, let url = panel.url { self?.transcribeAudioFile(url) }
        }
    }

    private func checkFileTranscriptionAvailable() -> Bool {
        guard canTranscribeFile() else {
            importStatus = "Finish the current dictation before transcribing a file."
            return false
        }
        return true
    }

    private func runAudioTask(_ progress: String, success: String, failure: String,
                              operation: @escaping (TranscriptHistory) throws -> Int64?) {
        if pendingImportError != nil { dismissFailedImport() }
        status = ""
        importStatus = progress
        isTranscribingFile = true
        let history = self.history
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { try operation(history) }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                isTranscribingFile = false
                switch result {
                case .success(let focusID):
                    if focusID != nil { query = "" }
                    reload()
                    if let focusID { importedRecordID = focusID }
                    pendingImportName = nil
                    pendingImportError = nil
                    importStatus = success
                case .failure(let error):
                    importStatus = "\(failure) \(error.localizedDescription)"
                    if pendingImportName != nil { pendingImportError = importStatus }
                }
            }
        }
    }

    private func transcribeAudioFile(_ url: URL) {
        guard !isTranscribingFile, checkFileTranscriptionAvailable() else { return }
        do {
            let model = try selectedModel()
            let dictionary = currentDictionary()
            let name = url.lastPathComponent
            pendingImportError = nil
            pendingImportName = name
            query = ""
            reload()
            runAudioTask("Transcribing \(name)…", success: "Saved \(name) to History.",
                         failure: "Couldn't transcribe \(name).") { history in
                try AudioFileImport.transcribe(url, using: model, dictionary: dictionary, history: history).id
            }
        } catch {
            importStatus = error.localizedDescription
        }
    }

    func dismissFailedImport() {
        pendingImportName = nil
        pendingImportError = nil
        importStatus = ""
    }

    func hasAudio(_ entry: TranscriptRecord) -> Bool {
        !history.audioURLs(for: entry).isEmpty
    }

    func chooseRetranscriptionModel(for entry: TranscriptRecord) {
        guard !isTranscribingFile, let window, checkFileTranscriptionAvailable() else { return }
        let models: [SpeechModel]
        do {
            models = try discoveredModels().filter { $0.compatibility == .compatible }
        } catch {
            importStatus = error.localizedDescription
            return
        }
        guard !models.isEmpty else {
            importStatus = "No supported transcription models are installed."
            return
        }

        let chooser = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 300, height: 26), pullsDown: false)
        for model in models {
            chooser.addItem(withTitle: model.name)
            chooser.lastItem?.representedObject = model
        }

        let alert = NSAlert()
        alert.messageText = "Retranscribe Recording"
        alert.informativeText = "Choose a model. The new transcript replaces this entry’s text after it succeeds."
        alert.accessoryView = chooser
        alert.addButton(withTitle: "Retranscribe")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            if response == .alertFirstButtonReturn, let model = chooser.selectedItem?.representedObject as? SpeechModel {
                self?.retranscribe(entry, using: model)
            }
        }
    }

    func chooseWordTimestampModel(for entry: TranscriptRecord) {
        guard !isTranscribingFile, let window, checkFileTranscriptionAvailable() else { return }
        guard let model = try? selectedModel(), model.supportsWordTimestamps else {
            let alert = NSAlert()
            alert.messageText = "Cohere Transcribe 2 Required"
            alert.informativeText = "Select a compatible Cohere Transcribe 2 model to save word timestamps."
            alert.beginSheetModal(for: window)
            return
        }
        saveWordTimestamps(for: entry, using: model)
    }

    private func availableSources(for entry: TranscriptRecord) -> [URL]? {
        guard !isTranscribingFile, checkFileTranscriptionAvailable() else { return nil }
        let sources = history.audioURLs(for: entry)
        if !sources.isEmpty { return sources }
        importStatus = "No audio file available."
        return nil
    }

    private func saveWordTimestamps(for entry: TranscriptRecord, using model: SpeechModel) {
        guard let sources = availableSources(for: entry) else { return }
        runAudioTask("Saving word timestamps with \(model.name)…", success: "Word timestamps saved.",
                     failure: "Couldn't save word timestamps.") { history in
            let words = try AudioFileImport.wordTimestamps(sources, using: model)
            try history.saveWordTimestamps(words, for: entry)
            return nil
        }
    }

    private func retranscribe(_ entry: TranscriptRecord, using model: SpeechModel) {
        guard let sources = availableSources(for: entry) else { return }
        let dictionary = currentDictionary()
        runAudioTask("Retranscribing with \(model.name)…", success: "Transcript updated.",
                     failure: "Couldn't retranscribe this recording.") { history in
            let text = try AudioFileImport.retranscribe(sources, using: model, dictionary: dictionary)
            try history.replaceTranscript(entry, raw: text.raw, display: text.display, words: text.words, options: text.options)
            return entry.id
        }
    }

    func edit(_ entry: TranscriptRecord) {
        guard !isTranscribingFile, let window else { return }
        let original = entry.content
        let scroll = NSTextView.scrollableTextView()
        scroll.frame = NSRect(x: 0, y: 0, width: 450, height: 150)
        scroll.borderType = .bezelBorder
        guard let editor = scroll.documentView as? NSTextView else { return }
        editor.isRichText = false
        editor.font = .systemFont(ofSize: NSFont.systemFontSize)
        editor.string = original

        let alert = NSAlert()
        alert.messageText = "Edit Transcript"
        alert.informativeText = "Use Save & Add Correction for one word or phrase replacement."
        alert.accessoryView = scroll
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        alert.addButton(withTitle: "Save & Add Correction")
        alert.window.initialFirstResponder = editor

        func present() {
            alert.beginSheetModal(for: window) { response in
                guard response != .alertSecondButtonReturn else { return }
                let edited = editor.string.trimmingCharacters(in: .whitespacesAndNewlines)
                do {
                    guard !edited.isEmpty else { throw TranscriptEditError.empty }
                    guard edited != original else { return }
                    let saveCorrection: (() throws -> Void)?
                    if response == .alertThirdButtonReturn {
                        guard let rule = PersonalDictionary.correction(from: original, to: edited) else {
                            throw TranscriptEditError.correction
                        }
                        saveCorrection = try self.prepareCorrection(rule)
                    } else {
                        saveCorrection = nil
                    }
                    try self.history.editTranscript(entry, display: edited)
                    try saveCorrection?()
                    if saveCorrection == nil { self.onEdit(original, edited, entry.id) }
                    self.reload()
                    self.status = saveCorrection == nil ? "Transcript saved." : "Transcript saved and correction added to the dictionary."
                } catch {
                    alert.informativeText = error.localizedDescription
                    DispatchQueue.main.async { present() }
                }
            }
        }
        present()
    }

    private enum TranscriptEditError: LocalizedError {
        case empty
        case correction

        var errorDescription: String? {
            switch self {
            case .empty: return "Enter some text before saving."
            case .correction: return "Change one short word or phrase to add a dictionary correction, or choose Save."
            }
        }
    }

    func confirmDelete(_ entry: TranscriptRecord) {
        guard !isTranscribingFile, let window else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Delete Transcript and Audio?"
        alert.informativeText = "This permanently deletes the history entry and its audio."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Delete").hasDestructiveAction = true
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .alertSecondButtonReturn, !isTranscribingFile else { return }
            if playingID == entry.id { togglePlayback(entry) }
            do {
                try history.delete(entry)
                status = "History entry deleted."
            } catch {
                status = "Couldn't complete deletion. \(error.localizedDescription)"
            }
            reload()
            reloadInsights()
        }
    }

    func reloadVisibleResults() {
        guard window?.isVisible == true else { return }
        if currentPage == .history { reload() }
        reloadInsights()
    }

    func reload() {
        do {
            records = try history.search(query)
            searchError = nil
        } catch {
            searchError = "Couldn't search history. \(error.localizedDescription)"
        }
    }

    func reloadInsights() {
        guard window?.isVisible == true,
              currentPage == .insights else { return }
        do {
            insightSessions = try history.insightSessions()
            insightsError = nil
        } catch {
            insightsError = "Couldn't load insights. \(error.localizedDescription)"
        }
    }

    func copy(_ transcript: String, recordID: Int64) {
        copyFeedback?.cancel()
        copiedRecordID = nil
        NSPasteboard.general.clearContents()
        if NSPasteboard.general.setString(transcript, forType: .string) {
            if !isTranscribingFile && pendingImportName == nil { importStatus = "" }
            status = "Transcript copied"
            copiedRecordID = recordID
            let reset = DispatchWorkItem { [weak self] in self?.copiedRecordID = nil }
            copyFeedback = reset
            DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: reset)
        } else {
            status = "Couldn't copy the transcript"
        }
    }

    func toggleWordTimestampDetails(for id: Int64) {
        if expandedTimestampEntries.remove(id) == nil {
            expandedTimestampEntries.insert(id)
        }
    }

    func togglePlayback(_ record: TranscriptRecord, from timestamp: TimeInterval? = nil) {
        let wasPlaying = playingID == record.id && timestamp == nil
        player?.stop()
        player = nil
        playingID = nil
        playbackQueue = []
        if wasPlaying {
            status = "Playback stopped"
            return
        }
        playbackQueue = history.audioURLs(for: record)[...]
        guard !playbackQueue.isEmpty else {
            status = "No audio file available"
            return
        }
        playingID = record.id
        playNextAudio(from: timestamp ?? 0)
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        guard player === self.player else { return }
        playNextAudio()
    }

    private func playNextAudio(from timestamp: TimeInterval = 0) {
        var remaining = timestamp
        while let url = playbackQueue.popFirst() {
            guard let candidate = try? AVAudioPlayer(contentsOf: url) else { continue }
            if remaining >= candidate.duration {
                remaining -= candidate.duration
                continue
            }
            candidate.currentTime = remaining
            candidate.delegate = self
            if candidate.play() {
                player = candidate
                status = "Playing audio"
                return
            }
        }
        status = player == nil ? "Couldn't play the audio" : "Playback finished"
        player = nil
        playingID = nil
    }
}

private struct VoiceWindowTabs: View {
    @ObservedObject var controller: TranscriptHistoryWindowController

    var body: some View {
        VStack(spacing: 0) {
            Group {
                HStack(spacing: 2) {
                    ForEach(TranscriptHistoryWindowController.Page.allCases, id: \.self) { page in
                        let selected = controller.currentPage == page
                        Button { controller.select(page: page) } label: {
                            ParticleLettering(page.rawValue, size: 13, intensity: selected ? 1 : 0.74)
                        }
                        .buttonStyle(ParticleButtonStyle(selected: selected))
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            VoiceDivider()
        }
    }
}

private struct HistoryPage: View {
    @ObservedObject var controller: TranscriptHistoryWindowController

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                searchField
                let count = controller.records.count
                VoiceTitle(count == 1 ? "1 recording" : "\(count) recordings", secondary: true)
                Button { controller.chooseAudioFile() } label: { VoiceButtonLabel(title: "Transcribe File…", icon: nil) }
                    .voiceButtonAppearance()
                    .disabled(controller.isTranscribingFile)
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 12)
            VoiceDivider()
            if let name = controller.pendingImportName {
                pendingImport(name)
            }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 12) {
                        if let error = controller.searchError {
                            Text(error).foregroundStyle(.secondary)
                        } else if controller.records.isEmpty {
                            Text(controller.query.isEmpty ? "No recordings yet." : "No recordings match your search.")
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach(controller.records) { record in
                                entry(record).id(record.id)
                            }
                        }
                    }
                    .frame(maxWidth: 760)
                    .padding(.horizontal, 22)
                    .padding(.vertical, 14)
                    .frame(maxWidth: .infinity)
                }
                .clipped()
                .onChange(of: controller.importedRecordID) {
                    if let id = controller.importedRecordID { proxy.scrollTo(id, anchor: .top) }
                }
            }
            if !controller.importStatus.isEmpty && controller.pendingImportName == nil {
                VoiceDivider()
                HStack {
                    if controller.isTranscribingFile {
                        ProgressView().controlSize(.small).accessibilityLabel("Transcribing audio")
                    }
                    Text(controller.importStatus).textSelection(.enabled)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 22)
                .padding(.vertical, 7)
            }
            else if !controller.status.isEmpty && controller.pendingImportName == nil {
                VoiceDivider()
                Text(controller.status)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 22)
                    .padding(.vertical, 7)
            }
        }
    }

    private func pendingImport(_ name: String) -> some View {
        HStack(spacing: 12) {
            if controller.pendingImportError == nil {
                ProgressView().controlSize(.small)
            } else {
                Image(systemName: "exclamationmark.circle")
                    .foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(name).font(.headline).lineLimit(1)
                Text(controller.pendingImportError ?? "Transcribing…")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            Spacer()
            if controller.pendingImportError != nil {
                Button("Dismiss") { controller.dismissFailedImport() }
            }
        }
        .padding(14)
        .frame(maxWidth: 760, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
        .overlay { VoiceCardEdge() }
        .padding(.horizontal, 22)
        .padding(.top, 14)
        .frame(maxWidth: .infinity)
    }

    private var searchField: some View {
        let query = Binding(get: { controller.query }, set: { controller.query = $0; controller.reload() })
        return Group {
            HStack(spacing: 5) {
                ParticleIcon(name: "magnifyingglass")
                TextField("Search transcripts", text: query, prompt: Text(""))
                    .textFieldStyle(.plain)
                    .accessibilityLabel("Search transcripts")
                    .overlay(alignment: .leading) {
                        if controller.query.isEmpty {
                            ParticleLettering("Search transcripts", size: 12, intensity: 0.72)
                                .allowsHitTesting(false).accessibilityHidden(true)
                        }
                    }
            }
            .modifier(ParticleControl())
        }
    }

    private func action(_ title: String, icon: String, help: String, disabled: Bool,
                        perform: @escaping () -> Void) -> some View {
        Button(action: perform) { VoiceButtonLabel(title: title, icon: icon, iconOnly: true) }
            .voiceButtonAppearance()
            .help(help)
            .disabled(disabled)
    }

    private func entry(_ record: TranscriptRecord) -> some View {
        let transcript = record.content
        let isPlaying = controller.playingID == record.id
        let busy = controller.isTranscribingFile
        let canPlay = controller.hasAudio(record)
        let unavailable = busy || !canPlay
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                VoiceTitle(record.dateRaw.formatted(.dateTime.year().month().day().hour().minute()
                    .locale(Locale(identifier: "en_US"))), size: 13, secondary: true)
                Spacer()
                let copied = controller.copiedRecordID == record.id
                Button {
                    controller.copy(transcript, recordID: record.id)
                } label: {
                    VoiceButtonLabel(title: copied ? "Copied" : "Copy",
                                     icon: copied ? "checkmark" : "document.on.document", iconOnly: true)
                }
                .voiceButtonAppearance()
                .help(copied ? "Copied" : "Copy transcript")
                .disabled(transcript.isEmpty)
                action("Edit Transcript", icon: "pencil", help: "Edit transcript", disabled: transcript.isEmpty || busy) {
                    controller.edit(record)
                }
                action("Retranscribe", icon: "arrow.clockwise", help: "Retranscribe with a model of your choice", disabled: unavailable) {
                    controller.chooseRetranscriptionModel(for: record)
                }
                action("Save Word Timestamps", icon: "clock", help: "Save word timestamps for this recording", disabled: unavailable) {
                    controller.chooseWordTimestampModel(for: record)
                }
                action("Delete Transcript and Audio", icon: "trash", help: "Delete transcript and audio", disabled: busy) {
                    controller.confirmDelete(record)
                }
            }
            Group {
                if !transcript.isEmpty {
                    Text(transcript)
                        .foregroundStyle(.primary)
                        .lineSpacing(3)
                } else {
                    Text(verbatim: "No transcript available.")
                        .foregroundStyle(Color.secondary)
                }
            }
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            if let failure = record.failure, !failure.isEmpty {
                Text(failure)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button {
                controller.togglePlayback(record)
            } label: {
                VoiceButtonLabel(title: isPlaying ? "Stop" : "Play Audio", icon: isPlaying ? "stop.fill" : "play.fill")
            }
            .voiceButtonAppearance()
            if !record.words.isEmpty || canPlay {
                HistoryWordTimestamps(record: record, controller: controller, canPlay: canPlay)
            }
        }
        .padding(14)
        .background(Color(nsColor: .controlBackgroundColor),
                    in: RoundedRectangle(cornerRadius: 12))
        .overlay { VoiceCardEdge() }
    }
}

private struct HistoryWordTimestamps: View {
    let record: TranscriptRecord
    @ObservedObject var controller: TranscriptHistoryWindowController
    let canPlay: Bool

    var body: some View {
        let isExpanded = controller.expandedTimestampEntries.contains(record.id)
        VStack(alignment: .leading, spacing: 6) {
            Button {
                controller.toggleWordTimestampDetails(for: record.id)
            } label: {
                Label("Word Timestamps", systemImage: isExpanded ? "chevron.down" : "chevron.right")
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
            if isExpanded {
                if record.words.isEmpty {
                    Text("No word timestamps were saved for this recording.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(record.words.indices, id: \.self) { index in
                            let word = record.words[index]
                            Button {
                                controller.togglePlayback(record, from: word.start)
                            } label: {
                                HStack {
                                    Text(Self.timestamp(word.start)).monospacedDigit()
                                    Text(word.text)
                                }
                            }
                            .buttonStyle(.plain)
                            .disabled(!canPlay)
                            .help("Play from this timestamp")
                        }
                    }
                }
            }
        }
    }

    private static func timestamp(_ seconds: TimeInterval) -> String {
        let milliseconds = Int(seconds * 1000)
        return String(format: "%02d:%02d.%03d", milliseconds / 60_000,
                      milliseconds / 1000 % 60, milliseconds % 1000)
    }

}


private typealias ViewState<Value> = SwiftUI.State<Value>

struct InsightsPage: View {
    @ObservedObject var controller: TranscriptHistoryWindowController
    @ViewState private var englishWPM = Settings.standard.integer("voice.insights.englishWPM") ?? 52
    @ViewState private var japaneseCPM = Settings.standard.integer("voice.insights.japaneseCPM") ?? 120
    @ViewState private var showingTypingSpeeds = false
    @ViewState private var sourceFilter = "all"

    var body: some View {
        let sessions = controller.insightSessions.filter { sourceFilter == "all" || $0.source == sourceFilter }
        let summary = InsightSummary(
            sessions: sessions,
            englishWPM: englishWPM,
            japaneseCPM: japaneseCPM
        )

        ScrollView {
            VStack(alignment: .leading, spacing: 19) {
                HStack(alignment: .center, spacing: 10) {
                    VoiceTitle("Insights", size: 23)
                    VoiceTitle("All time", secondary: true)
                    Spacer()
                    HStack(spacing: 2) {
                        ForEach(["All", "Mac", "iPhone", "Imported"], id: \.self) { option in
                            let selected = sourceFilter == option.lowercased()
                            Button { sourceFilter = option.lowercased() } label: {
                                ParticleLettering(option, size: 12)
                            }
                            .buttonStyle(ParticleButtonStyle(selected: selected))
                            .accessibilityLabel(option)
                            .accessibilityAddTraits(selected ? .isSelected : [])
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        VoiceTitle("Overview", size: 15)
                        Spacer()
                        Button { showingTypingSpeeds.toggle() } label: {
                            VoiceButtonLabel(title: "Typing speeds", icon: nil)
                        }
                            .buttonStyle(.link)
                            .popover(isPresented: $showingTypingSpeeds, arrowEdge: .top) {
                                typingSpeedPopover
                            }
                    }

                    if let error = controller.insightsError {
                        errorCard(error)
                    } else if sessions.isEmpty {
                        emptyCard("No completed recordings yet.")
                    } else {
                        ViewThatFits(in: .horizontal) {
                            overviewGrid(summary, columnCount: 3)
                                .frame(minWidth: 660)
                            overviewGrid(summary, columnCount: 2)
                        }
                    }
                }

                ActivitySection(sessions: sessions)
                ModelUsageSection(usage: summary.modelUsage)
            }
            .padding(.horizontal, 24)
            .padding(.top, 22)
            .padding(.bottom, 16)
            .frame(maxWidth: 895, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
    }

    private func speedField(_ title: String, _ speed: Binding<Int>, key: String, label: String) -> some View {
        HStack {
            Text(title)
            Spacer()
            TextField("", value: Binding(get: { speed.wrappedValue }, set: { value in
                let bounded = min(9999, max(1, value))
                if Settings.standard.set(bounded, forKey: key) { speed.wrappedValue = bounded }
            }), format: .number)
                .frame(width: 65)
                .multilineTextAlignment(.trailing)
                .monospacedDigit()
                .accessibilityLabel(label)
        }
    }

    private var typingSpeedPopover: some View {
        VStack(alignment: .leading, spacing: 11) {
            speedField("English (WPM)", $englishWPM, key: "voice.insights.englishWPM",
                       label: "English typing speed in words per minute")
            speedField("Japanese (CPM)", $japaneseCPM, key: "voice.insights.japaneseCPM",
                       label: "Japanese typing speed in characters per minute")
            Text("Time saved estimates typing time minus Mac dictation time. iPhone and imported recordings are excluded.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text("English counts Latin-script words, including contractions. Japanese counts kana and kanji, excluding punctuation. Mixed-language dictations are excluded from average speaking speed.")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .frame(width: 290)
    }

    @ViewBuilder
    private func overviewGrid(_ summary: InsightSummary, columnCount: Int) -> some View {
        VStack(spacing: 0) {
            ForEach(0..<(6 / columnCount), id: \.self) { row in
                if row > 0 { ParticleDivider() }
                HStack(spacing: 0) {
                    ForEach(0..<columnCount, id: \.self) { column in
                        if column > 0 { ParticleDivider(vertical: true) }
                        overviewCard(row * columnCount + column, summary: summary)
                    }
                }
                .frame(height: 88)
            }
        }
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay { ParticleCardEdge() }
    }

    @ViewBuilder
    private func overviewCard(_ index: Int, summary: InsightSummary) -> some View {
        switch index {
        case 0:
            metricCard("Total transcribed text") {
                HStack(alignment: .top, spacing: 14) {
                    pairedValue(numberText(summary.englishWords), label: "English words")
                    pairedValue(numberText(summary.japaneseCharacters), label: "Japanese characters")
                }
            }

        case 1:
            metricCard("Estimated time saved") {
                value(summary.savedSeconds.map(roundedMinutes) ?? "Unavailable")
                if let ratio = summary.typingToDictationRatio {
                    VoiceTitle(ratio >= 1 ? String(format: "%.1f× typing speed", ratio) : "Typing takes less time", size: 11, secondary: true)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

        case 2:
            metricCard("Total speaking time") {
                value(summary.totalDurationSeconds.map(roundedMinutes) ?? "Unavailable")
                VoiceTitle("\(numberText(summary.durationSessionCount)) of \(numberText(summary.sessionCount)) measured", size: 11, secondary: true)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

        case 3:
            metricCard("Average speaking speed") {
                HStack(alignment: .top, spacing: 14) {
                    pairedValue(summary.englishWPM.map(numberText) ?? "Unavailable", label: "English WPM")
                    pairedValue(summary.japaneseCPM.map(numberText) ?? "Unavailable", label: "Japanese CPM")
                }
            }

        case 4:
            metricCard("Average transcription latency") {
                value(summary.averageLatencySeconds.map { String(format: "%.2f s", $0) } ?? "Unavailable")
                VoiceTitle(summary.latencySessionCount == 0 ? "No latency measurements yet" : "Measured from recording end or file import", size: 11, secondary: true)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

        default:
            metricCard("Longest recording") {
                if let longest = summary.longestSession, let duration = validDuration(longest.duration) {
                    value(preciseDuration(duration))
                    VoiceTitle(dateText(longest.date, style: .medium), size: 11, secondary: true)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    value("Unavailable")
                }
            }
        }
    }

    private func metricCard<Content: View>(
        _ title: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            VoiceTitle(title, secondary: true)
            content()
        }
        .frame(height: 66, alignment: .topLeading)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .background(Color.clear)
    }

    private func pairedValue(_ text: String, label: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            value(text)
            VoiceTitle(label, size: 11, secondary: true)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func value(_ text: String) -> some View {
        ViewThatFits(in: .horizontal) {
            ParticleLettering(text, size: 24)
            ParticleLettering(text, size: 20)
            ParticleLettering(text, size: 17)
        }
        .id(text)
    }

    private func emptyCard(_ message: String) -> some View {
        Text(message)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
    }

    private func errorCard(_ message: String) -> some View {
        HStack {
            Text(message).foregroundStyle(.secondary)
            Spacer()
            Button("Retry") { controller.reloadInsights() }
        }
        .padding(14)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
    }
}

private final class ActivityHover: ObservableObject {
    @Published private(set) var date: Date?

    func update(_ next: Date?) {
        if date != next { date = next }
    }
}

private struct ActivityPointer: NSViewRepresentable {
    let dates: [Date]
    let cellWidth: CGFloat
    let onDate: (Date?) -> Void

    func makeNSView(context: Context) -> Tracker { Tracker() }

    func updateNSView(_ view: Tracker, context: Context) {
        view.dates = dates
        view.cellWidth = cellWidth
        view.onDate = onDate
    }

    final class Tracker: NSView {
        var dates: [Date] = []
        var cellWidth: CGFloat = 0
        var onDate: ((Date?) -> Void)?
        private var tracking: NSTrackingArea?

        override var isFlipped: Bool { true }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            guard tracking == nil else { return }
            let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved,
                                                            .activeInKeyWindow, .inVisibleRect],
                                      owner: self, userInfo: nil)
            addTrackingArea(area)
            tracking = area
        }

        override func mouseMoved(with event: NSEvent) {
            let point = convert(event.locationInWindow, from: nil)
            onDate?(date(at: point))
        }

        override func mouseExited(with event: NSEvent) { onDate?(nil) }

        func date(at point: NSPoint) -> Date? {
            let x = point.x - 30
            let y = point.y
            guard cellWidth > 0, x >= 0, y >= 0, visibleRect.contains(point) else { return nil }
            let column = Int(x / (cellWidth + 3))
            let row = Int(y / 15)
            guard column < 26, row < 7,
                  x.truncatingRemainder(dividingBy: cellWidth + 3) < cellWidth,
                  y.truncatingRemainder(dividingBy: 15) < 12 else { return nil }
            let index = column * 7 + row
            return dates.indices.contains(index) ? dates[index] : nil
        }
    }
}

private struct ActivityDetail: View {
    @ObservedObject var hover: ActivityHover
    let selectedDate: Date?
    let focusedDate: Date?
    let details: [Date: String]

    var body: some View {
        let date = selectedDate ?? hover.date ?? focusedDate
        Text(date.flatMap { details[$0] } ?? "Hover over, focus, or select a day to see its exact date and usage.")
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(2)
            .frame(height: 30, alignment: .topLeading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityAddTraits(.updatesFrequently)
    }
}

private struct ActivitySection: View {
    private struct Snapshot {
        var days: [ActivityDay] = []
        var dates: [Date] = []
        var details: [Date: String] = [:]
        var months: [String] = []
        var currentStreak = 0
        var longestStreak = 0
        var peakDay: ActivityDay?
    }

    let sessions: [InsightSession]
    @ViewState private var language: ActivityLanguage = .english
    @ViewState private var activity = Snapshot()
    @ViewState private var hover = ActivityHover()
    @ViewState private var pinnedDate: Date?
    @ViewState private var isVisible = false
    @FocusState private var focusedDate: Date?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                VoiceTitle("Activity", size: 15)
                VoiceTitle("Last 26 weeks", size: 11, secondary: true)
                Spacer()
                HStack(spacing: 2) {
                    ForEach(ActivityLanguage.allCases) { option in
                        Button { language = option } label: { ParticleLettering(option.title, size: 12) }
                            .buttonStyle(ParticleButtonStyle(selected: language == option))
                            .accessibilityAddTraits(language == option ? .isSelected : [])
                    }
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                GeometryReader { geometry in
                    chart(width: geometry.size.width)
                }
                .frame(height: 120)
                .background(ActivityKeyMonitor(dates: activity.dates, focusedDate: focusedDate, isActive: isVisible) { date in
                    focusedDate = date
                })

                HStack(spacing: 4) {
                    VoiceTitle("Less", size: 10, secondary: true)
                    heatLegend
                    VoiceTitle("More", size: 10, secondary: true)
                }
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .trailing)

                ActivityDetail(hover: hover, selectedDate: pinnedDate, focusedDate: focusedDate, details: activity.details)

                VoiceDivider()
                HStack(alignment: .top, spacing: 10) {
                    streakValue("Current streak", value: "\(activity.currentStreak) \(activity.currentStreak == 1 ? "day" : "days")")
                    streakValue("Longest streak", value: "\(activity.longestStreak) \(activity.longestStreak == 1 ? "day" : "days")")
                    if let peakDay = activity.peakDay {
                        streakValue("Highest daily usage", value: numberText(peakDay.textCount) + " " + language.unit,
                                    note: dateText(peakDay.date, style: .short))
                    } else {
                        streakValue("Highest daily usage", value: "No activity yet")
                    }
                }
            }
            .padding(13)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
            .overlay { VoiceCardEdge() }
        }
        .onChange(of: language) {
            refreshActivity()
            pinnedDate = nil
            hover.update(nil)
            focusedDate = nil
        }
        .onChange(of: sessions) { refreshActivity() }
        .onAppear {
            refreshActivity()
            isVisible = true
        }
        .onDisappear {
            isVisible = false
            hover.update(nil)
            focusedDate = nil
        }
    }

    private func refreshActivity() {
        let days = activityDays(sessions: sessions, language: language)
        activity = Snapshot(
            days: days,
            dates: days.map(\.date),
            details: Dictionary(uniqueKeysWithValues: days.map { ($0.date, $0.detail(language: language)) }),
            months: (0..<26).map { monthLabel(forWeek: $0, days: days) },
            currentStreak: streak(days: days, includeYesterday: true),
            longestStreak: streak(days: days, includeYesterday: false, findLongest: true),
            peakDay: days.max(by: { $0.textCount < $1.textCount }).flatMap { $0.textCount > 0 ? $0 : nil }
        )
    }

    private func chart(width: CGFloat) -> some View {
        let cellWidth = (width - 105) / 26
        return VStack(alignment: .leading, spacing: 3) {
            monthRow(cellWidth: cellWidth)
            VStack(alignment: .leading, spacing: 3) {
                ForEach(0..<7, id: \.self) { row in
                    weekdayRow(row, days: activity.days, cellWidth: cellWidth)
                }
            }
            .overlay {
                ActivityPointer(dates: activity.dates, cellWidth: cellWidth, onDate: hover.update)
            }
        }
        .frame(width: width, alignment: .leading)
        .padding(.vertical, 2)
    }

    private func monthRow(cellWidth: CGFloat) -> some View {
        HStack(spacing: 3) {
            Text("").frame(width: 27, alignment: .leading)
            ForEach(0..<26, id: \.self) { week in
                let label = activity.months.indices.contains(week) ? activity.months[week] : ""
                Text(label)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: true, vertical: false)
                    .frame(width: cellWidth, alignment: .leading)
            }
        }
        .frame(height: 15, alignment: .leading)
        .accessibilityHidden(true)
    }

    private func weekdayRow(_ row: Int, days: [ActivityDay], cellWidth: CGFloat) -> some View {
        HStack(spacing: 3) {
            Text(["Mon", "", "Wed", "", "Fri", "", ""][row])
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .frame(width: 27, alignment: .leading)
                .accessibilityHidden(true)
            ForEach(0..<26, id: \.self) { week in
                let index = week * 7 + row
                if index < days.count {
                    dayCell(days[index], width: cellWidth)
                } else {
                    Color.clear.frame(width: cellWidth, height: 12)
                        .accessibilityHidden(true)
                }
            }
        }
        .frame(height: 12, alignment: .leading)
    }

    private func dayCell(_ day: ActivityDay, width: CGFloat) -> some View {
        Button {
            pinnedDate = pinnedDate == day.date ? nil : day.date
            hover.update(nil)
        } label: {
            Group {
                let density = min(1, Double(day.textCount) / Double(language.threshold * 4))
                ParticleFill(density: density, seed: day.seed)
            }
                .frame(width: width, height: 12)
                .overlay {
                    if pinnedDate == day.date || focusedDate == day.date {
                        RoundedRectangle(cornerRadius: 2)
                            .strokeBorder(Color.primary.opacity(0.8), lineWidth: 1)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(activity.details[day.date] ?? "")
        .accessibilityAddTraits(pinnedDate == day.date ? .isSelected : [])
        .focused($focusedDate, equals: day.date)
    }

    private func streakValue(_ title: String, value: String, note: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            VoiceTitle(title, size: 11, secondary: true)
            VoiceTitle(value, size: 16)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            if let note {
                VoiceTitle(note, size: 10, secondary: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var heatLegend: some View {
        HStack(spacing: 4) {
            ForEach(0...4, id: \.self) { level in
                Group {
                    ParticleFill(density: Double(level) / 4, seed: level)
                }
                .frame(width: 10, height: 10)
            }
        }
        .accessibilityHidden(true)
    }

    private func monthLabel(forWeek week: Int, days: [ActivityDay]) -> String {
        guard let firstDate = days.first?.date,
              let weekEnd = Calendar.current.date(byAdding: .day, value: week * 7 + 6, to: firstDate) else { return "" }
        let month = Calendar.current.component(.month, from: weekEnd)
        if week > 0,
           let previousEnd = Calendar.current.date(byAdding: .day, value: week * 7 - 1, to: firstDate),
           Calendar.current.component(.month, from: previousEnd) == month {
            return ""
        }
        return dateText(weekEnd, style: .medium, monthOnly: true)
    }

    private func streak(days: [ActivityDay], includeYesterday: Bool, findLongest: Bool = false) -> Int {
        let today = Calendar.current.startOfDay(for: Date())
        let checkedDays = includeYesterday && days.last?.date == today && days.last?.dictationCount == 0
            ? Array(days.dropLast().reversed())
            : Array(days.reversed())
        var current = 0
        var longest = 0
        for day in checkedDays {
            if day.dictationCount == 0 {
                if !findLongest { break }
                current = 0
            } else {
                current += 1
                longest = max(longest, current)
            }
        }
        return findLongest ? longest : current
    }
}

private struct ModelUsageSection: View {
    let usage: [InsightModelUsage]

    @ViewBuilder
    private func modelColor(_ model: InsightModelUsage, total: Int, legend: Bool) -> some View {
        let density = 0.26 + 0.72 * Double(model.count) / Double(max(1, total))
        let fill = ParticleFill(density: density, seed: model.count)
        if legend { fill.clipShape(Circle()) } else { fill }
    }

    var body: some View {
        let totalSessions = usage.reduce(0) { $0 + $1.count }
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                VoiceTitle("Model usage", size: 15)
                Spacer()
                VoiceTitle("Share of tracked transcriptions", secondary: true)
            }
            VStack(alignment: .leading, spacing: 9) {
                if usage.isEmpty {
                    Text("Model usage will appear after your first tracked transcription.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    GeometryReader { geometry in
                        HStack(spacing: 2) {
                            ForEach(usage) { model in
                                modelColor(model, total: totalSessions, legend: false)
                                    .frame(width: max(2, (geometry.size.width - CGFloat(max(0, usage.count - 1) * 2)) * CGFloat(model.count) / CGFloat(max(1, totalSessions))), height: 9)
                            }
                        }
                    }
                    .frame(height: 9)
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 215))], alignment: .leading, spacing: 7) {
                        ForEach(usage) { model in
                            HStack(spacing: 6) {
                                modelColor(model, total: totalSessions, legend: true)
                                    .frame(width: 8, height: 8)
                                VoiceTitle(model.name, size: 12)
                                    .lineLimit(2)
                                    .help(model.name)
                                Spacer(minLength: 4)
                                VoiceTitle("\(model.shareTenths / 10).\(model.shareTenths % 10)%", size: 12)
                                    .monospacedDigit()
                            }
                            .font(.system(size: 12))
                        }
                    }
                }
            }
            .padding(13)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
            .overlay { VoiceCardEdge() }
        }
    }
}

private struct InsightSummary {
    let sessionCount: Int
    let englishWords: Int
    let japaneseCharacters: Int
    let totalDurationSeconds: Double?
    let durationSessionCount: Int
    let savedSeconds: Double?
    let typingToDictationRatio: Double?
    let averageLatencySeconds: Double?
    let latencySessionCount: Int
    let englishWPM: Int?
    let japaneseCPM: Int?
    let longestSession: InsightSession?
    let modelUsage: [InsightModelUsage]

    init(sessions: [InsightSession], englishWPM: Int, japaneseCPM: Int) {
        sessionCount = sessions.count
        self.englishWords = sessions.reduce(0) { $0 + $1.englishWords }
        self.japaneseCharacters = sessions.reduce(0) { $0 + $1.japaneseCharacters }

        let durationSamples = sessions.compactMap { session -> (InsightSession, Double)? in
            guard let seconds = validDuration(session.duration) else { return nil }
            return (session, seconds)
        }
        durationSessionCount = durationSamples.count
        totalDurationSeconds = durationSamples.isEmpty ? nil : durationSamples.reduce(0) { $0 + $1.1 }
        longestSession = durationSamples.max(by: { $0.1 < $1.1 })?.0

        let dictationSamples = durationSamples.filter { $0.0.source == "mac" }
        let dictationDuration = dictationSamples.reduce(0.0) { $0 + $1.1 }
        if dictationDuration > 0 {
            let typingSeconds = dictationSamples.reduce(0.0) { total, sample in
                let session = sample.0
                return total
                    + Double(session.englishWords) * 60 / Double(max(1, englishWPM))
                    + Double(session.japaneseCharacters) * 60 / Double(max(1, japaneseCPM))
            }
            savedSeconds = max(0, typingSeconds - dictationDuration)
            typingToDictationRatio = typingSeconds / dictationDuration
        } else {
            savedSeconds = nil
            typingToDictationRatio = nil
        }

        let latencySamples = sessions.compactMap { session -> Double? in
            guard let latency = session.latency, latency.isFinite, latency >= 0 else { return nil }
            return latency
        }
        latencySessionCount = latencySamples.count
        averageLatencySeconds = latencySamples.isEmpty ? nil : latencySamples.reduce(0, +) / Double(latencySamples.count)

        let english = sessions.filter {
            $0.englishWords > 0 && $0.japaneseCharacters == 0 && validDuration($0.duration) != nil
        }
        let japanese = sessions.filter {
            $0.japaneseCharacters > 0 && $0.englishWords == 0 && validDuration($0.duration) != nil
        }
        self.englishWPM = speakingRate(text: english.reduce(0) { $0 + $1.englishWords }, sessions: english)
        self.japaneseCPM = speakingRate(text: japanese.reduce(0) { $0 + $1.japaneseCharacters }, sessions: japanese)
        modelUsage = InsightModelUsage.make(from: sessions)
    }
}

private struct InsightModelUsage: Identifiable {
    let id: String
    let name: String
    let count: Int
    let shareTenths: Int

    static func make(from sessions: [InsightSession]) -> [InsightModelUsage] {
        let modelIDs = sessions.compactMap(\.modelID).filter { !$0.isEmpty }
        guard !modelIDs.isEmpty else { return [] }
        let counts = Dictionary(grouping: modelIDs, by: { $0 }).mapValues(\.count)
        var shares = counts.map { id, count in
            let exact = Double(count) * 1000 / Double(modelIDs.count)
            return (id: id, name: displayModelName(id), count: count,
                    tenths: Int(exact.rounded(.down)), remainder: exact.truncatingRemainder(dividingBy: 1))
        }
        let unallocated = 1000 - shares.reduce(0) { $0 + $1.tenths }
        let winners = shares.indices.sorted { shares[$0].remainder > shares[$1].remainder }.prefix(unallocated)
        for index in winners { shares[index].tenths += 1 }
        shares.sort {
            if $0.count == $1.count { return $0.id.localizedCaseInsensitiveCompare($1.id) == .orderedAscending }
            return $0.count > $1.count
        }
        return shares.map { item in
            InsightModelUsage(
                id: item.id,
                name: item.name,
                count: item.count,
                shareTenths: item.tenths
            )
        }
    }
}

private enum ActivityLanguage: String, CaseIterable, Identifiable {
    case english
    case japanese

    var id: String { rawValue }
    var title: String { self == .english ? "English" : "Japanese" }
    var unit: String { self == .english ? "words" : "characters" }
    var threshold: Int { self == .english ? 420 : 730 }
}

private struct ActivityDay: Identifiable {
    let date: Date
    let textCount: Int
    let dictationCount: Int
    let durationSeconds: Double?
    let durationSessionCount: Int
    var id: Date { date }
    var seed: Int { Int(date.timeIntervalSinceReferenceDate / 86400) }

    func detail(language: ActivityLanguage) -> String {
        let usage = "\(dateText(date, style: .full)) · \(numberText(textCount)) \(language.unit) · \(dictationCount) \(dictationCount == 1 ? "transcription" : "transcriptions")"
        if dictationCount == 0 { return usage + " · 0s recorded" }
        guard let durationSeconds else { return usage + " · Recording duration unavailable" }
        let coverage = durationSessionCount < dictationCount ? " (\(durationSessionCount) of \(dictationCount) measured)" : ""
        return usage + " · \(preciseDuration(durationSeconds)) recorded" + coverage
    }
}

private func activityDays(sessions: [InsightSession], language: ActivityLanguage) -> [ActivityDay] {
    let calendar = Calendar.current
    let today = calendar.startOfDay(for: Date())
    let sundayBasedWeekday = calendar.component(.weekday, from: today)
    let mondayOffset = (sundayBasedWeekday + 5) % 7
    guard let firstMonday = calendar.date(byAdding: .day, value: -(25 * 7 + mondayOffset), to: today) else { return [] }
    let allDates = (0..<182).compactMap { calendar.date(byAdding: .day, value: $0, to: firstMonday) }
    let byDay = Dictionary(grouping: sessions, by: { calendar.startOfDay(for: $0.date) })
    return allDates.compactMap { date in
        guard date <= today else { return nil }
        let records = byDay[date] ?? []
        let relevant = records.filter { language == .english ? $0.englishWords > 0 : $0.japaneseCharacters > 0 }
        let text = relevant.reduce(0) { total, record in
            total + (language == .english ? record.englishWords : record.japaneseCharacters)
        }
        let durations = relevant.compactMap { validDuration($0.duration) }
        let duration = durations.isEmpty ? nil : durations.reduce(0, +)
        return ActivityDay(date: date, textCount: text, dictationCount: relevant.count,
                           durationSeconds: duration, durationSessionCount: durations.count)
    }
}

private struct ActivityKeyMonitor: NSViewRepresentable {
    let dates: [Date]
    let focusedDate: Date?
    let isActive: Bool
    let moveFocus: (Date) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        view.isHidden = true
        context.coordinator.update(dates: dates, focusedDate: focusedDate, isActive: isActive, moveFocus: moveFocus)
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.update(dates: dates, focusedDate: focusedDate, isActive: isActive, moveFocus: moveFocus)
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.stop()
    }

    final class Coordinator {
        private var dates: [Date] = []
        private var focusedDate: Date?
        private var isActive = false
        private var moveFocus: ((Date) -> Void)?
        private var monitor: Any?

        func update(dates: [Date], focusedDate: Date?, isActive: Bool, moveFocus: @escaping (Date) -> Void) {
            self.dates = dates
            self.focusedDate = focusedDate
            self.isActive = isActive
            self.moveFocus = moveFocus
            if isActive { start() } else { stop() }
        }

        func start() {
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, self.isActive, let focusedDate = self.focusedDate,
                      let current = self.dates.firstIndex(of: focusedDate) else { return event }
                let offset: Int
                switch event.keyCode {
                case 126: offset = -1
                case 125: offset = 1
                case 123: offset = -7
                case 124: offset = 7
                default: return event
                }
                let target = current + offset
                guard self.dates.indices.contains(target) else { return event }
                self.moveFocus?(self.dates[target])
                return nil
            }
        }

        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }
    }
}

private func speakingRate(text: Int, sessions: [InsightSession]) -> Int? {
    let duration = sessions.compactMap { validDuration($0.duration) }.reduce(0, +)
    guard duration > 0, text > 0 else { return nil }
    return Int((Double(text) * 60 / duration).rounded())
}

private func displayModelName(_ modelID: String) -> String {
    let filename = URL(fileURLWithPath: modelID).lastPathComponent
    let stem = filename.lowercased().hasSuffix(".gguf") ? String(filename.dropLast(5)) : filename
    let lowercased = stem.lowercased()
    if lowercased.contains("parakeet-unified") || lowercased.contains("parakeet_unified") {
        if let quantization = stem.split(whereSeparator: { $0 == "-" || $0 == "_" }).last,
           quantization.lowercased().hasPrefix("q") {
            return "Parakeet Unified EN 0.6B (\(quantization.uppercased()))"
        }
        return "Parakeet Unified EN 0.6B"
    }
    if lowercased.contains("whisper") && lowercased.contains("turbo") { return "Whisper Turbo" }
    if lowercased.contains("whisper") && (lowercased.contains("large-v3") || lowercased.contains("large_v3")) { return "Whisper Large v3" }
    return stem
        .replacingOccurrences(of: "_", with: " ")
        .replacingOccurrences(of: "-", with: " ")
        .split(whereSeparator: \.isWhitespace)
        .map { $0.localizedCapitalized }
        .joined(separator: " ")
}

private func numberText(_ value: Int) -> String {
    let formatter = NumberFormatter()
    formatter.locale = Locale(identifier: "en_US")
    formatter.numberStyle = .decimal
    return formatter.string(from: NSNumber(value: value)) ?? String(value)
}

private func dateText(_ date: Date, style: DateFormatter.Style, monthOnly: Bool = false) -> String {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US")
    formatter.calendar = .current
    formatter.timeZone = .current
    formatter.dateStyle = monthOnly ? .none : style
    formatter.timeStyle = .none
    if monthOnly { formatter.dateFormat = "MMM" }
    return formatter.string(from: date)
}

private func preciseDuration(_ seconds: Double) -> String {
    let value = max(0, Int(seconds.rounded()))
    let parts = [(value / 3600, "h"), ((value / 60) % 60, "m"), (value % 60, "s")]
        .filter { $0.0 > 0 }
        .map { "\($0.0)\($0.1)" }
    return parts.isEmpty ? "0s" : parts.joined(separator: " ")
}

private func roundedMinutes(_ seconds: Double) -> String {
    let rounded = seconds >= 60 ? Double(Int((seconds / 60).rounded()) * 60) : seconds
    return preciseDuration(rounded)
}

import AVFoundation
import AppKit
import AudioToolbox
import Combine
import CoreAudio
import CoreText
import Foundation
import IOKit.hidsystem
import SQLite3
import ServiceManagement
import SwiftUI
import Synchronization
import Transcribe
import UniformTypeIdentifiers


private enum CaptureError: LocalizedError {
    case noInput, noAudio, interrupted, silent, noTranscript, clipboard, closed, cancelled

    var errorDescription: String? {
        switch self {
        case .noInput: return "No microphone input is available."
        case .noAudio: return "No microphone audio was received."
        case .interrupted: return "Microphone input stopped."
        case .silent: return "The recording was silent."
        case .noTranscript: return "No text was recognized."
        case .clipboard: return "Could not copy the text to the clipboard."
        case .cancelled: return "Recording cancelled before transcription."
        case .closed: return "Voice closed before transcription finished."
        }
    }
}

// The file tap batches about 100 ms. Read the same input in native blocks for the UI.
private final class LiveMeter {
    private let pending = Atomic<UInt32>(0)
    private(set) var hasReceivedSamples = false

    func attach(to engine: AVAudioEngine, format: AVAudioFormat) {
        let node = AVAudioSinkNode { [self] _, _, input in
            let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
            var power: Float = 0
            var count = 0
            for buffer in list {
                guard let data = buffer.mData else { continue }
                let samples = data.assumingMemoryBound(to: Float.self)
                let n = Int(buffer.mDataByteSize) / MemoryLayout<Float>.size
                for i in 0..<n { power += samples[i] * samples[i] }
                count += n
            }
            if count > 0 && power.isFinite {
                // Positive float bits sort in level order. Reserve zero for "no new samples".
                let bits = max(1, sqrt(power / Float(count)).bitPattern)
                pending.max(bits, ordering: .relaxed)
            }
            return noErr
        }
        engine.attach(node)
        engine.connect(engine.inputNode, to: node, format: format)
    }

    func read() -> Float? {
        let bits = pending.exchange(0, ordering: .relaxed)
        guard bits != 0 else { return nil }
        hasReceivedSamples = true
        return Float(bitPattern: bits)
    }
}

private final class Recording {
    private static let inputTimeout: TimeInterval = 3

    let url: URL
    let startedAt = Date()
    let engine = AVAudioEngine()
    let transcriber: OrderedSegmentTranscriber
    let modelID: String
    let options: TranscriptionOptions
    private let sampleRate: Double
    private(set) var duration: TimeInterval = 0
    private let meter = LiveMeter()
    private let sink: RecordingInputSink

    init(recognizerCache: RecordingRecognizerCache) throws {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("voice-\(UUID().uuidString).wav")
        try RecordingMicrophone.apply(to: engine)
        let node = engine.inputNode
        let format = node.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0, format.commonFormat == .pcmFormatFloat32 else {
            throw CaptureError.noInput
        }
        let selectedID = selectedModelID()
        modelID = URL(fileURLWithPath: selectedID).lastPathComponent
        sampleRate = format.sampleRate
        let options = TranscriptionOptions(model: try? selectedModel(id: selectedID))
        self.options = options
        let transcriber = OrderedSegmentTranscriber {
            try recognizerCache.acquire(model: selectedModel(id: selectedID), options: options)
        }
        self.transcriber = transcriber
        sink = try RecordingInputSink(outputURL: url, format: format) { segment, offset in
            transcriber.submit(segment, at: offset)
        }
        meter.attach(to: engine, format: format)
        node.installTap(onBus: 0, bufferSize: 1024, format: nil) { [weak self] buffer, _ in
            self?.sink.append(buffer)
        }
        do {
            try engine.start()
        } catch {
            node.removeTap(onBus: 0)
            sink.discardPendingAudio()
            transcriber.cancel()
            try? FileManager.default.removeItem(at: url)
            throw error
        }
        transcriber.prepare()
    }

    private var lastMeterSample: TimeInterval?

    func status() -> (level: Float, error: Error?)? {
        let live = meter.read()
        guard let status = sink.statusIfAvailable() else { return live.map { ($0, nil) } }
        let stalled = ProcessInfo.processInfo.systemUptime - status.lastBufferAt > Self.inputTimeout
        if let error = status.error { return (0, error) }
        if stalled { return (0, CaptureError.interrupted) }
        if let live { return (live, nil) }
        guard !meter.hasReceivedSamples, lastMeterSample != status.lastBufferAt else { return nil }
        lastMeterSample = status.lastBufferAt
        return (status.level, nil)
    }

    func finish() -> Error? {
        let stoppedAt = ProcessInfo.processInfo.systemUptime
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        let result = sink.finish()
        duration = Double(result.frames) / sampleRate
        if let error = result.captureError { return error }
        if result.frames == 0 { return CaptureError.noAudio }
        if stoppedAt - result.lastBufferAt > Self.inputTimeout { return CaptureError.interrupted }
        if result.peak == 0 { return CaptureError.silent }
        return result.segmentationError
    }
}

private final class VoiceDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private final class SettingsDocument: NSView {
        override var isFlipped: Bool { true }
    }

    private enum State {
        case idle
        case starting(id: UUID, intent: StartIntent, timedOut: Bool)
        case recording(Recording)
        case stopping(id: UUID, recording: Recording, purpose: StopPurpose)
        case recognizing(audio: URL, startedAt: Date, transcriber: OrderedSegmentTranscriber)
        case saving
    }

    private enum StartIntent: Equatable {
        case recording
        case cancelled
        case quitting
    }

    private enum StopPurpose {
        case transcribe(target: pid_t?, stoppedAt: TimeInterval, saveNote: Bool)
        case failure(Error)
        case cancelled
        case discard
        case terminate
    }

    private static let captureStartTimeout: TimeInterval = 5
    private static let terminationTimeout: TimeInterval = 12

    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let capsule = RecordingCapsule()
    private var state = State.idle
    private static let recordingChordKey = "voice.recordingChord"
    private static let cancelShortcutKey = "voice.cancelShortcut"
    private var shortcut = RecordingShortcut(preference: Settings.standard.string(forKey: VoiceDelegate.recordingChordKey))
    private var cancelShortcut = RecordingShortcut(binding: RecordingShortcutBinding(
        preference: Settings.standard.string(forKey: VoiceDelegate.cancelShortcutKey), fallback: .escape
    ))
    private var noteShortcut = RecordingShortcut(chord: .leftOption)
    private var shortcutIsRecording = false
    private lazy var personalDictionary = (try? PersonalDictionary(
        source: Settings.standard.dictionarySource
    )) ?? PersonalDictionary()
    private let cleanup = EnglishCleanup()
    private let corrections = CorrectionBook()
    private let pasteObserver = PasteObserver()
    private var learning: Bool { Settings.standard.bool(forKey: CorrectionBook.key) }
    private lazy var cleanupButton = NSButton(title: "", target: self, action: #selector(toggleCleanup))
    private var tap: CFMachPort?
    private var tapSuppressesEvents = false
    private var swallowedEscapeDown = false
    private var meter: Timer?
    private let saveQueue = DispatchQueue(label: "local.voice.save-recording", qos: .userInitiated)
    private var captureStartTimeoutWork: DispatchWorkItem?
    private var terminationTimeoutWork: DispatchWorkItem?
    private var terminationRequested = false
    private var terminationReplySent = false
    private let recognizerCache = RecordingRecognizerCache(retention: RecordingModelRetention(
        preference: Settings.standard.string(forKey: RecordingModelRetention.key)
    ))
    private let captureQueue = DispatchQueue(label: "local.voice.capture", qos: .userInitiated)
    private var lastError: String?
    private var history: TranscriptHistory?
    private var retentionTimer: Timer?
    private let retentionQueue = DispatchQueue(label: "local.voice.audio-retention", qos: .utility)
    private var historyWindow: TranscriptHistoryWindowController?
    private var modelMenu: NSMenu?
    private var modelButton: NSButton?
    private var languagePicker: NSPopUpButton?
    private var transcriptStylePicker: NSPopUpButton?
    private var transcriptStyleRow: NSView?
    private var transcriptStyleDivider: NSView?
    private lazy var loginButton = VoiceCheckbox("Open at Login", target: self,
                                            action: #selector(toggleLogin(_:)))
    private var errorButton: NSButton?

    func applicationDidFinishLaunching(_ notification: Notification) {
        configureEditMenu()
        cleanup.changed = { [weak self] in self?.refreshCleanupButton() }
        if !Settings.standard.bool(forKey: EnglishCleanup.disabledKey),
           FileManager.default.fileExists(atPath: EnglishCleanup.archive.path) {
            cleanup.prepare()
        }
        refreshMenu()
        let artwork = Bundle.main.url(forResource: "voice", withExtension: "icns").flatMap(NSImage.init(contentsOf:))
        if let artwork { NSApp.applicationIconImage = artwork }
        if let artwork, let menuIcon = ParticleOrb.menuBarImage(from: artwork) {
            statusItem.button?.image = menuIcon
            statusItem.button?.imagePosition = .imageOnly
        } else {
            statusItem.button?.title = "Voice"
        }
        statusItem.button?.setAccessibilityLabel("Voice")
        expireAudioIfNeeded()
        retentionTimer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in
            self?.expireAudioIfNeeded()
        }
        if !Settings.standard.bool(forKey:"setupComplete") && (try? selectedModel()) == nil {
            openSetup()
        } else if CGPreflightListenEventAccess() {
            _ = connectShortcut()
        }
    }

    private var setupWindow: NSWindow?
    private let setup = VoiceSetup()

    @objc private func openSetup() {
        setup.shortcut = shortcut.binding.title
        setup.refresh()
        setup.didSelect = { [weak self] in
            self?.recognizerCache.invalidate()
            self?.refreshWorkspaceControls()
        }
        setup.finish = { [weak self] in
            guard let self else { return }
            _ = Settings.standard.set(true,forKey:"setupComplete")
            self.setupWindow?.close()
            self.refreshWorkspaceControls()
            self.refreshMenu()
        }
        if setupWindow == nil {
            let host = NSHostingController(rootView:SetupView(setup:setup))
            host.sizingOptions = [.preferredContentSize, .intrinsicContentSize]
            let window = NSWindow(contentViewController:host)
            window.styleMask = [.titled,.closable,.fullSizeContentView]
            window.appearance = NSAppearance(named: .darkAqua)
            window.title = "Voice"
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.isReleasedWhenClosed = false
            window.center()
            setupWindow = window
        }
        NSApp.activate(ignoringOtherApps:true)
        setupWindow?.makeKeyAndOrderFront(nil)
    }

    @objc private func chooseNotesFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Save Notes Here"
        if panel.runModal() == .OK, let path = panel.url?.path {
            _ = Settings.standard.set(path,forKey:"notesFolder")
        }
    }

    private func learn(_ original: String, _ edited: String, _ id: Int64) {
        guard learning else { return }
        corrections.observe(original, edited, entry: id)
    }

    @objc private func toggleLearning(_ sender: NSButton) {
        let enable = sender.state == .on
        if enable {
            let alert = NSAlert()
            alert.messageText = "Learn from spelling corrections?"
            alert.informativeText = """
            Voice compares History edits and checks the focused text field for up to 45 seconds after pasting into an empty field. This uses Accessibility in supported apps.

            Voice saves short word pairs and record IDs locally. Matching edits in two separate recordings become automatic. Turning this off stops learning and applying fixes. Review lets you forget them.
            """
            alert.addButton(withTitle: "Enable Learning")
            alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
            guard alert.runModal() == .alertFirstButtonReturn else { sender.state = .off; return }
        }
        if !Settings.standard.set(enable, forKey: CorrectionBook.key) { sender.state = learning ? .on : .off }
        if !learning { pasteObserver.stop() }
    }

    @objc private func reviewCorrections() {
        guard let window = historyWindow?.window else { return }
        let panel = NSPanel(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        panel.contentViewController = NSHostingController(rootView: CorrectionReview(book: corrections) { [weak panel] in
            if let panel { panel.sheetParent?.endSheet(panel) }
        })
        window.beginSheet(panel)
    }

    private func refreshCleanupButton() {
        cleanupButton.isEnabled = !cleanup.busy
        if cleanup.busy { cleanupButton.title = "Preparing…" }
        else if cleanup.ready { cleanupButton.title = "On · Turn Off" }
        else if cleanup.error != nil { cleanupButton.title = "Retry Download…" }
        else if FileManager.default.fileExists(atPath: EnglishCleanup.archive.path) { cleanupButton.title = "Turn On" }
        else { cleanupButton.title = "Download 30 MB…" }
        cleanupButton.toolTip = cleanup.error ?? "Remove likely fillers and repeated starts from English dictation on this Mac."
        cleanupButton.sizeToFit()
    }

    @objc private func toggleCleanup() {
        if cleanup.ready { cleanup.disable(); return }
        let download = cleanup.error != nil || !FileManager.default.fileExists(atPath: EnglishCleanup.archive.path)
        if download {
            let alert = NSAlert()
            alert.messageText = "Download English cleanup?"
            alert.informativeText = [cleanup.error,
                "Download Hex Cleanup Tagger (30 MB) from GitHub. Voice removes likely fillers and repeated starts on this Mac. History retains the raw transcript."].compactMap { $0 }.joined(separator: "\n\n")
            alert.addButton(withTitle: "Download")
            alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        cleanup.prepare(download: download)
    }

    @objc private func importDictionary() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.plainText, UTType(filenameExtension: "hexwords") ?? .data]
        panel.prompt = "Import"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let current = Settings.standard.dictionarySource
            if url.pathExtension.lowercased() == "hexwords" {
                let result = try HexWords.importing(Data(contentsOf: url, options: .mappedIfSafe), into: current)
                let alert = NSAlert()
                alert.messageText = "Import \(result.added) corrections from Hex?"
                alert.informativeText = "\(result.skipped) duplicate or unsupported entries skipped. Existing corrections take priority."
                guard result.added > 0 else { alert.messageText = "No new corrections"; alert.runModal(); return }
                alert.addButton(withTitle: "Import")
                alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
                if alert.runModal() == .alertFirstButtonReturn { try prepareDictionarySave(result.source)() }
            } else {
                let input = try String(contentsOf: url, encoding: .utf8)
                try prepareDictionarySave(current + "\n" + input)()
            }
        } catch { showAlert("Could not import corrections", detail: error.localizedDescription) }
    }

    @objc private func exportDictionary(_ sender: NSButton) {
        let hex = sender.tag == 1
        let panel = NSSavePanel()
        panel.nameFieldStringValue = hex ? "voice.hexwords" : "dictionary.txt"
        let include = VoiceCheckbox("Include active learned corrections", target: nil, action: nil)
        if hex && learning { include.sizeToFit(); panel.accessoryView = include }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let source = Settings.standard.dictionarySource
            let data = hex ? try HexWords.export(source, learned: include.state == .on ? corrections.fixes : []) : Data(source.utf8)
            try data.write(to: url, options: .atomic)
        } catch { showAlert("Could not export corrections", detail: error.localizedDescription) }
    }

    private func configureEditMenu() {
        let menu = NSMenu()
        let editItem = NSMenuItem(title: "Edit", action: nil, keyEquivalent: "")
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        menu.addItem(editItem)
        menu.setSubmenu(edit, for: editItem)
        NSApp.mainMenu = menu
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { showWorkspace(page: .general) }
        return false
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        if historyWindow != nil { refreshLoginButton() }
        if setupWindow?.isVisible == true { setup.refresh() }
        if CGPreflightListenEventAccess() { _ = connectShortcut() }
    }

    @objc private func enableShortcut() {
        if !CGPreflightListenEventAccess() { _ = CGRequestListenEventAccess() }
        guard connectShortcut() else {
            showError("Enable Input Monitoring", detail: shortcutPermissionHelp)
            return
        }
    }

    private let shortcutPermissionHelp = """
        In System Settings → Privacy & Security → Input Monitoring, remove any old Voice entry and add this Voice app again.
        Then return to Voice and check Input Monitoring.
        """

    private func connectShortcut() -> Bool {
        guard CGPreflightListenEventAccess() else {
            if let tap { CFMachPortInvalidate(tap) }
            tap = nil
            tapSuppressesEvents = false
            swallowedEscapeDown = false
            shortcut.reset()
            cancelShortcut.reset()
            noteShortcut.reset()
            return false
        }
        let wantsSuppression = AXIsProcessTrusted()
        if let tap, CFMachPortIsValid(tap), tapSuppressesEvents == wantsSuppression {
            CGEvent.tapEnable(tap: tap, enable: true)
            return CGEvent.tapIsEnabled(tap: tap)
        }
        if let tap { CFMachPortInvalidate(tap) }
        tap = nil
        tapSuppressesEvents = false
        swallowedEscapeDown = false
        shortcut.reset()
        cancelShortcut.reset()
        noteShortcut.reset()
        let events: [CGEventType] = [.flagsChanged, .keyDown, .keyUp,
                                     .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel]
        let mask = events.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        func makeTap(_ options: CGEventTapOptions) -> CFMachPort? {
            CGEvent.tapCreate(
                tap: .cgSessionEventTap,
                place: .headInsertEventTap,
                options: options,
                eventsOfInterest: mask,
                callback: { _, type, event, context in
                    if let context {
                        let delegate = Unmanaged<VoiceDelegate>.fromOpaque(context).takeUnretainedValue()
                        let swallow = delegate.shouldSwallowEscape(type, event)
                        delegate.handle(type, event)
                        if swallow { return nil }
                    }
                    return Unmanaged.passUnretained(event)
                },
                userInfo: Unmanaged.passUnretained(self).toOpaque()
            )
        }
        let activeTap = wantsSuppression ? makeTap(.defaultTap) : nil
        guard let eventTap = activeTap ?? makeTap(.listenOnly),
              let source = CFMachPortCreateRunLoopSource(nil, eventTap, 0) else {
            return false
        }
        tap = eventTap
        tapSuppressesEvents = activeTap != nil
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: eventTap, enable: true)
        refreshMenu()
        return CGEvent.tapIsEnabled(tap: eventTap)
    }

    private func shouldSwallowEscape(_ type: CGEventType, _ event: CGEvent) -> Bool {
        guard tapSuppressesEvents, event.getIntegerValueField(.keyboardEventKeycode) == 53 else { return false }
        if type == .keyUp {
            defer { swallowedEscapeDown = false }
            return swallowedEscapeDown
        }
        guard type == .keyDown else { return false }
        if event.getIntegerValueField(.keyboardEventAutorepeat) != 0 { return swallowedEscapeDown }
        let recording: Bool
        switch state {
        case .recording, .starting(_, .recording, _): recording = true
        default: recording = false
        }
        swallowedEscapeDown = recording && !shortcutIsRecording && !terminationRequested
            && cancelShortcut.binding == .escape
            && event.flags.intersection(RecordingShortcutBinding.relevantModifiers).isEmpty
        return swallowedEscapeDown
    }

    private func handle(_ type: CGEventType, _ event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            swallowedEscapeDown = false
            shortcut.reset()
            cancelShortcut.reset()
            noteShortcut.reset()
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return
        }
        guard !shortcutIsRecording, !terminationRequested else { return }
        let shouldToggle = shortcut.consume(type, event)
        let shouldSaveNote: Bool
        if case .recording = state,
           !noteShortcut.binding.sharesKey(with: shortcut.binding),
           !noteShortcut.binding.sharesKey(with: cancelShortcut.binding) {
            shouldSaveNote = noteShortcut.consume(type, event)
        } else {
            noteShortcut.reset()
            shouldSaveNote = false
        }
        let shouldCancel: Bool
        switch state {
        case .recording, .starting(_, .recording, _):
            shouldCancel = cancelShortcut.consume(type, event)
        default:
            cancelShortcut.reset()
            shouldCancel = false
        }
        if shouldCancel {
            switch state {
            case .recording(let recording):
                DispatchQueue.main.async { [weak self, weak recording] in
                    guard let self, let recording, !self.shortcutIsRecording,
                          case .recording(let active) = self.state, active === recording else { return }
                    self.cancelRecording()
                }
            case .starting(let id, .recording, let timedOut):
                DispatchQueue.main.async { [weak self] in
                    guard let self, !self.shortcutIsRecording else { return }
                    self.cancelPendingStart(id, timedOut: timedOut)
                }
            default:
                break
            }
        } else if shouldSaveNote, case .recording(let recording) = state {
            DispatchQueue.main.async { [weak self, weak recording] in
                guard let self, let recording, !self.shortcutIsRecording, !self.terminationRequested,
                      case .recording(let active) = self.state, active === recording else { return }
                self.stop(recording, failure: nil, saveNote: true)
            }
        } else if shouldToggle {
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.shortcutIsRecording, !self.terminationRequested else { return }
                self.toggle()
            }
        }
    }

    @objc private func toggle() {
        guard !terminationRequested else { return }
        switch state {
        case .idle:
            guard historyWindow?.isTranscribingFile != true else {
                capsule.show(.notice("Voice is transcribing a file"))
                return
            }
            guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
                if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
                    AVCaptureDevice.requestAccess(for: .audio) { _ in }
                }
                showError("Enable microphone access", detail: "Allow Microphone access in System Settings.")
                return
            }
            startRecording()
        case .starting:
            return
        case .recording(let recording):
            stop(recording, failure: nil)
        case .stopping, .recognizing, .saving:
            return
        }
    }

    private func startRecording() {
        pasteObserver.stop()
        let id = UUID()
        cancelShortcut.reset()
        noteShortcut.reset()
        state = .starting(id: id, intent: .recording, timedOut: false)
        capsule.show(.starting(at: .now))
        let timeout = DispatchWorkItem { [weak self] in self?.captureStartTimedOut(id) }
        captureStartTimeoutWork = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.captureStartTimeout, execute: timeout)
        refreshMenu()
        captureQueue.async { [weak self, recognizerCache] in
            let result = Result { try Recording(recognizerCache: recognizerCache) }
            DispatchQueue.main.async { [weak self] in self?.captureStartCompleted(id, result: result) }
        }
    }

    private func captureStartTimedOut(_ id: UUID) {
        guard case let .starting(activeID, intent, false) = state, activeID == id else { return }
        state = .starting(id: id, intent: intent, timedOut: true)
        if intent == .quitting {
            replyToTermination()
        } else if intent == .recording {
            showError("Microphone startup is taking too long",
                      detail: "Voice is still waiting for macOS to open the microphone. If it stays stuck, quit and reopen Voice, then try a different microphone if needed.")
        }
        refreshMenu()
    }

    private func cancelPendingStart(_ id: UUID, timedOut: Bool) {
        guard case let .starting(activeID, .recording, _) = state, activeID == id else { return }
        state = .starting(id: id, intent: .cancelled, timedOut: timedOut)
        capsule.hide()
        refreshMenu()
    }

    private func captureStartCompleted(_ id: UUID, result: Result<Recording, Error>) {
        guard case let .starting(activeID, intent, timedOut) = state, activeID == id else {
            if case .success(let recording) = result { enqueueFinish(recording, purpose: .discard) }
            return
        }
        captureStartTimeoutWork?.cancel()
        captureStartTimeoutWork = nil
        switch result {
        case .failure(let error):
            state = .idle
            switch intent {
            case .recording:
                showError("Couldn't start recording", detail: error.localizedDescription)
            case .cancelled:
                refreshMenu()
            case .quitting:
                replyToTermination()
            }
        case .success(let recording):
            switch intent {
            case .quitting, .cancelled:
                enqueueFinish(recording, purpose: .discard)
            case .recording:
                if timedOut || terminationRequested {
                    enqueueFinish(recording, purpose: .discard)
                } else {
                    state = .recording(recording)
                    capsule.show(.recording)
                    meter = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in self?.updateMeter() }
                    if let meter { RunLoop.main.add(meter, forMode: .common) }
                    refreshMenu()
                }
            }
        }
    }

    private func updateMeter() {
        guard case .recording(let recording) = state, let (level, error) = recording.status() else { return }
        if let error {
            stop(recording, failure: error)
            return
        }
        capsule.updateLevel(level)
    }

    private func stop(_ recording: Recording, failure: Error?, saveNote: Bool = false) {
        let target = NSWorkspace.shared.frontmostApplication?.processIdentifier
        meter?.invalidate()
        meter = nil
        let stoppedAt = ProcessInfo.processInfo.systemUptime
        let purpose: StopPurpose = failure.map(StopPurpose.failure)
            ?? .transcribe(target: target, stoppedAt: stoppedAt, saveNote: saveNote)
        if failure == nil { capsule.show(.transcribing) }
        enqueueFinish(recording, purpose: purpose)
    }

    private func enqueueFinish(_ recording: Recording, purpose: StopPurpose) {
        let id = UUID()
        state = .stopping(id: id, recording: recording, purpose: purpose)
        refreshMenu()
        captureQueue.async { [weak self, weak recording] in
            guard let recording else { return }
            let result = recording.finish()
            DispatchQueue.main.async { [weak self, weak recording] in
                guard let self, let recording else { return }
                self.captureStopCompleted(id, recording: recording, result: result)
            }
        }
    }

    private func captureStopCompleted(_ id: UUID, recording: Recording, result: Error?) {
        guard case let .stopping(activeID, activeRecording, storedPurpose) = state,
              activeID == id, activeRecording === recording else { return }
        let purpose: StopPurpose
        if terminationRequested, case .discard = storedPurpose {
            purpose = storedPurpose
        } else {
            purpose = terminationRequested ? .terminate : storedPurpose
        }
        switch purpose {
        case .transcribe(let target, let stoppedAt, let saveNote):
            if let error = result {
                finishRecordingFailure(recording, error: error)
                return
            }
            beginTranscription(recording, target: target, stoppedAt: stoppedAt, saveNote: saveNote)
        case .failure(let error):
            finishRecordingFailure(recording, error: error)
        case .cancelled:
            recording.transcriber.cancel()
            state = .idle
            _ = saveRecording(recording.url, startedAt: recording.startedAt, failure: CaptureError.cancelled)
            refreshMenu()
        case .discard:
            recording.transcriber.cancel()
            try? FileManager.default.removeItem(at: recording.url)
            state = .idle
            refreshMenu()
            if terminationRequested { replyToTermination() }
        case .terminate:
            recording.transcriber.cancel()
            _ = saveRecording(recording.url, startedAt: recording.startedAt, failure: CaptureError.closed)
            state = .idle
            refreshMenu()
            replyToTermination()
        }
    }

    private func finishRecordingFailure(_ recording: Recording, error: Error) {
        recording.transcriber.cancel()
        state = .idle
        let savedAudio = saveRecording(recording.url, startedAt: recording.startedAt, failure: error) ?? recording.url
        reportFailure(error, audio: savedAudio)
        refreshMenu()
        if terminationRequested { replyToTermination() }
    }

    private func beginTranscription(_ recording: Recording, target: pid_t?, stoppedAt: TimeInterval, saveNote: Bool) {
        let audio = recording.url
        let startedAt = recording.startedAt
        let duration = recording.duration
        let modelID = recording.modelID
        let transcriber = recording.transcriber
        if !saveNote, learning, recording.options.language == nil || recording.options.language == "en",
           AXIsProcessTrusted(), let target { pasteObserver.prepare(pid: target) }
        state = .recognizing(audio: audio, startedAt: startedAt, transcriber: transcriber)
        refreshMenu()
        let options = recording.options
        transcriber.finishRecognition { [weak self] result in
            let measurement = DictationMeasurement(duration: duration,
                latency: ProcessInfo.processInfo.systemUptime - stoppedAt, modelID: modelID)
            DispatchQueue.main.async { [weak self] in
                self?.complete(result, audio: audio, startedAt: startedAt, target: target, measurement: measurement, options: options, saveNote: saveNote)
            }
        }
    }

    private func complete(_ result: Result<RecognizedTranscript, Error>, audio: URL, startedAt: Date,
                          target: pid_t?, measurement: DictationMeasurement, options: TranscriptionOptions, saveNote: Bool) {
        guard !terminationRequested, case .recognizing = state else { return }
        state = .saving
        let dictionary = personalDictionary
        let english = options.language == nil || options.language == "en"
        let learned = learning && english ? corrections.rules : PersonalDictionary()
        let useCleanup = cleanup.ready && !saveNote && english
        let existingHistory = history
        saveQueue.async { [self] in
            let transcript = (try? result.get()) ?? RecognizedTranscript()
            let raw = transcript.text
            let cleaned = useCleanup ? cleanup.apply(raw, dictionary: dictionary) : raw
            let text = saveNote ? dictionary.applying(to: raw) :
                cleanDictation(learned.applying(to: cleaned, protecting: dictionary), dictionary: dictionary)
            let failure: Error?
            switch result {
            case .failure(let error): failure = error
            case .success: failure = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? CaptureError.noTranscript : nil
            }
            var noteFailure: Error?
            let saved = Result {
                let words = failure == nil ? transcript.words : []
                let destination = try existingHistory ?? TranscriptHistory()
                let persisted = try Self.persistRecording(in: destination, audio: audio, startedAt: startedAt,
                                                           raw: raw, text: text, failure: failure,
                                                           measurement: failure == nil ? measurement : nil,
                                                           words: words, options: options, saveNote: saveNote && failure == nil)
                if saveNote && failure == nil {
                    do { try VoiceNoteExport.save(persisted.record) } catch { noteFailure = error }
                }
                return (store: destination, audio: persisted.audio ?? audio, entry: persisted.record.id)
            }
            let exportFailure = noteFailure
            DispatchQueue.main.async {
                if self.history == nil, case .success(let destination) = saved { self.history = destination.store }
                let deliveryFailure: Error?
                do {
                    if failure == nil, !self.terminationRequested, !text.isEmpty {
                        try self.deliver(text, to: saveNote ? nil : target, entry: try? saved.get().entry)
                    }
                    deliveryFailure = failure ?? exportFailure
                } catch {
                    deliveryFailure = error
                }
                self.showSaveCompletion(saved.map { ($0.store, $0.audio) }, audio: audio, failure: deliveryFailure)
            }
        }
    }

    private func deliver(_ text: String, to target: pid_t?, entry: Int64?) throws {
        NSPasteboard.general.clearContents()
        guard NSPasteboard.general.setString(text, forType: .string) else { throw CaptureError.clipboard }
        guard AXIsProcessTrusted(), let target, target == NSWorkspace.shared.frontmostApplication?.processIdentifier,
              let source = CGEventSource(stateID: .combinedSessionState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: false) else { return }
        down.flags = .maskCommand
        up.flags = .maskCommand
        down.postToPid(target)
        up.postToPid(target)
        if learning, let entry {
            pasteObserver.follow(text, pid: target) { [weak self] edited in
                self?.learn(text, edited, entry)
            }
        }
    }

    private func showSaveCompletion(_ saved: Result<(store: TranscriptHistory, audio: URL), Error>, audio: URL,
                                    failure: Error?) {
        state = .idle
        if terminationRequested {
            if case .failure(let error) = saved { showSaveErrorOnQuit(error, audio: audio) }
            replyToTermination()
            return
        }
        switch saved {
        case .failure(let error):
            reportFailure(error, audio: audio)
        case .success(let destination):
            historyWindow?.reloadVisibleResults()
            if let failure {
                reportFailure(failure, audio: destination.audio)
            } else {
                capsule.hide()
            }
        }
        refreshMenu()
    }

    private func historyStore() throws -> TranscriptHistory {
        if let history { return history }
        let store = try TranscriptHistory()
        history = store
        return store
    }

    private func saveRecording(_ audio: URL, startedAt: Date, raw: String = "", text: String = "",
                               failure: Error? = nil, measurement: DictationMeasurement? = nil) -> URL? {
        do {
            let store = try historyStore()
            let persisted = try Self.persistRecording(in: store, audio: audio, startedAt: startedAt,
                                                       raw: raw, text: text, failure: failure, measurement: measurement)
            historyWindow?.reload()
            historyWindow?.reloadInsights()
            return persisted.audio
        } catch {
            if terminationRequested { showSaveErrorOnQuit(error, audio: audio) }
            reportFailure(error, audio: audio)
            return nil
        }
    }

    @discardableResult
    private static func persistRecording(in store: TranscriptHistory, audio: URL, startedAt: Date,
                                         raw: String, text: String, failure: Error?,
                                         measurement: DictationMeasurement?, words: [TranscriptWord] = [], options: TranscriptionOptions? = nil,
                                         saveNote: Bool = false) throws -> (record: TranscriptRecord, audio: URL?) {
        let record = try store.save(audioURL: audio, audioFormat: "wav", rawText: raw, displayText: text,
                                    dateRaw: startedAt, failure: failure?.localizedDescription, measurement: measurement, words: words, options: options,
                                    metadataJSON: saveNote ? "{\"capture_intent\":\"voice-note\"}" : nil)
        let savedAudio = store.audioURL(for: record)
        if savedAudio != nil || record.audioPath == nil { try? FileManager.default.removeItem(at: audio) }
        return (record, savedAudio)
    }

    private func expireAudioIfNeeded(showErrors: Bool = false) {
        retentionQueue.async { [weak self] in
            let database = voiceStorageDirectory().appendingPathComponent("history.sqlite")
            guard FileManager.default.fileExists(atPath: database.path) else { return }
            do {
                let store = try TranscriptHistory()
                if let cutoff = AudioRetentionPolicy.current.cutoff(relativeTo: .now) {
                    if try store.expireAudio(before: cutoff) > 0 {
                        DispatchQueue.main.async { [weak self] in self?.historyWindow?.reload() }
                    }
                } else {
                    try store.retryExpiredAudioCleanup()
                }
            } catch {
                DispatchQueue.main.async { [weak self] in
                    self?.historyWindow?.reload()
                    if showErrors {
                        self?.showAlert("Couldn't finish audio cleanup", detail: error.localizedDescription)
                    }
                }
                NSLog("Voice audio cleanup: %@", error.localizedDescription)
            }
        }
    }

    @objc private func changeAudioRetention(_ sender: NSPopUpButton) {
        guard let rawValue = sender.selectedItem?.representedObject as? String,
              let policy = AudioRetentionPolicy(rawValue: rawValue),
              policy != AudioRetentionPolicy.current else { return }
        if policy.duration != nil {
            let alert = NSAlert()
            alert.messageText = policy == .neverSave ? "Stop saving audio and move all existing recordings to Trash?" : "Keep recordings for \(policy.title.lowercased())?"
            alert.informativeText = "Voice will move expired recordings to the Trash, including failed recordings and imported copies. Transcripts and Insights statistics will stay in Voice."
            alert.addButton(withTitle: "Cancel")
            alert.addButton(withTitle: "Enable Audio Retention")
            guard alert.runModal() == .alertSecondButtonReturn else {
                sender.selectItem(withTitle: AudioRetentionPolicy.current.title)
                return
            }
        }
        guard Settings.standard.set(policy.rawValue, forKey: AudioRetentionPolicy.key) else {
            sender.selectItem(withTitle: AudioRetentionPolicy.current.title)
            return
        }
        expireAudioIfNeeded(showErrors: true)
    }

    @objc private func showInsights() {
        showWorkspace(page: .insights)
    }

    @objc private func showHistory() {
        showWorkspace(page: .history)
    }

    @objc private func showGeneral() {
        showWorkspace(page: .general)
    }

    private func shortcutPicker(isCancel: Bool) -> NSButton {
        let button = ShortcutRecorderButton(
            binding: isCancel ? cancelShortcut.binding : shortcut.binding,
            allowsEscape: isCancel,
            onRecordingChanged: { [weak self] editing in
                self?.shortcutIsRecording = editing
                self?.shortcut.reset()
                self?.cancelShortcut.reset()
                self?.noteShortcut.reset()
            },
            onChange: { [weak self] binding in
                guard let self else { return false }
                let other = isCancel ? self.shortcut.binding : self.cancelShortcut.binding
                guard !binding.sharesKey(with: other), !binding.sharesKey(with: self.noteShortcut.binding) else {
                    self.showAlert("Shortcut already in use",
                                   detail: "Choose different shortcuts for recording, cancellation, and saving a voice note (Fn + Left Option).")
                    return false
                }
                let key = isCancel ? Self.cancelShortcutKey : Self.recordingChordKey
                guard Settings.standard.set(binding.preference, forKey: key) else { return false }
                let updated = RecordingShortcut(binding: binding)
                if isCancel {
                    self.cancelShortcut = updated
                } else {
                    self.shortcut = updated
                }
                return true
            }
        )
        button.setAccessibilityLabel(isCancel ? "Cancel Recording Shortcut" : "Start or Stop Recording Shortcut")
        return button
    }

    private func settingsPicker(_ label: String) -> NSPopUpButton {
        let picker = NSPopUpButton(frame: .zero, pullsDown: false)
        picker.setAccessibilityLabel(label)
        return picker
    }

    private func showWorkspace(page: TranscriptHistoryWindowController.Page) {
        do {
            if historyWindow == nil {
                let store = try historyStore()
                let model = NSButton(title: "Choose Model…", target: self, action: #selector(showModelChoices(_:)))
                let language = settingsPicker("Language")
                let style = settingsPicker("Transcript Style")
                style.toolTip = "History keeps the original model output. Voice applies formatting and your dictionary before pasting."
                languagePicker = language
                transcriptStylePicker = style
                let modelRetention = settingsPicker("Unload Model")
                configureTranscriptionPicker(modelRetention, key: RecordingModelRetention.key,
                    choices: RecordingModelRetention.allCases.map { ($0.rawValue, $0.title) },
                    selected: RecordingModelRetention(
                        preference: Settings.standard.string(forKey: RecordingModelRetention.key)).rawValue)
                modelRetention.toolTip = "How long Voice keeps the model ready after a recording ends."
                let error = NSButton(title: "Copy", target: self, action: #selector(copyError))
                let microphone = MicrophonePicker(frame: .zero, pullsDown: false)
                let adaptive = VoiceCheckbox("Use screen capture", target: self, action: #selector(toggleAdaptiveColor(_:)))
                adaptive.state = capsule.adaptiveColorEnabled ? .on : .off
                adaptive.toolTip = "Samples the background during dictation. macOS may show a screen capture indicator."
                let retention = settingsPicker("Audio Retention")
                for policy in AudioRetentionPolicy.allCases {
                    retention.addItem(withTitle: policy.title)
                    retention.lastItem?.representedObject = policy.rawValue
                }
                retention.selectItem(withTitle: AudioRetentionPolicy.current.title)
                retention.target = self
                retention.action = #selector(changeAudioRetention(_:))
                modelButton = model
                errorButton = error
                refreshCleanupButton()
                let learn = VoiceCheckbox("Learn from edits", target: self, action: #selector(toggleLearning(_:)))
                learn.state = learning ? .on : .off
                let hexExport = NSButton(title: "Export Hex…", target: self, action: #selector(exportDictionary(_:)))
                hexExport.tag = 1
                historyWindow = TranscriptHistoryWindowController(
                    history: store,
                    general: settingsPage([
                        ("Models", [
                            ("Transcription Model", model),
                            ("Language", language),
                            ("Unload Model", modelRetention),
                            ("Model Folder", NSButton(title: "Open in Finder", target: self, action: #selector(showModelFolder))),
                            ("Transcript Style", style)
                        ]),
                        ("Recording Shortcut", [
                            ("Start / Stop Recording", shortcutPicker(isCancel: false)),
                            ("Stop & Save Voice Note", NSTextField(labelWithString: noteShortcut.binding.title)),
                            ("Cancel Recording", shortcutPicker(isCancel: true))
                        ]),
                        ("Audio Input", [
                            ("Microphone", microphone)
                        ]),
                        ("Dictation", [
                            ("English Cleanup", cleanupButton),
                            ("Spelling Corrections", NSStackView(views: [
                                learn, NSButton(title: "Review…", target: self, action: #selector(reviewCorrections))
                            ])),
                        ]),
                        ("Personal Dictionary", [
                            ("Import or Export", NSStackView(views: [
                                NSButton(title:"Import…",target:self,action:#selector(importDictionary)),
                                NSButton(title: "Export Text…", target: self, action: #selector(exportDictionary(_:))), hexExport
                            ])),
                            ("Word and Phrase Corrections", NSButton(title: "Edit Dictionary…", target: self, action: #selector(editPersonalDictionary)))
                        ]),
                        ("Storage", [
                            ("Audio Retention", retention),
                            ("Markdown Voice Notes", NSButton(title:"Choose Folder…",target:self,action:#selector(chooseNotesFolder))),
                            ("Recordings and History", NSButton(title: "Open in Finder", target: self, action: #selector(showHistoryFolder)))
                        ]),
                        ("Startup", [
                            ("Voice", loginButton)
                        ]),
                        ("Permissions", [
                            ("Microphone", NSButton(title: "Check", target: self, action: #selector(checkMicrophone))),
                            ("Accessibility", NSButton(title: "Check", target: self, action: #selector(enablePaste))),
                            ("Input Monitoring", NSButton(title: "Check", target: self, action: #selector(checkShortcut))),
                            ("Adaptive Particle Color", adaptive)
                        ]),
                        ("Diagnostics", [
                            ("Last Recording Error", error)
                        ])
                    ]),
                    currentDictionary: { [weak self] in self?.personalDictionary ?? PersonalDictionary() },
                    prepareCorrection: { [weak self] rule in
                        guard let self else { throw CocoaError(.userCancelled) }
                        let existing = Settings.standard.dictionarySource
                        return try self.prepareDictionarySave([existing, rule].joined(separator: "\n"))
                    },
                    onEdit: { [weak self] in self?.learn($0, $1, $2) },
                    canTranscribeFile: { [weak self] in
                        guard let self, case .idle = self.state else { return false }
                        return true
                    }
                )
            }
            refreshWorkspaceControls()
            historyWindow?.show(page: page)
        } catch {
            showAlert("Couldn't open history", detail: error.localizedDescription)
        }
    }

    private typealias SettingRow = (title: String, control: NSView)

    private func settingsPage(_ groups: [(title: String, rows: [SettingRow])]) -> NSView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        let document = SettingsDocument()
        document.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = document

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 16
        document.fill(with: stack, horizontal: 24, vertical: 20)
        NSLayoutConstraint.activate([
            document.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            document.trailingAnchor.constraint(equalTo: scroll.contentView.trailingAnchor),
            document.topAnchor.constraint(equalTo: scroll.contentView.topAnchor)
        ])

        for group in groups {
            let heading = NSHostingView(rootView: Group {
                VoiceTitle(group.title, size: 15, nativeScroll: true)
            })
            stack.addArrangedSubview(heading)
            let rows = NSStackView()
            rows.orientation = .vertical
            rows.alignment = .leading
            rows.spacing = 0
            let box = NSBox()
            box.boxType = .custom
            box.borderColor = .separatorColor
            box.borderWidth = 1
            box.cornerRadius = 12
            let card = NSView()
            card.fill(with: box)
            card.fill(with: rows, horizontal: 14)
            VoiceParticleOverlay.attach(to: card) { VoiceCardEdge() }
            stack.addArrangedSubview(card)
            card.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

            for setting in group.rows {
                if !rows.arrangedSubviews.isEmpty {
                    let divider = NSHostingView(rootView: Group {
                        VoiceDivider()
                    })
                    divider.heightAnchor.constraint(equalToConstant: 1).isActive = true
                    rows.addArrangedSubview(divider)
                    divider.widthAnchor.constraint(equalTo: rows.widthAnchor).isActive = true
                    if setting.control === transcriptStylePicker { transcriptStyleDivider = divider }
                }
                let title = NSHostingView(rootView: Group {
                    VoiceTitle(setting.title, nativeScroll: true)
                })
                let row = NSStackView()
                row.alignment = .centerY
                row.spacing = 16
                row.edgeInsets = NSEdgeInsets(top: 16, left: 0, bottom: 16, right: 0)
                row.addView(title, in: .leading)
                let control = setting.control
                if let group = control as? NSStackView {
                    group.setHuggingPriority(.required, for: .horizontal)
                }
                if let button = control as? NSButton, !(button is VoiceCheckbox) {
                    button.bezelStyle = .rounded
                    VoiceParticleOverlay.attach(to: button) {
                        VoiceSmallControlEdge()
                    }
                }
                control.setContentCompressionResistancePriority(.required, for: .horizontal)
                row.addView(control, in: .trailing)
                rows.addArrangedSubview(row)
                row.widthAnchor.constraint(equalTo: rows.widthAnchor).isActive = true
                row.heightAnchor.constraint(greaterThanOrEqualToConstant: 56).isActive = true
                if control === transcriptStylePicker { transcriptStyleRow = row }
            }
        }
        return scroll
    }

    private struct DictionaryEntry {
        var replace: String
        var with: String
    }

    private final class PersonalDictionaryTableEditor: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        private static let replaceColumn = NSUserInterfaceItemIdentifier("replace")
        private static let withColumn = NSUserInterfaceItemIdentifier("with")

        private(set) var entries: [DictionaryEntry]
        weak var tableView: NSTableView?
        weak var removeButton: NSButton?

        init(source: String) {
            let lines = source
                .replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\r", with: "\n")
                .components(separatedBy: "\n")
            entries = lines.compactMap { line in
                guard !line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
                guard let arrow = line.range(of: "=>") else {
                    return DictionaryEntry(replace: line, with: "")
                }
                return DictionaryEntry(replace: String(line[..<arrow.lowerBound]), with: String(line[arrow.upperBound...]))
            }
            super.init()
        }

        func numberOfRows(in tableView: NSTableView) -> Int {
            entries.count
        }

        func tableView(_ tableView: NSTableView, objectValueFor tableColumn: NSTableColumn?, row: Int) -> Any? {
            guard entries.indices.contains(row), let identifier = tableColumn?.identifier else { return nil }
            switch identifier {
            case Self.replaceColumn: return entries[row].replace
            case Self.withColumn: return entries[row].with
            default: return nil
            }
        }

        func tableView(_ tableView: NSTableView, setObjectValue object: Any?, for tableColumn: NSTableColumn?, row: Int) {
            guard entries.indices.contains(row), let identifier = tableColumn?.identifier else { return }
            let value = object as? String ?? ""
            switch identifier {
            case Self.replaceColumn: entries[row].replace = value
            case Self.withColumn: entries[row].with = value
            default: return
            }
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            removeButton?.isEnabled = !(tableView?.selectedRowIndexes.isEmpty ?? true)
        }

        func commitEditing() {
            guard let tableView, let window = tableView.window else { return }
            if let fieldEditor = window.firstResponder as? NSTextView, fieldEditor.hasMarkedText() {
                fieldEditor.unmarkText()
            }
            _ = window.makeFirstResponder(tableView)
        }

        @objc func addEntry(_ sender: Any?) {
            guard let tableView else { return }
            commitEditing()
            let row = entries.count
            entries.append(DictionaryEntry(replace: "", with: ""))
            tableView.reloadData()
            tableView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            tableView.scrollRowToVisible(row)
            DispatchQueue.main.async { [weak tableView] in
                tableView?.editColumn(0, row: row, with: nil, select: true)
            }
        }

        @objc func removeSelectedEntries(_ sender: Any?) {
            guard let tableView else { return }
            commitEditing()
            let removed = tableView.selectedRowIndexes.intersection(IndexSet(entries.indices))
            guard !removed.isEmpty else { return }
            for row in removed.reversed() { entries.remove(at: row) }
            tableView.reloadData()
        }

        var source: String {
            entries
                .filter {
                    !($0.replace.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                      $0.with.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                .map { "\($0.replace) => \($0.with)" }
                .joined(separator: "\n")
        }

        static func configure(_ tableView: NSTableView) {
            tableView.rowHeight = 28
            tableView.usesAlternatingRowBackgroundColors = true
            tableView.gridStyleMask = [.solidHorizontalGridLineMask]
            tableView.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
            tableView.allowsMultipleSelection = true
            tableView.allowsColumnResizing = false

            for (identifier, title) in [(replaceColumn, "Replace"), (withColumn, "With")] {
                let column = NSTableColumn(identifier: identifier)
                column.title = title
                column.width = 220
                column.minWidth = 150
                let cell = NSTextFieldCell(textCell: "")
                cell.isEditable = true
                cell.isSelectable = true
                cell.focusRingType = .none
                column.dataCell = cell
                tableView.addTableColumn(column)
            }
        }
    }

    private final class DictionaryPanel: NSPanel {
        override func sendEvent(_ event: NSEvent) {
            if event.type == .keyDown,
               event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command,
               event.charactersIgnoringModifiers?.lowercased() == "v",
               let editor = firstResponder as? NSTextView, editor.isEditable {
                editor.pasteAsPlainText(nil)
                return
            }
            super.sendEvent(event)
        }
    }

    @objc private func editPersonalDictionary() {
        let panel = DictionaryPanel(contentRect: NSRect(x: 0, y: 0, width: 520, height: 360),
                            styleMask: [.titled], backing: .buffered, defer: false)
        panel.title = "Personal Dictionary"
        let instructions = NSTextField(wrappingLabelWithString:
            "Words and phrases you say are replaced with your preferred spelling.")
        instructions.textColor = .secondaryLabelColor
        let doneButton = NSButton(title: "Done", target: self, action: #selector(finishDictionaryEditing(_:)))
        doneButton.bezelStyle = .rounded
        doneButton.tag = NSApplication.ModalResponse.OK.rawValue
        doneButton.keyEquivalent = "\r"
        doneButton.keyEquivalentModifierMask = [.command]
        let cancelButton = NSButton(title: "Cancel", target: self, action: #selector(finishDictionaryEditing(_:)))
        cancelButton.bezelStyle = .rounded
        cancelButton.tag = NSApplication.ModalResponse.cancel.rawValue
        cancelButton.keyEquivalent = "\u{1b}"

        let tableView = NSTableView(frame: .zero)
        PersonalDictionaryTableEditor.configure(tableView)
        tableView.focusRingType = .none
        tableView.setAccessibilityLabel("Personal dictionary corrections")
        let scroll = NSScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.borderType = .bezelBorder
        scroll.focusRingType = .none
        scroll.hasVerticalScroller = true
        scroll.documentView = tableView

        let tableEditor = PersonalDictionaryTableEditor(
            source: Settings.standard.dictionarySource
        )
        tableEditor.tableView = tableView
        tableView.dataSource = tableEditor
        tableView.delegate = tableEditor
        tableView.reloadData()

        let addButton = NSButton(title: "+", target: tableEditor, action: #selector(PersonalDictionaryTableEditor.addEntry(_:)))
        addButton.bezelStyle = .rounded
        addButton.setAccessibilityLabel("Add correction")
        let removeButton = NSButton(title: "−", target: tableEditor, action: #selector(PersonalDictionaryTableEditor.removeSelectedEntries(_:)))
        removeButton.bezelStyle = .rounded
        removeButton.setAccessibilityLabel("Remove selected corrections")
        removeButton.isEnabled = false
        tableEditor.removeButton = removeButton

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        spacer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let buttons = NSStackView(views: [addButton, removeButton, spacer, cancelButton, doneButton])
        buttons.orientation = .horizontal
        buttons.alignment = .centerY
        buttons.spacing = 8
        let content = NSStackView(views: [instructions, scroll, buttons])
        content.orientation = .vertical
        content.spacing = 12
        let container = NSView()
        panel.contentView = container
        container.fill(with: content, horizontal: 20, vertical: 16)
        NSLayoutConstraint.activate([
            instructions.widthAnchor.constraint(equalTo: content.widthAnchor),
            scroll.widthAnchor.constraint(equalTo: content.widthAnchor),
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 210),
            buttons.widthAnchor.constraint(equalTo: content.widthAnchor),
            addButton.widthAnchor.constraint(equalToConstant: 30),
            removeButton.widthAnchor.constraint(equalToConstant: 30)
        ])
        panel.initialFirstResponder = tableView
        panel.center()
        defer { panel.orderOut(nil) }

        while NSApp.runModal(for: panel) == .OK {
            tableEditor.commitEditing()
            do {
                let source = tableEditor.source
                try prepareDictionarySave(source)()
                return
            } catch {
                instructions.stringValue = error.localizedDescription
                instructions.textColor = .systemRed
                panel.makeFirstResponder(tableView)
            }
        }
    }

    private func prepareDictionarySave(_ source: String) throws -> () throws -> Void {
        let updated = try PersonalDictionary(source: source)
        return {
            try Settings.standard.saveDictionary(source)
            self.personalDictionary = updated
        }
    }

    @objc private func finishDictionaryEditing(_ sender: NSButton) {
        NSApp.stopModal(withCode: NSApplication.ModalResponse(rawValue: sender.tag))
    }

    @objc private func showHistoryFolder() {
        if let history { NSWorkspace.shared.open(history.directory) }
    }

    @objc private func checkMicrophone() {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            showAlert("Microphone", detail: "Voice can use the microphone.")
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { _ in }
        default:
            showAlert("Microphone", detail: "To check access, open Privacy & Security in System Settings and select Microphone.")
        }
    }

    @objc private func checkShortcut() {
        if connectShortcut() {
            let detail = tapSuppressesEvents
                ? "The recording shortcut is active. When Escape × 2 is selected, Escape is reserved for Voice while recording."
                : "The recording shortcut is active. Allow Voice in Accessibility to prevent Escape from reaching other apps while recording."
            showAlert("Input Monitoring", detail: detail)
        } else if CGPreflightListenEventAccess() {
            showAlert("Input Monitoring", detail: "macOS allowed input monitoring, but Voice could not connect the recording shortcut. Quit and reopen Voice.")
        } else {
            showAlert("Input Monitoring is off", detail: shortcutPermissionHelp)
        }
    }

    private func refreshWorkspaceControls() {
        refreshLoginButton()
        errorButton?.isEnabled = lastError != nil
        guard let modelButton, let languagePicker, let transcriptStylePicker else { return }
        let model = try? selectedModel()
        modelButton.title = model?.name ?? "Choose Model…"
        let options = TranscriptionOptions(model: model)
        let language = options.language ?? ""
        if let model, let key = model.languagePreferenceKey {
            configureTranscriptionPicker(languagePicker, key: key, choices: model.languageChoices, selected: language)
        } else {
            let fixedLanguage = options.language.flatMap { Locale(identifier: "en").localizedString(forLanguageCode: $0) }
            let label = fixedLanguage ?? (model == nil ? "No Model Selected" : "Model Default")
            configureTranscriptionPicker(languagePicker, key: nil, choices: [(language, label)], selected: language)
        }
        let showStyle = model?.supportsCohereOptions == true
        transcriptStyleRow?.isHidden = !showStyle
        transcriptStyleDivider?.isHidden = !showStyle
        if showStyle {
            configureTranscriptionPicker(transcriptStylePicker, key: TranscriptionOptions.styleKey,
                                         choices: [("verbatim", "Verbatim + Cleanup"), ("clean", "Clean")],
                                         selected: options.style)
        }
    }

    private func configureTranscriptionPicker(_ picker: NSPopUpButton, key: String?,
                                              choices: [(String, String)], selected: String) {
        picker.removeAllItems()
        for (value, label) in choices {
            picker.addItem(withTitle: label)
            if let key { picker.lastItem?.representedObject = [key, value] }
        }
        picker.selectItem(at: choices.firstIndex { $0.0 == selected } ?? 0)
        picker.target = self
        picker.action = #selector(changeTranscriptionOption(_:))
        picker.isEnabled = key != nil
    }

    @objc private func changeTranscriptionOption(_ sender: NSPopUpButton) {
        guard let choice = sender.selectedItem?.representedObject as? [String], choice.count == 2 else { return }
        guard Settings.standard.set(choice[1], forKey: choice[0]) else {
            if choice[0] == RecordingModelRetention.key {
                let previous = RecordingModelRetention(preference: Settings.standard.string(forKey: choice[0]))
                sender.selectItem(withTitle: previous.title)
            } else {
                refreshWorkspaceControls()
            }
            return
        }
        if choice[0] == RecordingModelRetention.key {
            recognizerCache.setRetention(RecordingModelRetention(preference: choice[1]))
        }
    }

    private func showAlert(_ title: String, detail: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        alert.addButton(withTitle: "OK")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    private func showSaveErrorOnQuit(_ error: Error, audio: URL) {
        terminationTimeoutWork?.cancel()
        showAlert("Recording could not be saved", detail: error.localizedDescription +
            "\nCopy the temporary recording before closing this alert.\n" + audio.path)
    }

    private func reportFailure(_ error: Error, audio: URL) {
        let canRetry = ((try? AVAudioFile(forReading: audio).length) ?? 0) > 0
        let detail = canRetry ? error.localizedDescription + "\n" + audio.path : error.localizedDescription
        showError("Recording could not be saved or transcribed", detail: detail,
                  result: canRetry ? .recoverable : .failure)
    }

    private func showError(_ title: String, detail: String, result: OrbResult = .failure) {
        lastError = title + "\n" + detail
        errorButton?.isEnabled = true
        capsule.showResult(result)
        refreshMenu()
    }

    private func cancelRecording() {
        guard case .recording(let recording) = state else { return }
        meter?.invalidate()
        meter = nil
        capsule.hide()
        enqueueFinish(recording, purpose: .cancelled)
    }

    @objc private func stopAndSaveVoiceNote() {
        guard case .recording(let recording) = state, !terminationRequested else { return }
        stop(recording, failure: nil, saveNote: true)
    }

    private func refreshMenu() {
        let menu = NSMenu()
        @discardableResult
        func item(_ title: String, _ action: Selector?) -> NSMenuItem {
            let entry = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            entry.target = self
            return entry
        }
        switch state {
        case .idle: item("Start Recording", #selector(toggle))
        case .recording:
            item("Stop Recording", #selector(toggle))
            item("Stop & Save Voice Note", #selector(stopAndSaveVoiceNote))
        case .starting(_, .recording, false): item("Opening Microphone…", nil)
        case .starting(_, .recording, true): item("Microphone Still Starting…", nil)
        case .starting(_, .cancelled, _): item("Cancelling Microphone Start…", nil)
        case .starting(_, .quitting, _): item("Quitting…", nil)
        case .stopping: item("Stopping Recording…", nil)
        case .recognizing, .saving: item("Transcribing…", nil)
        }
        item("Open Voice…", #selector(showGeneral))
        item("Set Up Voice…", #selector(openSetup))
        item("History…", #selector(showHistory))
        item("Insights…", #selector(showInsights))
        let models = NSMenu(title: "Models")
        models.delegate = self
        menu.addItem(withTitle: "Models", action: nil, keyEquivalent: "").submenu = models
        modelMenu = models
        if tap == nil { item("Enable Recording Shortcut", #selector(enableShortcut)) }
        if !AXIsProcessTrusted() { item("Enable Auto-Paste", #selector(enablePaste)) }
        if let lastError { item("Copy Last Recording Error", #selector(copyError)).toolTip = lastError }
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Voice", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        statusItem.menu = menu
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === modelMenu else { return }
        fillModelMenu(menu)
    }

    @objc private func showModelChoices(_ sender: NSButton) {
        let menu = NSMenu()
        fillModelMenu(menu)
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.maxY), in: sender)
    }

    private func fillModelMenu(_ menu: NSMenu) {
        menu.removeAllItems()
        let current = selectedModelID()
        do {
            for model in try discoveredModels() {
                let item = menu.addItem(withTitle: model.name, action: #selector(changeModel(_:)),
                                        keyEquivalent: "")
                item.target = self
                item.representedObject = model
                item.state = model.id == current ? .on : .off
                if case .incompatible(let reason) = model.compatibility {
                    item.title += " (Unsupported)"
                    item.toolTip = reason
                }
            }
        } catch {
            let item = menu.addItem(withTitle: "Couldn't load models", action: nil, keyEquivalent: "")
            item.toolTip = error.localizedDescription
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: "Set Up Voice…", action: #selector(openSetup), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Open Model Folder", action: #selector(showModelFolder), keyEquivalent: "").target = self
    }

    @objc private func changeModel(_ sender: NSMenuItem) {
        guard let model = sender.representedObject as? SpeechModel else { return }
        if case .incompatible(let reason) = model.compatibility {
            showAlert("Unsupported model", detail: reason)
            return
        }
        let previous = selectedModelID()
        if selectModel(model), previous != model.id { recognizerCache.invalidate() }
        refreshWorkspaceControls()
    }

    @objc private func showModelFolder() {
        do {
            let folder = try createModelFolder()
            guard NSWorkspace.shared.open(folder) else {
                showAlert("Couldn't open the model folder", detail: folder.path)
                return
            }
        } catch {
            showAlert("Couldn't open the model folder", detail: error.localizedDescription)
        }
    }

    @objc private func enablePaste() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        if AXIsProcessTrustedWithOptions(options) { _ = connectShortcut() }
        refreshMenu()
    }

    private func refreshLoginButton() {
        guard loginButton.isEnabled else { return }
        loginButton.state = SMAppService.mainApp.status == .enabled ? .on : .off
    }

    @objc private func toggleLogin(_ sender: NSButton) {
        let enable = sender.state == .on
        let service = SMAppService.mainApp
        sender.isEnabled = false
        do {
            switch (enable, service.status) {
            case (true, .notRegistered), (true, .notFound): try service.register()
            case (false, .enabled): try service.unregister()
            default: break
            }
            confirmLoginChange(enable, retries: 5)
        } catch {
            confirmLoginChange(enable, retries: 0, failure: error)
        }
    }

    // macOS may still report the old status immediately after a successful request.
    private func confirmLoginChange(_ enable: Bool, retries: Int, failure: Error? = nil) {
        let status = SMAppService.mainApp.status
        let finished = enable ? status == .enabled : status == .notRegistered || status == .requiresApproval
        if !finished, status != .requiresApproval, retries > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                self?.confirmLoginChange(enable, retries: retries - 1)
            }
            return
        }
        loginButton.isEnabled = true
        refreshLoginButton()
        guard !finished else { return }
        if status == .requiresApproval {
            SMAppService.openSystemSettingsLoginItems()
        } else {
            let alert = NSAlert()
            alert.messageText = "Couldn’t change Open at Login"
            alert.informativeText = failure?.localizedDescription ??
                "macOS hasn’t confirmed the change. Check Voice in System Settings → General → Login Items & Extensions."
            alert.addButton(withTitle: "Open Login Items")
            alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
            if alert.runModal() == .alertFirstButtonReturn { SMAppService.openSystemSettingsLoginItems() }
        }
    }

    @objc private func toggleAdaptiveColor(_ sender: NSButton) {
        capsule.adaptiveColorEnabled = sender.state == .on
        if capsule.adaptiveColorEnabled && !RecordingCapsule.hasBackgroundSamplingPermission && !RecordingCapsule.requestBackgroundSamplingPermission() {
            showAlert("Enable Screen Recording", detail: "Allow Voice in System Settings → Privacy & Security → Screen & System Audio Recording, then restart Voice if requested. Voice samples only the area behind the recording indicator while it is visible. Until then, the particles use a contrasting outline.")
        }
    }

    @objc private func copyError() {
        guard let lastError else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(lastError, forType: .string)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if terminationReplySent { return .terminateNow }
        guard !terminationRequested else { return .terminateLater }
        terminationRequested = true
        switch state {
        case .idle:
            return .terminateNow
        case .starting(let id, _, let timedOut):
            state = .starting(id: id, intent: .quitting, timedOut: timedOut)
            refreshMenu()
            scheduleTerminationTimeout()
            return .terminateLater
        case .recording(let recording):
            meter?.invalidate()
            meter = nil
            enqueueFinish(recording, purpose: .terminate)
            scheduleTerminationTimeout()
            return .terminateLater
        case .stopping(let id, let recording, _):
            if case .stopping(_, _, .discard) = state {
                state = .stopping(id: id, recording: recording, purpose: .discard)
            } else {
                state = .stopping(id: id, recording: recording, purpose: .terminate)
            }
            refreshMenu()
            scheduleTerminationTimeout()
            return .terminateLater
        case .saving:
            return .terminateLater
        case .recognizing(let audio, let startedAt, let transcriber):
            transcriber.cancel()
            _ = saveRecording(audio, startedAt: startedAt, failure: CaptureError.closed)
            return .terminateNow
        }
    }

    private func scheduleTerminationTimeout() {
        let timeout = DispatchWorkItem { [weak self] in self?.replyToTermination() }
        terminationTimeoutWork = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.terminationTimeout, execute: timeout)
    }

    private func replyToTermination() {
        guard terminationRequested, !terminationReplySent else { return }
        terminationReplySent = true
        terminationTimeoutWork?.cancel()
        terminationTimeoutWork = nil
        NSApp.reply(toApplicationShouldTerminate: true)
    }

    func applicationWillTerminate(_ notification: Notification) {
        captureStartTimeoutWork?.cancel()
        terminationTimeoutWork?.cancel()
        retentionTimer?.invalidate()
    }
}

@main
struct Voice {
    private struct ImportRequest: Decodable {
        let path: String
        let identity: String
        let seconds: Double
    }

    private static func importNote(_ input: ImportRequest, cache: RecordingRecognizerCache? = nil) throws -> String {
        guard input.seconds.isFinite, !input.identity.isEmpty else {
            throw NSError(domain: "Voice", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid import request"])
        }
        let history = try TranscriptHistory()
        let record = try AudioFileImport.importVoiceNote(URL(fileURLWithPath: input.path),
            identity: input.identity, recordedAt: Date(timeIntervalSince1970: input.seconds),
            history: history, cache: cache)
        let payload: [String: Any] = ["id": record.id, "text": record.displayText, "raw_text": record.rawText,
            "audio_path": record.audioPath.map { history.directory.appendingPathComponent("audio").appendingPathComponent($0).path as Any } ?? NSNull()]
        return String(decoding: try JSONSerialization.data(withJSONObject: payload), as: UTF8.self)
    }

    @MainActor static func main() {
        if CommandLine.arguments.count == 3 && CommandLine.arguments[1] == "--preview-setup" {
            _ = NSApplication.shared
            let view = NSHostingView(rootView: SetupView(setup: VoiceSetup()))
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: view.fittingSize),
                                  styleMask: .borderless, backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: .darkAqua)
            window.contentView = view
            view.layoutSubtreeIfNeeded()
            view.displayIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(1.4))
            guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { exit(1) }
            view.cacheDisplay(in: view.bounds, to: rep)
            guard let png = rep.representation(using: .png, properties: [:]) else { exit(1) }
            do { try png.write(to:URL(fileURLWithPath:CommandLine.arguments[2]),options:.withoutOverwriting) }
            catch { fputs("\(error)\n",stderr); exit(1) }
            return
        }
        if let error = Settings.standard.loadError {
            fputs("Cannot read settings.json or dictionary.txt: \(error.localizedDescription)\n", stderr)
            if CommandLine.arguments.count == 1 { NSAlert(error: error).runModal() }
            exit(1)
        }
        if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--transcribe" {
            do {
                print(try transcribe(URL(fileURLWithPath: CommandLine.arguments[2])))
            } catch {
                fputs("\(error.localizedDescription)\n", stderr)
                exit(1)
            }
            return
        }
        if CommandLine.arguments.dropFirst().first == "--import-voice-notes" {
            let cache = RecordingRecognizerCache(retention: .oneMinute)
            while let line = readLine() {
                autoreleasepool {
                    do {
                        let request = try JSONDecoder().decode(ImportRequest.self, from: Data(line.utf8))
                        print(try importNote(request, cache: cache))
                    } catch {
                        let reply = try? JSONEncoder().encode(["error": error.localizedDescription])
                        print(reply.map { String(decoding: $0, as: UTF8.self) } ?? "{}")
                    }
                    fflush(stdout)
                }
            }
            return
        }
        if CommandLine.arguments.dropFirst().first == "--import-voice-note" {
            guard CommandLine.arguments.count == 5, let seconds = Double(CommandLine.arguments[4]) else {
                fputs("Invalid import request\\n", stderr)
                exit(1)
            }
            do {
                print(try importNote(ImportRequest(path: CommandLine.arguments[2],
                    identity: CommandLine.arguments[3], seconds: seconds)))
            } catch {
                fputs("\\(error.localizedDescription)\\n", stderr)
                exit(1)
            }
            return
        }
        let app = NSApplication.shared
        let delegate = VoiceDelegate()
        app.setActivationPolicy(.accessory)
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}

import AVFoundation
import AppKit
import CoreAudio
import IOKit.hidsystem

enum RecordingChord: String, CaseIterable {
    case leftControl, rightControl, leftOption, rightOption

    private var key: (title: String, code: Int64, mask: Int32) {
        switch self {
        case .leftControl: return ("Fn + Left Control", 59, NX_DEVICELCTLKEYMASK)
        case .rightControl: return ("Fn + Right Control", 62, NX_DEVICERCTLKEYMASK)
        case .leftOption: return ("Fn + Left Option", 58, NX_DEVICELALTKEYMASK)
        case .rightOption: return ("Fn + Right Option", 61, NX_DEVICERALTKEYMASK)
        }
    }

    var title: String { key.title }
    var keyCode: Int64 { key.code }
    var deviceFlag: CGEventFlags { CGEventFlags(rawValue: UInt64(key.mask)) }

    var incompatibleFlags: CGEventFlags {
        let otherType: CGEventFlags = self == .leftControl || self == .rightControl ? .maskAlternate : .maskControl
        let otherSides = Self.allCases.filter { $0 != self }.map(\.deviceFlag)
        return otherSides.reduce([.maskCommand, .maskShift, otherType]) { $0.union($1) }
    }
}

enum RecordingShortcutBinding: Equatable {
    case legacy(RecordingChord)
    case modifiers(flags: UInt64, taps: Int)
    case key(code: UInt16, flags: UInt64, name: String)

    static let relevantModifiers: CGEventFlags = [.maskSecondaryFn, .maskControl, .maskAlternate, .maskShift, .maskCommand]
    static let doubleTapInterval: TimeInterval = 0.45
    static let escape = Self.key(code: 53, flags: 0, name: "Escape")

    init(preference: String?, fallback: Self = .legacy(.leftControl)) {
        if let preference, let chord = RecordingChord(rawValue: preference) {
            self = .legacy(chord)
        } else if let preference {
            let parts = preference.split(separator: ":", maxSplits: 3)
            if parts.count == 3, parts[0] == "modifiers", let flags = UInt64(parts[1]),
               flags != 0, flags & ~Self.relevantModifiers.rawValue == 0,
               let taps = Int(parts[2]), (1...2).contains(taps) {
                self = .modifiers(flags: flags, taps: taps)
                return
            }
            if parts.count == 4, parts[0] == "key", let code = UInt16(parts[1]),
               let flags = UInt64(parts[2]), flags != 0 || (code == 53 && fallback == .escape),
               flags & ~Self.relevantModifiers.rawValue == 0 {
                self = code == 53 && flags == 0 ? .escape : .key(code: code, flags: flags, name: String(parts[3]))
                return
            }
            self = fallback
        } else {
            self = fallback
        }
    }

    func sharesKey(with other: Self) -> Bool {
        switch (self, other) {
        case let (.key(code, flags, _), .key(otherCode, otherFlags, _)):
            return code == otherCode && flags == otherFlags
        case let (.modifiers(flags, _), .modifiers(otherFlags, _)):
            return flags == otherFlags
        case let (.legacy(chord), .modifiers(flags, _)), let (.modifiers(flags, _), .legacy(chord)):
            let type: CGEventFlags = chord == .leftControl || chord == .rightControl ? .maskControl : .maskAlternate
            return flags == type.union(.maskSecondaryFn).rawValue
        default:
            return self == other
        }
    }

    var preference: String {
        switch self {
        case let .legacy(chord): return chord.rawValue
        case let .modifiers(flags, taps): return "modifiers:\(flags):\(taps)"
        case let .key(code, flags, name): return "key:\(code):\(flags):\(name)"
        }
    }

    var title: String {
        switch self {
        case let .legacy(chord):
            return chord.title
        case let .modifiers(flags, taps):
            let name = Self.modifierNames(flags).joined(separator: " + ")
            return taps == 2 ? "\(name) × 2" : name
        case let .key(_, flags, name):
            if self == .escape { return "Escape × 2" }
            return (Self.modifierNames(flags) + [name]).joined(separator: " ")
        }
    }

    private static func modifierNames(_ flags: UInt64) -> [String] {
        let modifier = CGEventFlags(rawValue: flags)
        let labels: [(CGEventFlags, String)] = [
            (.maskSecondaryFn, "Fn"), (.maskControl, "⌃"), (.maskAlternate, "⌥"),
            (.maskShift, "⇧"), (.maskCommand, "⌘")
        ]
        return labels.filter { modifier.contains($0.0) }.map(\.1)
    }
}

// A modifier gesture completes only when all modifiers are released. A normal
// keystroke, or pressing new modifiers during release, invalidates the gesture.
private struct ModifierGesture {
    private enum State {
        case idle
        case holding(peak: CGEventFlags, current: CGEventFlags)
        case blocked
    }

    private var state = State.idle

    mutating func consume(_ type: CGEventType, flags: CGEventFlags, keyCode: Int64) -> CGEventFlags? {
        let current = flags.intersection(RecordingShortcutBinding.relevantModifiers)
        guard type == .flagsChanged, [54, 55, 56, 58, 59, 60, 61, 62, 63].contains(keyCode) else {
            state = current.isEmpty ? .idle : .blocked
            return nil
        }
        switch state {
        case .idle:
            if !current.isEmpty { state = .holding(peak: flags, current: current) }
        case let .holding(peak, previous):
            if current.isEmpty {
                state = .idle
                return peak
            }
            let peakModifiers = peak.intersection(RecordingShortcutBinding.relevantModifiers)
            let added = current.subtracting(previous)
            if !added.isEmpty && previous != peakModifiers {
                state = .blocked
            } else {
                state = .holding(peak: peak.union(flags), current: current)
            }
        case .blocked:
            if current.isEmpty { state = .idle }
        }
        return nil
    }
}

struct RecordingShortcut {
    let binding: RecordingShortcutBinding
    private var keyHeld = false
    private var modifierGesture = ModifierGesture()
    private var previousTap: TimeInterval?

    init(binding: RecordingShortcutBinding) {
        self.binding = binding
    }

    init(preference: String?) {
        self.init(binding: RecordingShortcutBinding(preference: preference))
    }

    init(chord: RecordingChord = .leftControl) {
        self.init(binding: .legacy(chord))
    }

    mutating func reset() {
        keyHeld = false
        modifierGesture = ModifierGesture()
        previousTap = nil
    }

    mutating func consume(_ type: CGEventType, _ event: CGEvent) -> Bool {
        let key = event.getIntegerValueField(.keyboardEventKeycode)
        let flags = event.flags.intersection(RecordingShortcutBinding.relevantModifiers)
        let timestamp = TimeInterval(event.timestamp) / 1_000_000_000

        switch binding {
        case let .key(code, modifiers, _):
            guard key == Int64(code), type == .keyDown || type == .keyUp else {
                if type != .keyUp { previousTap = nil }
                return false
            }
            if type == .keyUp {
                keyHeld = false
                return false
            }
            guard flags.rawValue == modifiers else {
                previousTap = nil
                return false
            }
            guard !keyHeld, event.getIntegerValueField(.keyboardEventAutorepeat) == 0 else { return false }
            keyHeld = true
            return completeTap(at: timestamp, count: binding == .escape ? 2 : 1)
        case let .legacy(chord):
            guard type == .flagsChanged, key == chord.keyCode || key == 63,
                  event.flags.intersection(chord.incompatibleFlags).isEmpty else {
                keyHeld = false
                return false
            }
            if event.flags.contains([.maskSecondaryFn, chord.deviceFlag]) {
                keyHeld = true
                return false
            }
            let shouldToggle = keyHeld
            keyHeld = false
            return shouldToggle
        case let .modifiers(modifiers, taps):
            if type != .flagsChanged { previousTap = nil }
            guard let peak = modifierGesture.consume(type, flags: event.flags, keyCode: key) else { return false }
            guard peak.intersection(RecordingShortcutBinding.relevantModifiers).rawValue == modifiers else {
                previousTap = nil
                return false
            }
            return completeTap(at: timestamp, count: taps)
        }
    }

    private mutating func completeTap(at timestamp: TimeInterval, count: Int) -> Bool {
        if count == 1 { return true }
        if let first = previousTap, timestamp >= first,
           timestamp - first <= RecordingShortcutBinding.doubleTapInterval {
            previousTap = nil
            return true
        }
        previousTap = timestamp
        return false
    }
}

enum RecordingInputError: LocalizedError {
    case formatChanged
    case invalidBuffer

    var errorDescription: String? {
        switch self {
        case .formatChanged: return "Microphone format changed during recording."
        case .invalidBuffer: return "Microphone audio could not be read."
        }
    }
}

struct RecordingInputStatus {
    let level: Float
    let lastBufferAt: TimeInterval
    let error: Error?
}

struct RecordingInputResult {
    let frames: AVAudioFramePosition
    let peak: Float
    let lastBufferAt: TimeInterval
    let captureError: Error?
    let segmentationError: Error?
}

final class RecordingInputSink {
    private static let quietStartSeconds = 14.5
    private static let quietDurationSeconds = 0.3
    private static let maximumSegmentSeconds = 18.0
    private static let minimumQuietRMS = 0.0002
    private static let maximumQuietRMS = 0.008

    private struct State {
        var audioFile: AVAudioFile?
        var segmentFile: AVAudioFile?
        var segmentURL: URL?
        var level: Float = 0
        var peak: Float = 0
        var frames: AVAudioFramePosition = 0
        var segmentFrames: AVAudioFramePosition = 0
        var segmentPeak: Float = 0
        var highestRMS: Double = 0
        var quietFrames: AVAudioFramePosition = 0
        var lastBufferAt = ProcessInfo.processInfo.systemUptime
        var captureError: Error?
        var segmentationError: Error?
        var finished = false
    }

    private let format: AVAudioFormat
    // File imports consume a segment synchronously. Live capture keeps its
    // disk-backed queue so recognition never holds up the microphone tap.
    private let onSamples: ((AVAudioPCMBuffer, TimeInterval) -> Void)?
    private var samples: AVAudioPCMBuffer?
    private let onSegment: (URL, TimeInterval) -> Void
    private let lock = NSLock()
    private var state: State

    init(outputURL: URL?, format: AVAudioFormat,
         onSamples: ((AVAudioPCMBuffer, TimeInterval) -> Void)? = nil, onSegment: @escaping (URL, TimeInterval) -> Void) throws {
        self.format = format
        self.onSamples = onSamples
        self.onSegment = onSegment
        let audioFile = try outputURL.map { try Self.openFile(at: $0, format: format) }
        state = State(audioFile: audioFile)
        do {
            try beginSegment(&state)
        } catch {
            state.segmentationError = error
        }
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        defer { lock.unlock() }
        guard !state.finished, state.captureError == nil, buffer.frameLength > 0 else { return }

        guard Self.matches(buffer.format, format) else {
            state.captureError = RecordingInputError.formatChanged
            return
        }
        guard let channels = buffer.floatChannelData else {
            state.captureError = RecordingInputError.invalidBuffer
            return
        }

        do {
            try state.audioFile?.write(from: buffer)
        } catch {
            state.captureError = error
            return
        }

        let measurements = Self.measure(buffer, channels: channels)
        state.frames += AVAudioFramePosition(buffer.frameLength)
        state.lastBufferAt = ProcessInfo.processInfo.systemUptime
        state.level = max(state.level, Float(measurements.rms))
        state.peak = max(state.peak, measurements.peak)

        guard state.segmentationError == nil else { return }
        do {
            if let samples, let dest = samples.floatChannelData {
                let start = samples.frameLength
                guard buffer.frameLength <= samples.frameCapacity - start else {
                    throw RecordingInputError.invalidBuffer
                }
                samples.frameLength += buffer.frameLength
                for channel in 0..<Int(format.channelCount) {
                    dest[channel].advanced(by: Int(start)).update(from: channels[channel], count: Int(buffer.frameLength))
                }
            } else {
                try state.segmentFile?.write(from: buffer)
            }
        } catch {
            state.segmentationError = error
            state.segmentFile = nil
            if let segmentURL = state.segmentURL { try? FileManager.default.removeItem(at: segmentURL) }
            state.segmentURL = nil
            return
        }

        state.segmentFrames += AVAudioFramePosition(buffer.frameLength)
        state.segmentPeak = max(state.segmentPeak, measurements.peak)
        state.highestRMS = max(state.highestRMS, measurements.rms)
        let quietThreshold = min(Self.maximumQuietRMS, max(Self.minimumQuietRMS, state.highestRMS * 0.15))
        if measurements.rms <= quietThreshold {
            state.quietFrames += AVAudioFramePosition(buffer.frameLength)
        } else {
            state.quietFrames = 0
        }

        let segmentSeconds = Double(state.segmentFrames) / format.sampleRate
        let quietSeconds = Double(state.quietFrames) / format.sampleRate
        let foundPause = segmentSeconds >= Self.quietStartSeconds && quietSeconds >= Self.quietDurationSeconds
        if foundPause || segmentSeconds >= Self.maximumSegmentSeconds {
            closeSegment(&state, startNext: true)
        }
    }

    func status() -> RecordingInputStatus {
        lock.lock()
        defer { lock.unlock() }
        return drainStatus()
    }

    func statusIfAvailable() -> RecordingInputStatus? {
        guard lock.try() else { return nil }
        defer { lock.unlock() }
        return drainStatus()
    }

    private func drainStatus() -> RecordingInputStatus {
        let level = state.level
        state.level = 0
        return RecordingInputStatus(level: level, lastBufferAt: state.lastBufferAt, error: state.captureError)
    }

    func discardPendingAudio() {
        lock.lock()
        defer { lock.unlock() }
        guard !state.finished else { return }
        state.finished = true
        state.audioFile = nil
        discardCurrentSegment(&state)
    }

    func finish() -> RecordingInputResult {
        lock.lock()
        defer { lock.unlock() }
        if !state.finished {
            state.finished = true
            state.audioFile = nil
            if state.segmentationError == nil {
                closeSegment(&state, startNext: false)
            } else {
                discardCurrentSegment(&state)
            }
        }
        return RecordingInputResult(
            frames: state.frames,
            peak: state.peak,
            lastBufferAt: state.lastBufferAt,
            captureError: state.captureError,
            segmentationError: state.segmentationError
        )
    }

    private func beginSegment(_ state: inout State) throws {
        state.segmentFrames = 0
        state.segmentPeak = 0
        state.highestRMS = 0
        state.quietFrames = 0
        // The import decoder delivers at most 4096 frames per call.
        let frames = ceil(format.sampleRate * Self.maximumSegmentSeconds) + 4096
        if onSamples != nil, !format.isInterleaved, format.commonFormat == .pcmFormatFloat32,
           frames * Double(format.channelCount) <= 4 * 1024 * 1024 {
            if samples == nil {
                samples = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames))
            }
            if let samples {
                samples.frameLength = 0
                return
            }
        }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("voice-segment-\(UUID().uuidString.lowercased()).wav")
        state.segmentFile = try Self.openFile(at: url, format: format)
        state.segmentURL = url
    }

    private func closeSegment(_ state: inout State, startNext: Bool) {
        let segmentURL = state.segmentURL
        state.segmentFile = nil
        state.segmentURL = nil
        let start = Double(state.frames - state.segmentFrames) / format.sampleRate
        if let samples, let onSamples, state.segmentPeak > 0 {
            onSamples(samples, start)
        } else if let segmentURL {
            if state.segmentPeak > 0 {
                onSegment(segmentURL, start)
            } else {
                try? FileManager.default.removeItem(at: segmentURL)
            }
        }
        if startNext {
            do {
                try beginSegment(&state)
            } catch {
                state.segmentationError = error
            }
        }
    }

    private func discardCurrentSegment(_ state: inout State) {
        state.segmentFile = nil
        if let segmentURL = state.segmentURL { try? FileManager.default.removeItem(at: segmentURL) }
        state.segmentURL = nil
    }

    private static func openFile(at url: URL, format: AVAudioFormat) throws -> AVAudioFile {
        try AVAudioFile(
            forWriting: url,
            settings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: format.sampleRate,
                AVNumberOfChannelsKey: Int(format.channelCount),
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
            ],
            commonFormat: format.commonFormat,
            interleaved: format.isInterleaved
        )
    }

    private static func matches(_ actual: AVAudioFormat, _ expected: AVAudioFormat) -> Bool {
        actual.sampleRate == expected.sampleRate
            && actual.channelCount == expected.channelCount
            && actual.commonFormat == expected.commonFormat
            && actual.isInterleaved == expected.isInterleaved
    }

    private static func measure(_ buffer: AVAudioPCMBuffer, channels: UnsafePointer<UnsafeMutablePointer<Float>>) -> (rms: Double, peak: Float) {
        var sumSquares = 0.0
        var peak: Float = 0
        var samples = 0
        for channel in 0..<Int(buffer.format.channelCount) {
            for frame in 0..<Int(buffer.frameLength) {
                let sample = channels[channel][frame * buffer.stride]
                guard sample.isFinite else { continue }
                let absolute = abs(sample)
                peak = max(peak, min(1, absolute))
                sumSquares += Double(sample) * Double(sample)
                samples += 1
            }
        }
        return (samples == 0 ? 0 : sqrt(sumSquares / Double(samples)), peak)
    }
}

protocol SegmentRecognizing {
    func recognize(_ pcm: AVAudioPCMBuffer) throws -> RecognizedTranscript
    func recognize(_ audio: URL) throws -> RecognizedTranscript
}

final class OrderedSegmentTranscriber {
    typealias RecognizerFactory = () throws -> SegmentRecognizing

    private let queue = DispatchQueue(label: "voice.segment-recognition", qos: .userInitiated)
    private let cancellationLock = NSLock()
    private let makeRecognizer: RecognizerFactory
    private var ownedAudio: Set<URL> = []
    private var cancelled = false
    private var recognizer: SegmentRecognizing?
    private var result = RecognizedTranscript()
    private var error: Error?

    init(makeRecognizer: @escaping RecognizerFactory) {
        self.makeRecognizer = makeRecognizer
    }

    func prepare() {
        queue.async { [self] in
            guard !isCancelled, recognizer == nil else { return }
            recognizer = try? makeRecognizer()
        }
    }

    func submit(_ audio: URL, at offset: TimeInterval = 0) {
        cancellationLock.lock()
        let shouldSubmit = !cancelled
        if shouldSubmit { ownedAudio.insert(audio) }
        cancellationLock.unlock()
        guard shouldSubmit else {
            try? FileManager.default.removeItem(at: audio)
            return
        }
        queue.async { [self] in
            defer { removeOwnedAudio(audio) }
            guard !isCancelled, error == nil else { return }
            do {
                if recognizer == nil { recognizer = try makeRecognizer() }
                result.append(try recognizer!.recognize(audio), at: offset)
            } catch {
                self.error = error
            }
        }
    }

    func finishRecognition(completion: @escaping (Result<RecognizedTranscript, Error>) -> Void) {
        queue.async { [self] in
            recognizer = nil
            if let error {
                completion(.failure(error))
            } else {
                completion(.success(result))
            }
        }
    }

    func cancel() {
        cancellationLock.lock()
        cancelled = true
        let pendingAudio = Array(ownedAudio)
        ownedAudio.removeAll()
        cancellationLock.unlock()
        for audio in pendingAudio { try? FileManager.default.removeItem(at: audio) }
        queue.async { [self] in recognizer = nil }
    }

    private var isCancelled: Bool {
        cancellationLock.lock()
        defer { cancellationLock.unlock() }
        return cancelled
    }

    private func removeOwnedAudio(_ audio: URL) {
        try? FileManager.default.removeItem(at: audio)
        cancellationLock.lock()
        ownedAudio.remove(audio)
        cancellationLock.unlock()
    }
}


final class ShortcutRecorderButton: NSButton {
    private var binding: RecordingShortcutBinding
    private let onRecordingChanged: (Bool) -> Void
    private let onChange: (RecordingShortcutBinding) -> Bool
    private let allowsEscape: Bool
    private var monitor: Any?
    private var resignObserver: NSObjectProtocol?
    private var modifierGesture = ModifierGesture()
    private var pendingModifier: UInt64?
    private var captureTimer: Timer?

    init(binding: RecordingShortcutBinding, allowsEscape: Bool, onRecordingChanged: @escaping (Bool) -> Void,
         onChange: @escaping (RecordingShortcutBinding) -> Bool) {
        self.binding = binding
        self.allowsEscape = allowsEscape
        self.onRecordingChanged = onRecordingChanged
        self.onChange = onChange
        super.init(frame: .zero)
        target = self
        action = #selector(toggleRecording)
        title = binding.title
        setAccessibilityLabel("Record keyboard shortcut")
        toolTip = allowsEscape
            ? "Press Escape to assign double Escape, or use a modifier once, twice, or with another key."
            : "Press modifiers once or twice, or combine them with another key. Press Escape to cancel."
    }

    required init?(coder: NSCoder) { nil }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow !== window { finishRecording() }
        super.viewWillMove(toWindow: newWindow)
    }

    deinit {
        if let monitor { NSEvent.removeMonitor(monitor) }
        if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
        captureTimer?.invalidate()
    }

    @objc private func toggleRecording() {
        guard monitor == nil else {
            finishRecording()
            return
        }
        guard let window else { return }
        title = "Press shortcut…"
        onRecordingChanged(true)
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged, .leftMouseDown, .rightMouseDown]) {
            [weak self] event in self?.capture(event)
        }
        resignObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification, object: window, queue: nil
        ) { [weak self] _ in
            self?.finishRecording()
        }
        if monitor == nil { finishRecording() }
    }

    private func capture(_ event: NSEvent) -> NSEvent? {
        switch event.type {
        case .leftMouseDown, .rightMouseDown:
            if event.window !== window || !bounds.contains(convert(event.locationInWindow, from: nil)) {
                finishRecording()
            }
            return event
        case .flagsChanged:
            guard let flags = event.cgEvent?.flags,
                  let peak = modifierGesture.consume(.flagsChanged, flags: flags, keyCode: Int64(event.keyCode)) else {
                return nil
            }
            let modifiers = peak.intersection(RecordingShortcutBinding.relevantModifiers).rawValue
            if pendingModifier == modifiers {
                commit(.modifiers(flags: modifiers, taps: 2))
            } else {
                captureTimer?.invalidate()
                pendingModifier = modifiers
                let legacy = RecordingChord.allCases.first {
                    peak.contains([.maskSecondaryFn, $0.deviceFlag])
                        && peak.intersection($0.incompatibleFlags).isEmpty
                }
                let single: RecordingShortcutBinding = legacy.map(RecordingShortcutBinding.legacy)
                    ?? .modifiers(flags: modifiers, taps: 1)
                title = "\(single.title) · Tap again for double"
                let timer = Timer(timeInterval: RecordingShortcutBinding.doubleTapInterval, repeats: false) { [weak self] _ in
                    self?.commit(single)
                }
                captureTimer = timer
                RunLoop.main.add(timer, forMode: .common)
            }
            return nil
        case .keyDown:
            guard let eventFlags = event.cgEvent?.flags else { return nil }
            _ = modifierGesture.consume(.keyDown, flags: eventFlags, keyCode: Int64(event.keyCode))
            captureTimer?.invalidate()
            captureTimer = nil
            pendingModifier = nil
            let flags = eventFlags.intersection(RecordingShortcutBinding.relevantModifiers)
            if event.keyCode == 53, flags.isEmpty {
                if allowsEscape && !event.isARepeat {
                    commit(.escape)
                } else {
                    finishRecording()
                }
                return nil
            }
            guard !event.isARepeat, !flags.isEmpty else {
                title = "Use a modifier + key"
                return nil
            }
            commit(.key(code: event.keyCode, flags: flags.rawValue, name: Self.keyName(event)))
            return nil
        default:
            return event
        }
    }

    private func commit(_ updated: RecordingShortcutBinding) {
        finishRecording()
        if onChange(updated) {
            binding = updated
            title = updated.title
        }
    }

    private func finishRecording() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
        monitor = nil
        resignObserver = nil
        modifierGesture = ModifierGesture()
        captureTimer?.invalidate()
        captureTimer = nil
        pendingModifier = nil
        title = binding.title
        onRecordingChanged(false)
    }

    private static func keyName(_ event: NSEvent) -> String {
        switch event.keyCode {
        case 36: return "Return"
        case 48: return "Tab"
        case 49: return "Space"
        case 51: return "Delete"
        case 53: return "Escape"
        case 123: return "←"
        case 124: return "→"
        case 125: return "↓"
        case 126: return "↑"
        default:
            guard let characters = event.charactersIgnoringModifiers, !characters.isEmpty,
                  !characters.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
                return "Key \(event.keyCode)"
            }
            if let value = characters.unicodeScalars.first?.value, (0xF704...0xF726).contains(value) {
                return "F\(value - 0xF704 + 1)"
            }
            return characters.uppercased()
        }
    }
}


enum RecordingMicrophone {
    private static let uidKey = "voice.recordingMicrophoneUID"
    private static let nameKey = "voice.recordingMicrophoneName"

    struct Device: Equatable {
        let id: AudioDeviceID
        let uid: String
        let name: String
    }

    static var selectedUID: String? { Settings.standard.string(forKey: uidKey) }
    static var selectedName: String? { Settings.standard.string(forKey: nameKey) }

    static func select(_ device: Device?) -> Bool {
        Settings.standard.update([uidKey: device?.uid, nameKey: device?.name])
    }

    static func availableDevices() -> [Device] {
        var address = property(kAudioHardwarePropertyDevices)
        let system = AudioObjectID(kAudioObjectSystemObject)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr else { return [] }
        let idSize = MemoryLayout<AudioDeviceID>.stride
        guard Int(size) >= idSize else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / idSize)
        let status = ids.withUnsafeMutableBytes { buffer in
            AudioObjectGetPropertyData(system, &address, 0, nil, &size, buffer.baseAddress!)
        }
        guard status == noErr else { return [] }

        return ids.prefix(Int(size) / idSize).compactMap { id in
            var streams = property(kAudioDevicePropertyStreams, scope: kAudioDevicePropertyScopeInput)
            var streamSize: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(id, &streams, 0, nil, &streamSize) == noErr,
                  streamSize > 0,
                  let uid = stringProperty(kAudioDevicePropertyDeviceUID, of: id),
                  let name = stringProperty(kAudioObjectPropertyName, of: id) else { return nil }
            return Device(id: id, uid: uid, name: name)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    static func apply(to engine: AVAudioEngine) throws {
        guard let uid = selectedUID else { return }
        guard let device = availableDevices().first(where: { $0.uid == uid }) else {
            throw SelectionError.disconnected(selectedName ?? "Selected microphone")
        }
        let audioUnit = engine.inputNode.auAudioUnit
        do {
            try audioUnit.setDeviceID(device.id)
        } catch {
            throw SelectionError.cannotUse(device.name)
        }
        guard audioUnit.deviceID == device.id else { throw SelectionError.cannotUse(device.name) }
    }

    private static func property(
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
    }

    private static func stringProperty(_ selector: AudioObjectPropertySelector, of id: AudioDeviceID) -> String? {
        var address = property(selector)
        var result: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout.size(ofValue: result))
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &result) == noErr else { return nil }
        return result?.takeRetainedValue() as String?
    }

    private enum SelectionError: LocalizedError {
        case disconnected(String)
        case cannotUse(String)

        var errorDescription: String? {
            switch self {
            case .disconnected(let name):
                return "\(name) is disconnected. Reconnect it or choose another microphone in Voice settings."
            case .cannotUse(let name):
                return "Voice couldn't open \(name). Choose another microphone in Voice settings."
            }
        }
    }
}

final class MicrophonePicker: NSPopUpButton, NSMenuDelegate {
    private static let deviceQueue = DispatchQueue(label: "local.voice.microphone-list", qos: .userInitiated)
    private var isRefreshing = false
    private var devices: [RecordingMicrophone.Device]?

    override init(frame frameRect: NSRect, pullsDown flag: Bool) {
        super.init(frame: frameRect, pullsDown: flag)
        target = self
        action = #selector(updateChoice)
        setAccessibilityLabel("Recording microphone")
        menu?.delegate = self
        menu?.autoenablesItems = false
        rebuildMenu()
        refreshDevices()
    }

    required init?(coder: NSCoder) { nil }

    func menuNeedsUpdate(_ menu: NSMenu) {
        refreshDevices()
    }

    @objc private func updateChoice() {
        let choice = selectedItem?.representedObject as? RecordingMicrophone.Device
        if !RecordingMicrophone.select(choice) { refreshDevices() }
    }

    private func refreshDevices() {
        guard !isRefreshing else { return }
        isRefreshing = true
        Self.deviceQueue.async { [weak self] in
            let devices = RecordingMicrophone.availableDevices()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.isRefreshing = false
                guard self.devices != devices else { return }
                self.devices = devices
                self.rebuildMenu()
            }
        }
    }

    private func rebuildMenu() {
        guard let menu else { return }
        menu.removeAllItems()
        addItem(withTitle: "System Default")
        selectItem(at: 0)
        let preferredUID = RecordingMicrophone.selectedUID

        for device in devices ?? [] {
            var title = device.name
            var suffix = 2
            while item(withTitle: title) != nil {
                title = "\(device.name) (\(suffix))"
                suffix += 1
            }
            addItem(withTitle: title)
            let item = item(withTitle: title)
            item?.representedObject = device
            if device.uid == preferredUID { select(item) }
        }
        guard preferredUID != nil, indexOfSelectedItem == 0 else { return }
        let name = RecordingMicrophone.selectedName ?? "Selected microphone"
        let title = devices == nil ? name : name + " (Disconnected)"
        addItem(withTitle: title)
        item(withTitle: title)?.isEnabled = false
        selectItem(withTitle: title)
    }
}

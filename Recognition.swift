import AVFoundation
import AppKit
import Transcribe

enum AudioFileImport {
    static func transcribe(
        _ source: URL,
        using model: SpeechModel,
        dictionary: PersonalDictionary,
        history: TranscriptHistory
    ) throws -> TranscriptRecord {
        let securityScope = source.startAccessingSecurityScopedResource()
        defer { if securityScope { source.stopAccessingSecurityScopedResource() } }

        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("voice-import-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: scratch) }

        guard try source.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw ImportError.invalidFile
        }
        let copy = scratch.appendingPathComponent("recording.wav")
        let options = TranscriptionOptions(model: model)
        let start = Date()
        let saveAudio = AudioRetentionPolicy.current != .neverSave
        let (transcript, duration) = try recognize(source, using: model, options: options,
                                                   compactAudioURL: saveAudio ? copy : nil,
                                                   compactFormat: true)
        let display = cleanDictation(transcript.text, dictionary: dictionary)
        guard !display.isEmpty else { throw ImportError.noSpeech }
        return try history.save(audioURL: saveAudio ? copy : nil, audioFormat: "wav",
                                rawText: transcript.text, displayText: display,
                                measurement: DictationMeasurement(duration: duration,
                                    latency: Date().timeIntervalSince(start), modelID: model.id),
                                words: transcript.words, options: options, source: "imported")
    }

    static func importVoiceNote(_ audio: URL, identity: String, recordedAt: Date,
                                history: TranscriptHistory, cache: RecordingRecognizerCache? = nil) throws -> TranscriptRecord {
        if let existing = try history.record(sourceIdentity: identity) { return existing }
        let model = try selectedModel()
        let dictionary = try PersonalDictionary(source: Settings.standard.dictionarySource)
        let options = TranscriptionOptions(model: model)
        let start = Date()
        let (transcript, duration) = try recognize(audio, using: model, options: options, cache: cache)
        guard !transcript.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ImportError.noSpeech
        }
        let display = dictionary.applying(to: transcript.text)
        return try history.save(audioURL: audio, rawText: transcript.text, displayText: display,
                                dateRaw: recordedAt, measurement: DictationMeasurement(
                                    duration: duration, latency: Date().timeIntervalSince(start), modelID: model.id),
                                words: transcript.words, options: options, source: "iphone", sourceIdentity: identity)
    }

    static func retranscribe(
        _ sources: [URL], using model: SpeechModel, dictionary: PersonalDictionary
    ) throws -> (raw: String, display: String, words: [TranscriptWord], options: TranscriptionOptions) {
        let options = TranscriptionOptions(model: model)
        let transcript = try recognize(sources, using: model, options: options)
        let display = cleanDictation(transcript.text, dictionary: dictionary)
        guard !display.isEmpty else { throw ImportError.noSpeech }
        return (transcript.text, display, transcript.words, options)
    }

    static func wordTimestamps(_ sources: [URL], using model: SpeechModel) throws -> [TranscriptWord] {
        let options = TranscriptionOptions(model: model, timestamps: true)
        let words = try recognize(sources, using: model, options: options).words
        guard !words.isEmpty else { throw ImportError.noTimestamps }
        return words
    }

    private static func recognize(_ sources: [URL], using model: SpeechModel,
                                  options: TranscriptionOptions) throws -> RecognizedTranscript {
        var transcript = RecognizedTranscript()
        var offset: TimeInterval = 0
        for source in sources {
            let (fragment, duration) = try recognize(source, using: model, options: options)
            transcript.append(fragment, at: offset)
            offset += duration
        }
        return transcript
    }

    private static func recognize(_ url: URL, using model: SpeechModel,
                                  options: TranscriptionOptions, compactAudioURL: URL? = nil,
                                  compactFormat: Bool = false, cache: RecordingRecognizerCache? = nil) throws -> (RecognizedTranscript, TimeInterval) {
        var audioRef: ExtAudioFileRef?
        try checkAudioStatus(ExtAudioFileOpenURL(url as CFURL, &audioRef))
        guard let audio = audioRef else { throw ImportError.invalidFile }
        defer { ExtAudioFileDispose(audio) }

        var sourceFormat = AudioStreamBasicDescription()
        var formatSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        try checkAudioStatus(ExtAudioFileGetProperty(audio, kExtAudioFileProperty_FileDataFormat, &formatSize, &sourceFormat))
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: compactFormat ? sampleRate : sourceFormat.mSampleRate,
                                         channels: compactFormat ? 1 : sourceFormat.mChannelsPerFrame, interleaved: false),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096) else {
            throw ImportError.invalidFile
        }
        var clientFormat = format.streamDescription.pointee
        try checkAudioStatus(ExtAudioFileSetProperty(audio, kExtAudioFileProperty_ClientDataFormat, formatSize, &clientFormat))

        var recognizer: SegmentRecognizing?
        var transcript = RecognizedTranscript()
        var transcriptionError: Error?
        func consume(_ offset: TimeInterval, _ run: (SegmentRecognizing) throws -> RecognizedTranscript) {
            guard transcriptionError == nil else { return }
            do {
                if recognizer == nil {
                    recognizer = try cache?.acquire(model: model, options: options)
                        ?? SpeechRecognitionSession(model: model, options: options)
                }
                if let recognizer { transcript.append(try run(recognizer), at: offset) }
            } catch {
                transcriptionError = error
            }
        }
        let sink = try RecordingInputSink(outputURL: compactAudioURL, format: format, onSamples: { pcm, offset in
            consume(offset) { try $0.recognize(convertSegment(pcm)) }
        }) { segment, offset in
            defer { try? FileManager.default.removeItem(at: segment) }
            consume(offset) { try $0.recognize(segment) }
        }

        defer { sink.discardPendingAudio() }
        while true {
            var frames = buffer.frameCapacity
            buffer.frameLength = frames
            try checkAudioStatus(ExtAudioFileRead(audio, &frames, buffer.mutableAudioBufferList))
            if frames == 0 { break }
            buffer.frameLength = frames
            sink.append(buffer)
            if let transcriptionError { throw transcriptionError }
            if let error = sink.status().error { throw error }
        }
        let result = sink.finish()
        if let error = transcriptionError ?? result.captureError ?? result.segmentationError { throw error }

        return (transcript, Double(result.frames) / format.sampleRate)
    }

    private static func checkAudioStatus(_ status: OSStatus) throws {
        if status != noErr { throw ImportError.decoder(status) }
    }

    private enum ImportError: LocalizedError {
        case invalidFile, noSpeech, noTimestamps
        case decoder(OSStatus)

        var errorDescription: String? {
            switch self {
            case .invalidFile: return "Choose a readable audio file."
            case .noSpeech: return "Voice couldn't recognize speech in this file."
            case .noTimestamps: return "The model returned no word timestamps for this recording."
            case .decoder(let status): return "This audio couldn't be decoded (error \(status))."
            }
        }
    }
}

let defaultModelFilename = "cohere-transcribe-2.0-Q8_0.gguf"
private let japaneseModelStem = "fun-asr-mlt-nano-2512"
private let sampleRate = 16_000.0
private let selectedModelKey = "selectedModelID"

enum ModelCompatibility: Equatable {
    case compatible
    case incompatible(String)
}

struct SpeechModel: Identifiable, Equatable {
    let id: String
    let name: String
    let url: URL
    let compatibility: ModelCompatibility
    let languageHint: String?
    let supportsCohereOptions: Bool
    var isMultilingualFunASR = false

    var supportsWordTimestamps: Bool { supportsCohereOptions }

    var languagePreferenceKey: String? {
        if supportsCohereOptions { return TranscriptionOptions.languageKey }
        if isMultilingualFunASR { return TranscriptionOptions.funASRLanguageKey }
        return nil
    }

    var languageChoices: [(String, String)] {
        if isMultilingualFunASR { return TranscriptionOptions.funASRLanguages }
        return supportsCohereOptions ? TranscriptionOptions.languages : []
    }
}

struct TranscriptionOptions: Equatable {
    static let styleKey = "cohereTranscriptStyle"
    static let languageKey = "cohereLanguage"
    static let funASRLanguageKey = "funASRLanguage"
    static let timestampsKey = "cohereWordTimestamps"
    static let languages = [
        ("", "Automatic"), ("ja", "Japanese"), ("en", "English"), ("fr", "French"),
        ("de", "German"), ("it", "Italian"), ("es", "Spanish"), ("pt", "Portuguese"),
        ("el", "Greek"), ("nl", "Dutch"), ("pl", "Polish"), ("zh", "Mandarin Chinese"),
        ("ko", "Korean"), ("vi", "Vietnamese"), ("ar", "Arabic"),
    ]

    static let funASRLanguages: [(String, String)] = {
        let codes = "zh en yue ja ko vi id th ms tl ar hi bg hr cs da nl et fi el hu ga lv lt mt pl pt ro sk sl sv"
        let locale = Locale(identifier: "en")
        let choices = codes.split(separator: " ").map(String.init).map { code in
            let name = code == "tl" ? "Filipino" : locale.localizedString(forLanguageCode: code) ?? code
            return (code, name)
        }
        return [("", "Automatic")] + choices.sorted { $0.1 < $1.1 }
    }()

    let modelName: String?
    let verbatim: Bool
    let language: String?
    let timestamps: Bool

    var style: String { verbatim ? "verbatim" : "clean" }

    init(model: SpeechModel?, defaults: Settings = .standard, timestamps: Bool? = nil) {
        modelName = model?.url.lastPathComponent
        verbatim = model?.supportsCohereOptions == true && defaults.string(forKey: Self.styleKey) != "clean"
        self.timestamps = model?.supportsWordTimestamps == true && (timestamps ?? defaults.bool(forKey: Self.timestampsKey))
        if let model, let key = model.languagePreferenceKey,
           let hint = defaults.string(forKey: key), model.languageChoices.contains(where: { $0.0 == hint }) {
            language = hint.isEmpty ? nil : hint
        } else {
            language = model?.languageHint
        }
    }
}

struct TranscriptWord: Codable, Equatable {
    let start: TimeInterval
    let end: TimeInterval
    let text: String
}

struct RecognizedTranscript {
    var text = ""
    var words: [TranscriptWord] = []

    mutating func append(_ fragment: RecognizedTranscript, at offset: TimeInterval) {
        guard !fragment.text.isEmpty else { return }
        if !text.isEmpty { text += " " }
        text += fragment.text
        words += fragment.words.map {
            TranscriptWord(start: $0.start + offset, end: $0.end + offset, text: $0.text)
        }
    }
}

struct RecognitionError: LocalizedError {
    let errorDescription: String?

    init(_ message: String) {
        errorDescription = message
    }
}

func modelFolderURL() -> URL {
    voiceRoot
        .appendingPathComponent("models", isDirectory: true)
}

func createModelFolder() throws -> URL {
    let folder = modelFolderURL()
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder
}

func discoveredModels() throws -> [SpeechModel] {
    let folder = try createModelFolder()
    let files = try FileManager.default.contentsOfDirectory(
        at: folder, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles])
    let sorted = files.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    return try sorted.compactMap { try localModel(at: $0) }
}

private func localModel(at file: URL) throws -> SpeechModel? {
    guard (try file.resourceValues(forKeys: [.isRegularFileKey])).isRegularFile == true else { return nil }
    let compatibility: ModelCompatibility
    let architecture: String?
    if file.pathExtension.lowercased() != "gguf" {
        architecture = nil
        compatibility = .incompatible("Choose a GGUF file for a supported speech recognition model.")
    } else if let detectedArchitecture = try? ggufArchitecture(at: file) {
        architecture = detectedArchitecture
        if supportedSpeechArchitectures.contains(detectedArchitecture) {
            compatibility = .compatible
        } else {
            compatibility = .incompatible("The model architecture \(detectedArchitecture) isn't supported for speech recognition.")
        }
    } else {
        architecture = nil
        compatibility = .incompatible("Couldn't read the model information in the GGUF file.")
    }
    let filename = file.lastPathComponent
    let stem = file.deletingPathExtension().lastPathComponent.lowercased()
    let name: String
    let languageHint: String?
    let isMultilingualFunASR = architecture == "funasr_nano"
        && (stem == japaneseModelStem || stem.hasPrefix(japaneseModelStem + "-"))
    if architecture == "parakeet", filename == "parakeet-unified-en-0.6b-Q8_0.gguf" {
        name = "Parakeet Unified EN 0.6B"
        languageHint = "en"
    } else if isMultilingualFunASR {
        let quantization = file.deletingPathExtension().lastPathComponent.dropFirst(japaneseModelStem.count)
        name = "Fun-ASR-MLT-Nano-2512\(quantization)"
        languageHint = "ja"
    } else {
        name = filename
        languageHint = nil
    }
    return SpeechModel(id: filename, name: name, url: file,
                       compatibility: compatibility, languageHint: languageHint,
                       supportsCohereOptions: architecture == "cohere_v2",
                       isMultilingualFunASR: isMultilingualFunASR)
}

func selectedModelID() -> String {
    Settings.standard.string(forKey: selectedModelKey) ?? defaultModelFilename
}

func selectedModel(id savedID: String = selectedModelID()) throws -> SpeechModel {
    let url = modelFolderURL().appendingPathComponent(savedID).standardizedFileURL
    guard url.deletingLastPathComponent().path == modelFolderURL().standardizedFileURL.path,
          let model = try? localModel(at: url) else {
        throw RecognitionError("Couldn't find the selected model. Check the model folder and choose a model.")
    }
    guard model.compatibility == .compatible else {
        throw RecognitionError("The selected model doesn't support speech recognition. Choose a different model.")
    }
    return model
}

func selectModel(_ model: SpeechModel) -> Bool {
    guard model.compatibility == .compatible else { return false }
    return Settings.standard.set(model.id, forKey: selectedModelKey)
}

private let supportedSpeechArchitectures: Set<String> = [
    "parakeet", "cohere_asr", "cohere_v2", "canary", "qwen3_asr", "voxtral", "voxtral_realtime", "canary_qwen",
    "whisper", "moonshine", "moonshine_streaming", "sensevoice", "funasr_nano", "gigaam",
    "granite_speech", "granite_speech_nar", "granite_speech5_ctc", "medasr", "moss",
]

enum RecordingModelRetention: String, CaseIterable {
    static let key = "recordingModelRetention"

    case immediately, oneMinute, fiveMinutes, fifteenMinutes, oneHour, never

    init(preference: String?) {
        self = preference.flatMap(Self.init(rawValue:)) ?? .fiveMinutes
    }

    private var policy: (title: String, seconds: TimeInterval?) {
        switch self {
        case .immediately: return ("Immediately", 0)
        case .oneMinute: return ("After 1 Minute", 60)
        case .fiveMinutes: return ("After 5 Minutes", 300)
        case .fifteenMinutes: return ("After 15 Minutes", 900)
        case .oneHour: return ("After 1 Hour", 3600)
        case .never: return ("Never", nil)
        }
    }

    var title: String { policy.title }
    var idleSeconds: TimeInterval? { policy.seconds }
}

final class RecordingRecognizerCache {
    private struct Key: Equatable {
        let model: SpeechModel
        let options: TranscriptionOptions
        let modificationDate: Date?
        let fileSize: Int?
    }

    private struct IdleRecognizer {
        let key: Key
        let recognizer: SegmentRecognizing
        let releasedAt: DispatchTime
    }

    private let queue = DispatchQueue(label: "voice.recording-model-cache", qos: .utility)
    private var retention: RecordingModelRetention
    private var idle: IdleRecognizer?
    private var generation = 0
    private var expiry: DispatchWorkItem?

    init(retention: RecordingModelRetention) {
        self.retention = retention
    }

    func acquire(model: SpeechModel, options: TranscriptionOptions) throws -> SegmentRecognizing {
        let file = try model.url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        let key = Key(model: model, options: options, modificationDate: file.contentModificationDate,
                      fileSize: file.fileSize)
        let (cached, loanGeneration) = queue.sync {
            expireIfNeeded()
            let cached = idle.flatMap { $0.key == key ? $0.recognizer : nil }
            clearIdle()
            generation += 1
            return (cached, generation)
        }
        let recognizer = try cached ?? SpeechRecognitionSession(model: model, options: options)
        return Loan(recognizer) { [weak self] recognizer in
            guard let self else { return }
            self.queue.async {
                guard self.generation == loanGeneration, self.retention != .immediately else { return }
                self.idle = IdleRecognizer(key: key, recognizer: recognizer, releasedAt: .now())
                self.scheduleExpiry()
            }
        }
    }

    func setRetention(_ retention: RecordingModelRetention) {
        queue.async { [self] in
            self.retention = retention
            scheduleExpiry()
        }
    }

    func invalidate() {
        queue.async { [self] in
            generation += 1
            clearIdle()
        }
    }

    private func scheduleExpiry() {
        expiry?.cancel()
        expiry = nil
        expireIfNeeded()
        guard let idle, let idleSeconds = retention.idleSeconds else { return }
        let work = DispatchWorkItem { [weak self] in self?.expireIfNeeded() }
        expiry = work
        queue.asyncAfter(deadline: idle.releasedAt + idleSeconds, execute: work)
    }

    private func expireIfNeeded() {
        guard let idle, let idleSeconds = retention.idleSeconds,
              DispatchTime.now() >= idle.releasedAt + idleSeconds else { return }
        clearIdle()
    }

    private func clearIdle() {
        expiry?.cancel()
        expiry = nil
        idle = nil
    }

    private final class Loan: SegmentRecognizing {
        private let recognizer: SegmentRecognizing
        private let returnRecognizer: (SegmentRecognizing) -> Void
        private var canReuse = true

        init(_ recognizer: SegmentRecognizing, returnRecognizer: @escaping (SegmentRecognizing) -> Void) {
            self.recognizer = recognizer
            self.returnRecognizer = returnRecognizer
        }

        deinit {
            if canReuse { returnRecognizer(recognizer) }
        }

        func recognize(_ pcm: AVAudioPCMBuffer) throws -> RecognizedTranscript {
            do { return try recognizer.recognize(pcm) }
            catch { canReuse = false; throw error }
        }

        func recognize(_ audio: URL) throws -> RecognizedTranscript {
            do {
                return try recognizer.recognize(audio)
            } catch {
                canReuse = false
                throw error
            }
        }
    }
}

// nil represents only a decoder output limit. Other errors propagate unchanged.
// Work in sample indices so odd-length splits neither duplicate nor drop a frame.
func recognizeBounded(_ frames: Int32, run: (Int32, Int32) throws -> RecognizedTranscript?) throws -> RecognizedTranscript {
    func part(_ start: Int32, _ count: Int32) throws -> RecognizedTranscript {
        if let result = try run(start, count) { return result }
        guard count >= Int32(2 * sampleRate) else {
            throw RecognitionError("Couldn't transcribe the audio (error 18).")
        }
        let half = count / 2
        var left = try part(start, half)
        left.append(try part(start + half, count - half), at: Double(half) / sampleRate)
        return left
    }
    return try part(0, frames)
}

final class SpeechRecognitionSession: SegmentRecognizing {
    private let session: OpaquePointer
    private let options: TranscriptionOptions
    private let supportsCohereOptions: Bool

    init(model: SpeechModel, options: TranscriptionOptions? = nil) throws {
        guard model.compatibility == .compatible else {
            throw RecognitionError("The selected model format doesn't support speech recognition.")
        }
        guard FileManager.default.fileExists(atPath: model.url.path) else {
            throw RecognitionError("Couldn't find the selected model in the model folder.")
        }

        var session: OpaquePointer?
        let openStatus = transcribe_open(model.url.path, nil, nil, &session)
        guard openStatus.rawValue == 0, let session else {
            throw RecognitionError("Couldn't open the model (error \(openStatus.rawValue)).")
        }
        self.session = session
        self.options = options ?? TranscriptionOptions(model: model)
        supportsCohereOptions = model.supportsCohereOptions
    }

    deinit {
        transcribe_session_free(session)
    }

    func recognize(_ audio: URL) throws -> RecognizedTranscript {
        try recognize(recognitionAudio(audio))
    }

    func recognize(_ pcm: AVAudioPCMBuffer) throws -> RecognizedTranscript {
        guard let samples = pcm.floatChannelData?[0] else {
            throw RecognitionError("Couldn't read the converted audio.")
        }
        return try withExtendedLifetime(pcm) {
            try recognizeBounded(Int32(pcm.frameLength)) { start, count in
                try recognizeSamples(samples.advanced(by: Int(start)), count)
            }
        }
    }

    private func recognizeSamples(_ samples: UnsafeMutablePointer<Float>, _ frameCount: Int32) throws -> RecognizedTranscript? {
        var params = transcribe_run_params()
        transcribe_run_params_init(&params)
        if supportsCohereOptions {
            params.transcript_style = options.verbatim
                ? TRANSCRIBE_TRANSCRIPT_STYLE_VERBATIM : TRANSCRIBE_TRANSCRIPT_STYLE_CLEAN
        }
        params.timestamps = options.timestamps ? TRANSCRIBE_TIMESTAMPS_WORD : TRANSCRIBE_TIMESTAMPS_NONE
        let status: transcribe_status
        if let language = options.language {
            status = language.withCString { hint in
                params.language = hint
                return transcribe_run(session, samples, frameCount, &params)
            }
        } else if supportsCohereOptions || options.timestamps {
            status = transcribe_run(session, samples, frameCount, &params)
        } else {
            status = transcribe_run(session, samples, frameCount, nil)
        }
        if status == TRANSCRIBE_ERR_OUTPUT_TRUNCATED { return nil }
        guard status.rawValue == 0, let output = transcribe_full_text(session) else {
            throw RecognitionError("Couldn't transcribe the audio (error \(status.rawValue)).")
        }
        let text = String(cString: output).trimmingCharacters(in: .whitespacesAndNewlines)
        let words: [TranscriptWord] = (0..<max(0, transcribe_n_words(session))).compactMap { index in
            guard options.timestamps else { return nil }
            var word = transcribe_word()
            transcribe_word_init(&word)
            guard transcribe_get_word(session, index, &word).rawValue == 0,
                  let label = word.text, word.t0_ms >= 0, word.t1_ms >= word.t0_ms else { return nil }
            return TranscriptWord(start: Double(word.t0_ms) / 1000, end: Double(word.t1_ms) / 1000,
                                  text: String(cString: label))
        }
        return RecognizedTranscript(text: text, words: words)
    }
}

func transcribe(_ audio: URL, using selected: SpeechModel? = nil) throws -> String {
    let model = try selected ?? selectedModel()
    let text = try SpeechRecognitionSession(model: model).recognize(audio).text
    guard !text.isEmpty else {
        throw RecognitionError("Transcription returned no text.")
    }
    return text
}

func ggufArchitecture(at url: URL) throws -> String? {
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }
    let prefix = try handle.read(upToCount: 4 * 1024) ?? Data()
    var reader = GGUFMetadataReader(data: prefix)
    do {
        return try reader.architecture()
    } catch {
        guard prefix.count == 4 * 1024 else { throw error }
        // Some models put large metadata fields before general.architecture.
        try handle.seek(toOffset: 0)
        reader = GGUFMetadataReader(data: try handle.read(upToCount: 16 * 1024 * 1024) ?? Data())
        return try reader.architecture()
    }
}

private struct GGUFMetadataReader {
    let data: Data
    var offset = 0

    mutating func architecture() throws -> String? {
        guard try uint32() == 0x46554747 else { return nil }
        let version = try uint32()
        guard (2...3).contains(version) else { return nil }
        let tensorCount = try uint64()
        let metadataCount = try uint64()
        guard tensorCount < 10_000_000, metadataCount < 100_000 else { return nil }
        for _ in 0..<metadataCount {
            let key = try string()
            let type = try uint32()
            if key == "general.architecture", type == 8 { return try string() }
            try skipValue(type)
        }
        return nil
    }

    mutating func skipValue(_ type: UInt32) throws {
        switch type {
        case 0, 1, 7: try skip(1)
        case 2, 3: try skip(2)
        case 4, 5, 6: try skip(4)
        case 8: _ = try string()
        case 9:
            let elementType = try uint32()
            let count = try uint64()
            guard count <= 10_000_000 else { throw RecognitionError("GGUF metadata is too large.") }
            guard elementType != 9 else { throw RecognitionError("Nested GGUF metadata arrays are invalid.") }
            for _ in 0..<count { try skipValue(elementType) }
        case 10, 11, 12: try skip(8)
        default: throw RecognitionError("GGUF contains an unknown metadata type.")
        }
    }

    mutating func string() throws -> String {
        let length = try uint64()
        guard length <= 1_048_576, length <= UInt64(data.count - offset) else {
            throw RecognitionError("GGUF metadata is truncated.")
        }
        let bytes = data[offset..<(offset + Int(length))]
        offset += Int(length)
        guard let value = String(data: bytes, encoding: .utf8) else {
            throw RecognitionError("GGUF metadata is not valid UTF-8.")
        }
        return value
    }

    mutating func uint32() throws -> UInt32 { try integer() }
    mutating func uint64() throws -> UInt64 { try integer() }

    private mutating func integer<T: FixedWidthInteger>() throws -> T {
        let start = offset
        try skip(MemoryLayout<T>.size)
        return data.withUnsafeBytes { T(littleEndian: $0.loadUnaligned(fromByteOffset: start, as: T.self)) }
    }

    mutating func skip(_ count: Int) throws {
        guard count <= data.count - offset else {
            throw RecognitionError("GGUF metadata is truncated.")
        }
        offset += count
    }
}

private func recognitionAudio(_ url: URL) throws -> AVAudioPCMBuffer {
    let file = try AVAudioFile(forReading: url)
    guard file.length > 0 else { throw RecognitionError("The recording is empty.") }
    return try convertedAudio(format: file.processingFormat, frames: file.length) { input, count in
        try file.read(into: input, frameCount: count)
    }
}

private func convertSegment(_ buffer: AVAudioPCMBuffer) throws -> AVAudioPCMBuffer {
    // Match the old 16-bit WAV intermediate, without writing the segment to disk.
    guard let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: buffer.format.sampleRate,
                     channels: buffer.format.channelCount, interleaved: false),
          let converter = AVAudioConverter(from: buffer.format, to: format),
          let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: buffer.frameLength),
          let source = pcm.int16ChannelData else { throw RecognitionError("Invalid segment format.") }
    try converter.convert(to: pcm, from: buffer)
    var position = 0
    return try convertedAudio(format: format, frames: Int64(pcm.frameLength)) { input, count in
        guard let channels = input.int16ChannelData else { throw RecognitionError("Invalid segment data.") }
        input.frameLength = count
        for i in 0..<Int(format.channelCount) {
            channels[i].update(from: source[i].advanced(by: position), count: Int(count))
        }
        position += Int(count)
    }
}

private func convertedAudio(format sourceFormat: AVAudioFormat, frames framesTotal: Int64,
                            read: @escaping (AVAudioPCMBuffer, AVAudioFrameCount) throws -> Void) throws -> AVAudioPCMBuffer {
    var position: Int64 = 0
    let capacity = ceil(Double(framesTotal) * sampleRate / sourceFormat.sampleRate) + 1024
    guard framesTotal <= Int64(Int32.max), capacity <= Double(Int32.max),
          let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false),
          let converter = AVAudioConverter(from: sourceFormat, to: targetFormat),
          let result = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: AVAudioFrameCount(capacity)),
          let output = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: 4096),
          let destination = result.floatChannelData?[0], let samples = output.floatChannelData?[0],
          let input = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: 4096) else {
        throw RecognitionError("Couldn't convert the recording.")
    }

    while true {
        var readError: Error?
        var conversionError: NSError?
        output.frameLength = 0
        let status = converter.convert(to: output, error: &conversionError) { frames, inputStatus in
            let count = min(Int64(frames), Int64(input.frameCapacity), framesTotal - position)
            guard count > 0 else {
                inputStatus.pointee = .endOfStream
                return nil
            }
            do {
                try read(input, AVAudioFrameCount(count))
                position += Int64(input.frameLength)
                inputStatus.pointee = input.frameLength == 0 ? .endOfStream : .haveData
                return input.frameLength == 0 ? nil : input
            } catch {
                readError = error
                inputStatus.pointee = .endOfStream
                return nil
            }
        }
        if let readError { throw readError }
        if let conversionError { throw conversionError }
        let length = result.frameLength + output.frameLength
        guard status != .error, length <= result.frameCapacity else {
            throw RecognitionError("Couldn't convert the recording.")
        }
        destination.advanced(by: Int(result.frameLength)).update(from: samples, count: Int(output.frameLength))
        result.frameLength = length
        if status == .endOfStream || (output.frameLength == 0 && position >= framesTotal) {
            break
        }
        guard output.frameLength > 0 else { throw RecognitionError("Audio conversion stopped.") }
    }
    guard result.frameLength > 0 else { throw RecognitionError("The converted recording is empty.") }
    return result
}

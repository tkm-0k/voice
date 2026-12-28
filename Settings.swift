import AppKit

let voiceRoot: URL = {
    if let path = Bundle.main.object(forInfoDictionaryKey: "VoiceProjectPath") as? String {
        return URL(fileURLWithPath: path, isDirectory: true)
    }
    if let test = ProcessInfo.processInfo.environment["VOICE_DATA_ROOT"], test.hasPrefix("/") {
        return URL(fileURLWithPath: test, isDirectory: true)
    }
    return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Voice", isDirectory: true)
}()
func voiceStorageDirectory() -> URL { voiceRoot.appendingPathComponent("data", isDirectory: true) }

final class Settings {
    static let standard = Settings()
    private let url = voiceRoot.appendingPathComponent("settings.json")
    private let dictionaryURL = voiceRoot.appendingPathComponent("dictionary.txt")
    private(set) var dictionarySource = ""

    func saveDictionary(_ source: String) throws {
        guard try String(contentsOf: dictionaryURL, encoding: .utf8) == dictionarySource else {
            throw NSError(domain: "Voice", code: 1, userInfo: [NSLocalizedDescriptionKey:
                "dictionary.txt changed outside Voice. Restart Voice before editing the dictionary."])
        }
        try source.write(to: dictionaryURL, atomically: true, encoding: .utf8)
        dictionarySource = source
    }
    private let lock = NSLock()
    private var values: [String: Any] = [:]
    private(set) var loadError: Error?

    private init() {
        do {
            try FileManager.default.createDirectory(at: voiceRoot, withIntermediateDirectories: true,
                                                     attributes: [.posixPermissions: 0o700])
            for (file, initial) in [(url, #"{"voice.audioRetention":"neverSave"}"#), (dictionaryURL,"")] {
                if !FileManager.default.fileExists(atPath: file.path) {
                    do { try Data(initial.utf8).write(to: file, options: .withoutOverwriting) }
                    catch CocoaError.fileWriteFileExists { }
                }
            }
            let object = try JSONSerialization.jsonObject(with: Data(contentsOf: url))
            guard let parsed = object as? [String: Any] else { throw CocoaError(.fileReadCorruptFile) }
            values = parsed
            dictionarySource = try String(contentsOf: dictionaryURL, encoding: .utf8)
            _ = try PersonalDictionary(source: dictionarySource)
        } catch { loadError = error }
    }

    private func value(_ key: String) -> Any? {
        lock.lock()
        defer { lock.unlock() }
        return values[key]
    }

    func string(forKey key: String) -> String? { value(key) as? String }
    func bool(forKey key: String) -> Bool { value(key) as? Bool ?? false }
    func integer(_ key: String) -> Int? { value(key) as? Int }

    @discardableResult
    func set(_ value: Any?, forKey key: String) -> Bool {
        update([key: value])
    }

    func update(_ changes: [String: Any?]) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        do {
            var updated = values
            for (key, value) in changes { updated[key] = value }
            let data = try JSONSerialization.data(withJSONObject: updated, options: [.prettyPrinted, .sortedKeys])
            try data.write(to: url, options: .atomic)
            values = updated
            return true
        } catch {
            DispatchQueue.main.async { NSAlert(error: error).runModal() }
            return false
        }
    }
}

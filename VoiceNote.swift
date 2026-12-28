import Foundation

enum VoiceNoteExport {
    static func save(_ record: TranscriptRecord) throws {
        let folder = try inbox()
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        let filename = "\(formatter.string(from: record.dateRaw))-mac-\(record.id).md"
        let date = ISO8601DateFormatter()
        date.timeZone = .current
        let output = folder.appendingPathComponent(filename)
        let body = record.displayText.trimmingCharacters(in: .newlines)
        let content = "---\nsource: mac\nrecorded_at: \(date.string(from: record.dateRaw))\n"
            + "voice_history_id: \(record.id)\ncapture_intent: voice-note\n---\n\n\(body)\n"
        if FileManager.default.fileExists(atPath: output.path) {
            guard try String(contentsOf: output, encoding: .utf8) == content else {
                throw failure("An existing note has different content: \(filename)")
            }
            return
        }
        let temp = folder.appendingPathComponent(".pending-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temp) }
        guard FileManager.default.createFile(atPath: temp.path, contents: Data(content.utf8),
                                             attributes: [.posixPermissions: 0o600]) else {
            throw failure("Unable to write the Markdown note.")
        }
        try FileManager.default.linkItem(at: temp, to: output)
    }

    private static func inbox() throws -> URL {
        if let path = Settings.standard.string(forKey:"notesFolder") ??
            Bundle.main.object(forInfoDictionaryKey:"VoiceNotesFolder") as? String {
            guard path.hasPrefix("/") else { throw failure("Choose an absolute folder path.") }
            return URL(fileURLWithPath:path, isDirectory:true)
        }
        let folder = voiceRoot.appendingPathComponent("notes", isDirectory:true)
        try FileManager.default.createDirectory(at:folder, withIntermediateDirectories:true)
        return folder
    }

    private static func failure(_ message: String) -> NSError {
        NSError(domain: "VoiceNoteExport", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Saved to Voice History, but the Markdown note could not be saved. \(message)"])
    }
}

import Foundation
import AVFoundation
import SQLite3

enum AudioRetentionPolicy: String, CaseIterable, Identifiable {
    static let key = "voice.audioRetention"
    static var current: Self { Self(storedValue: Settings.standard.string(forKey: key)) }

    case keepForever
    case neverSave, hours24, days3, days7, days30
    case days60

    var id: Self { self }

    private var policy: (title: String, days: Int?) {
        switch self {
        case .keepForever: return ("Keep Forever", nil)
        case .neverSave: return ("Never Save", 0)
        case .hours24: return ("24 Hours", 1)
        case .days3: return ("3 Days", 3)
        case .days7: return ("7 Days", 7)
        case .days30: return ("30 Days", 30)
        case .days60: return ("60 Days", 60)
        }
    }

    var title: String { policy.title }
    var duration: TimeInterval? { policy.days.map { TimeInterval($0 * 86400) } }

    init(storedValue: String?) {
        self = storedValue.flatMap(Self.init(rawValue:)) ?? .keepForever
    }

    func cutoff(relativeTo now: Date) -> Date? {
        guard let duration, now.timeIntervalSince1970.isFinite else { return nil }
        return now.addingTimeInterval(-duration)
    }
}

struct TranscriptRecord: Identifiable {
    var content: String { displayText.isEmpty ? rawText : displayText }
    let id: Int64
    let dateRaw: Date
    let rawText: String
    let displayText: String
    let audioPath: String?
    let failure: String?
    let words: [TranscriptWord]
}

private enum HistoryError: LocalizedError {
    case database(String)
    case missingAudio(URL)

    var errorDescription: String? {
        switch self {
        case .database(let message): return message
        case .missingAudio(let url): return "Audio file is missing: \(url.path)"
        }
    }
}

final class TranscriptHistory {
    private var database: OpaquePointer?
    let directory: URL
    private let audioDirectory: URL
    private let lock = NSRecursiveLock()

    init(directory: URL? = nil) throws {
        self.directory = directory ?? voiceStorageDirectory()
        audioDirectory = self.directory.appendingPathComponent("audio", isDirectory: true)
        try FileManager.default.createDirectory(at: audioDirectory, withIntermediateDirectories: true)
        try verifyAudioDirectory()
        let url = self.directory.appendingPathComponent("history.sqlite")
        guard sqlite3_open(url.path, &database) == SQLITE_OK else {
            let message = database.map { String(cString: sqlite3_errmsg($0)) } ?? "Could not open history database."
            if let database { sqlite3_close(database) }
            database = nil
            throw HistoryError.database(message)
        }
        sqlite3_busy_timeout(database, 5000)
        try execute("PRAGMA journal_mode=WAL")
        try execute("PRAGMA foreign_keys=ON")
        try transaction { try setupSchema() }
    }

    private func setupSchema() throws {
        try execute("""
            CREATE TABLE IF NOT EXISTS transcripts (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                date_raw REAL NOT NULL,
                date_display TEXT NOT NULL,
                raw_text TEXT NOT NULL DEFAULT '',
                display_text TEXT NOT NULL DEFAULT '',
                audio_path TEXT,
                audio_format TEXT,
                failure TEXT,
                source_identity TEXT UNIQUE
            )
            """)
        let existing = try columnNames()
        let required = [
            ("date_raw", "REAL NOT NULL DEFAULT 0"),
            ("date_display", "TEXT NOT NULL DEFAULT ''"),
            ("raw_text", "TEXT NOT NULL DEFAULT ''"),
            ("display_text", "TEXT NOT NULL DEFAULT ''"),
            ("audio_path", "TEXT"),
            ("audio_format", "TEXT"),
            ("failure", "TEXT"),
            ("source_identity", "TEXT"),
            ("source", "TEXT NOT NULL DEFAULT 'mac'"),
            ("model", "TEXT"),
            ("transcript_style", "TEXT"),
            ("metadata_json", "TEXT"),
            ("words_json", "TEXT"),
            ("records_insights", "INTEGER NOT NULL DEFAULT 1 CHECK (records_insights IN (0, 1))"),
        ]
        for (name, declaration) in required where !existing.contains(name) {
            try execute("ALTER TABLE transcripts ADD COLUMN \(name) \(declaration)")
        }
        try backfillLegacyColumns(existing)
        try execute("CREATE UNIQUE INDEX IF NOT EXISTS transcripts_source_identity ON transcripts(source_identity) WHERE source_identity IS NOT NULL")
        try execute("""
            CREATE TABLE IF NOT EXISTS transcript_segments (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                transcript_id INTEGER NOT NULL REFERENCES transcripts(id) ON DELETE CASCADE,
                position INTEGER NOT NULL,
                start_seconds REAL NOT NULL,
                end_seconds REAL NOT NULL,
                raw_text TEXT NOT NULL,
                display_text TEXT NOT NULL,
                audio_path TEXT,
                audio_format TEXT,
                UNIQUE(transcript_id, position)
            )
            """)
        try execute("""
            CREATE TABLE IF NOT EXISTS insight_sessions (
                session_id INTEGER PRIMARY KEY,
                date_raw REAL NOT NULL,
                english_words INTEGER NOT NULL CHECK (english_words >= 0),
                japanese_characters INTEGER NOT NULL CHECK (japanese_characters >= 0),
                duration_seconds REAL CHECK (duration_seconds > 0),
                latency_seconds REAL CHECK (latency_seconds >= 0),
                model_id TEXT,
                source TEXT NOT NULL DEFAULT 'mac'
            )
            """)
        let insightColumns = try rows("PRAGMA table_info(insight_sessions)") { text($0, 1) }
        if !insightColumns.contains("source") {
            try execute("ALTER TABLE insight_sessions ADD COLUMN source TEXT NOT NULL DEFAULT 'mac'")
        }
        try execute("CREATE TABLE IF NOT EXISTS expired_audio (path TEXT PRIMARY KEY NOT NULL)")
        try backfillImportedInsights()
        try backfillInsights()
    }

    deinit {
        if let database { sqlite3_close(database) }
    }

    @discardableResult
    func save(
        audioURL: URL? = nil,
        audioFormat: String? = nil,
        rawText: String,
        displayText: String,
        dateRaw: Date = .now,
        failure: String? = nil,
        measurement: DictationMeasurement? = nil,
        words: [TranscriptWord] = [], options: TranscriptionOptions? = nil,
        source: String = "mac", sourceIdentity: String? = nil, metadataJSON: String? = nil
    ) throws -> TranscriptRecord {
        lock.lock()
        defer { lock.unlock() }

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US")
        formatter.timeZone = .current
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        let shownDate = formatter.string(from: dateRaw)
        var copiedAudio: URL?
        do {
            return try transaction {
                if let sourceIdentity, let existing = try record(sourceIdentity: sourceIdentity) { return existing }
                let recordID = try nextID()
                let saveAudio = AudioRetentionPolicy.current != .neverSave
                copiedAudio = try copyAudio(saveAudio ? audioURL : nil, format: audioFormat, identifier: "\(recordID)-\(UUID().uuidString)")
                let format = copiedAudio.map { audioFormat ?? $0.pathExtension }
                let date = dateRaw.timeIntervalSince1970
                var fields: [(String, Value)] = [
                    ("id", .integer(recordID)), ("date_raw", .real(date)), ("date_display", .text(shownDate)),
                    ("raw_text", .text(rawText)), ("display_text", .text(displayText)),
                    ("audio_path", .text(copiedAudio?.lastPathComponent)), ("audio_format", .text(format)),
                    ("failure", .text(failure)), ("source", .text(source)), ("source_identity", .text(sourceIdentity)), ("metadata_json", .text(metadataJSON)), ("records_insights", .integer(1)),
                    ("words_json", .text(try encodeWords(words))), ("model", .text(options?.modelName)),
                    ("transcript_style", .text(options?.style))
                ]
                let columns = try columnNames()
                if columns.contains("created") { fields.append(("created", .real(date))) }
                if columns.contains("text") { fields.append(("text", .text(displayText))) }
                let names = fields.map(\.0).joined(separator: ",")
                let marks = fields.map { _ in "?" }.joined(separator: ",")
                try write("INSERT INTO transcripts(\(names)) VALUES(\(marks))", fields.map(\.1))
                if failure == nil {
                    try insertInsight(id: recordID, date: date, content: displayText.isEmpty ? rawText : displayText,
                                      duration: measurement?.duration, measurement: measurement, source: source)
                }
                return try record(id: recordID)
            }
        } catch {
            if let copiedAudio { try? FileManager.default.removeItem(at: copiedAudio) }
            throw error
        }
    }

    func search(_ query: String = "") throws -> [TranscriptRecord] {
        lock.lock()
        defer { lock.unlock() }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let filter = trimmed.isEmpty ? "" : "WHERE raw_text LIKE ?1 OR display_text LIKE ?1 OR date_display LIKE ?1"
        return try rows("\(recordQuery) \(filter) ORDER BY date_raw DESC,id DESC",
                        trimmed.isEmpty ? [] : [.text("%\(trimmed)%")], readRecord)
    }

    func replaceTranscript(_ entry: TranscriptRecord, raw: String, display: String,
                           words: [TranscriptWord] = [], options: TranscriptionOptions) throws {
        try update(entry, set: "raw_text=?,display_text=?,failure=NULL,model=?,transcript_style=?,words_json=?",
                   values: [.text(raw), .text(display), .text(options.modelName), .text(options.style),
                            .text(try encodeWords(words))], display: display)
    }

    func saveWordTimestamps(_ words: [TranscriptWord], for entry: TranscriptRecord) throws {
        try update(entry, set: "words_json=?", values: [.text(try encodeWords(words))])
    }

    func editTranscript(_ entry: TranscriptRecord, display: String) throws {
        try update(entry, set: "display_text=?", values: [.text(display)], display: display, checkOriginal: true)
    }

    private func update(_ entry: TranscriptRecord, set: String, values: [Value],
                        display: String? = nil, checkOriginal: Bool = false) throws {
        lock.lock()
        defer { lock.unlock() }
        var sql = "UPDATE transcripts SET " + set
        var args = values
        if let display, try columnNames().contains("text") {
            sql += ",text=?"
            args.append(.text(display))
        }
        sql += " WHERE id=? AND date_raw=?"
        args += [.integer(entry.id), .real(entry.dateRaw.timeIntervalSince1970)]
        if checkOriginal {
            sql += " AND display_text=? AND raw_text=?"
            args += [.text(entry.displayText), .text(entry.rawText)]
        }
        try write(sql, args)
        guard sqlite3_changes(database) == 1 else {
            throw HistoryError.database(checkOriginal
                ? "This history entry has changed. Reopen the editor and try again."
                : "This history entry is no longer available.")
        }
    }

    func delete(_ entry: TranscriptRecord) throws {
        lock.lock()
        defer { lock.unlock() }
        try transaction {
            let args: [Value] = [.integer(entry.id), .real(entry.dateRaw.timeIntervalSince1970)]
            let paths = try rows("""
                SELECT audio_path FROM transcripts WHERE id=?1 AND date_raw=?2 AND audio_path IS NOT NULL
                UNION SELECT s.audio_path FROM transcript_segments s JOIN transcripts t ON s.transcript_id=t.id
                WHERE t.id=?1 AND t.date_raw=?2 AND s.audio_path IS NOT NULL
                """, args) { text($0, 0) }
            for path in paths { _ = try managedAudioURL(for: path) }
            try write("DELETE FROM transcripts WHERE id=? AND date_raw=?", args)
            try enqueueUnreferencedAudio(paths)
        }
        try removeExpiredAudio()
    }

    func insightSessions() throws -> [InsightSession] {
        lock.lock()
        defer { lock.unlock() }
        return try rows("""
            SELECT date_raw, english_words, japanese_characters, duration_seconds, latency_seconds, model_id, source
            FROM insight_sessions ORDER BY date_raw, session_id
            """) { statement in
            InsightSession(
                date: Date(timeIntervalSince1970: sqlite3_column_double(statement, 0)),
                englishWords: Int(sqlite3_column_int64(statement, 1)),
                japaneseCharacters: Int(sqlite3_column_int64(statement, 2)),
                duration: optionalDouble(statement, 3),
                latency: optionalDouble(statement, 4),
                modelID: optionalText(statement, 5), source: text(statement, 6)
            )
        }
    }

    @discardableResult
    func expireAudio(before cutoff: Date) throws -> Int {
        lock.lock()
        defer { lock.unlock() }
        let count = try expireAudioReferences(before: cutoff)
        try removeExpiredAudio()
        return count
    }

    func retryExpiredAudioCleanup() throws {
        lock.lock()
        defer { lock.unlock() }
        try removeExpiredAudio()
    }

    private func expireAudioReferences(before cutoff: Date) throws -> Int {
        try transaction {
            let date: [Value] = [.real(cutoff.timeIntervalSince1970)]
            let expired = try rows("""
                SELECT id, audio_path FROM transcripts WHERE date_raw < ?1 AND audio_path IS NOT NULL
                UNION ALL
                SELECT s.transcript_id, s.audio_path FROM transcript_segments s
                JOIN transcripts t ON t.id=s.transcript_id WHERE t.date_raw < ?1 AND s.audio_path IS NOT NULL
                """, date) { (sqlite3_column_int64($0, 0), text($0, 1)) }
            let paths = Set(expired.map(\.1))
            for path in paths { _ = try managedAudioURL(for: path) }
            try write("UPDATE transcripts SET audio_path=NULL,audio_format=NULL WHERE date_raw < ? AND audio_path IS NOT NULL", date)
            try write("""
                UPDATE transcript_segments SET audio_path=NULL,audio_format=NULL WHERE audio_path IS NOT NULL
                AND transcript_id IN (SELECT id FROM transcripts WHERE date_raw < ?)
                """, date)
            try enqueueUnreferencedAudio(paths.sorted())
            return Set(expired.map(\.0)).count
        }
    }

    private func enqueueUnreferencedAudio(_ paths: [String]) throws {
        guard !paths.isEmpty else { return }
        let referencedPaths = try referencedAudioPaths()
        let enqueue = try prepare("INSERT OR IGNORE INTO expired_audio(path) VALUES(?)")
        defer { sqlite3_finalize(enqueue) }
        for path in paths where !referencedPaths.contains(path) {
            bind(path, at: 1, to: enqueue)
            try stepDone(enqueue)
            sqlite3_reset(enqueue)
        }
    }

    private func removeExpiredAudio() throws {
        var firstError: Error?
        try transaction {
            let paths = try rows("SELECT path FROM expired_audio") { text($0, 0) }

            let dequeue = try prepare("DELETE FROM expired_audio WHERE path=?")
            defer { sqlite3_finalize(dequeue) }
            let referencedPaths = try referencedAudioPaths()
            for path in paths {
                do {
                    let url = try managedAudioURL(for: path)
                    if !referencedPaths.contains(path) {
                        try removeManagedAudio(at: url)
                    }
                    bind(path, at: 1, to: dequeue)
                    try stepDone(dequeue)
                    sqlite3_reset(dequeue)
                } catch {
                    if firstError == nil { firstError = error }
                }
            }
        }
        if let firstError { throw firstError }
    }

    func audioURL(for record: TranscriptRecord) -> URL? {
        guard let path = record.audioPath else { return nil }
        let url = audioDirectory.appendingPathComponent(path)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    func audioURLs(for record: TranscriptRecord) -> [URL] {
        if let url = audioURL(for: record) { return [url] }
        lock.lock()
        defer { lock.unlock() }
        let sql = "SELECT audio_path FROM transcript_segments WHERE transcript_id=? AND audio_path IS NOT NULL ORDER BY position"
        let paths = (try? rows(sql, [.integer(record.id)]) { text($0, 0) }) ?? []
        return paths.map { audioDirectory.appendingPathComponent($0) }.filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    private let recordQuery = "SELECT id,date_raw,raw_text,display_text,audio_path,failure,words_json FROM transcripts"

    func record(sourceIdentity: String) throws -> TranscriptRecord? {
        lock.lock()
        defer { lock.unlock() }
        return try rows(recordQuery + " WHERE source_identity=?", [.text(sourceIdentity)], readRecord).first
    }

    private func record(id: Int64) throws -> TranscriptRecord {
        guard let saved = try rows(recordQuery + " WHERE id=?", [.integer(id)], readRecord).first else {
            throw HistoryError.database("Saved transcript could not be read back.")
        }
        return saved
    }

    private func nextID() throws -> Int64 {
        let sql = """
            SELECT MAX(COALESCE((SELECT seq FROM sqlite_sequence WHERE name='transcripts'),0),
                       COALESCE((SELECT MAX(id) FROM transcripts),0),
                       COALESCE((SELECT MAX(session_id) FROM insight_sessions),0))+1
            """
        return try statement(sql, []) { stmt in
            guard try stepRow(stmt) else { throw databaseError("Missing transcript ID.") }
            return sqlite3_column_int64(stmt, 0)
        }
    }

    private func copyAudio(_ source: URL?, format: String?, identifier: String) throws -> URL? {
        guard let source else { return nil }
        guard FileManager.default.fileExists(atPath: source.path) else { throw HistoryError.missingAudio(source) }
        let requestedExtension = format?.trimmingCharacters(in: CharacterSet(charactersIn: ".")) ?? ""
        let ext = requestedExtension.isEmpty ? source.pathExtension : requestedExtension
        let fileExtension = ext.isEmpty ? "audio" : ext
        guard fileExtension.utf8.allSatisfy({
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
        }) else {
            throw HistoryError.database("Audio file format contains unsupported characters.")
        }
        let destination = audioDirectory.appendingPathComponent("\(identifier).\(fileExtension)")
        try FileManager.default.copyItem(at: source, to: destination)
        return destination
    }

    private func managedAudioURL(for path: String) throws -> URL {
        let allowed = path.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                || $0 == 45 || $0 == 46 || $0 == 95
        }
        guard !path.isEmpty, !path.contains("/"), !path.contains("\\"), allowed,
              path.first?.isNumber == true, let separator = path.firstIndex(of: "-"), separator > path.startIndex else {
            throw HistoryError.database("Unexpected audio path during history cleanup.")
        }
        let url = audioDirectory.appendingPathComponent(path, isDirectory: false).standardizedFileURL
        guard url.deletingLastPathComponent().standardizedFileURL == audioDirectory.standardizedFileURL else {
            throw HistoryError.database("Audio path points outside the history folder.")
        }
        return url
    }

    private func verifyAudioDirectory() throws {
        if (try? FileManager.default.destinationOfSymbolicLink(atPath: audioDirectory.path)) != nil {
            throw HistoryError.database("The audio storage path cannot be a symbolic link.")
        }
        let attributes = try FileManager.default.attributesOfItem(atPath: audioDirectory.path)
        guard attributes[.type] as? FileAttributeType == .typeDirectory else {
            throw HistoryError.database("The audio storage path is not a directory.")
        }
    }

    private func referencedAudioPaths() throws -> Set<String> {
        let sql = "SELECT audio_path FROM transcripts WHERE audio_path IS NOT NULL UNION SELECT audio_path FROM transcript_segments WHERE audio_path IS NOT NULL"
        return Set(try rows(sql) { text($0, 0) })
    }

    private func removeManagedAudio(at url: URL) throws {
        try verifyAudioDirectory()
        if (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) != nil {
            throw HistoryError.database("Audio cleanup cannot remove a symbolic link.")
        }
        let attributes: [FileAttributeKey: Any]
        do {
            attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        } catch let error as NSError where error.domain == NSCocoaErrorDomain
            && [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(error.code) {
            return
        }
        guard attributes[.type] as? FileAttributeType == .typeRegular else {
            throw HistoryError.database("Expected a regular audio file during history cleanup.")
        }
        try FileManager.default.trashItem(at: url, resultingItemURL: nil)
    }

    private func encodeWords(_ words: [TranscriptWord]) throws -> String? {
        guard !words.isEmpty else { return nil }
        return String(decoding: try JSONEncoder().encode(words), as: UTF8.self)
    }

    private func readRecord(_ statement: OpaquePointer) -> TranscriptRecord {
        let words = optionalText(statement, 6).flatMap {
            try? JSONDecoder().decode([TranscriptWord].self, from: Data($0.utf8))
        }
        return TranscriptRecord(
            id: sqlite3_column_int64(statement, 0),
            dateRaw: Date(timeIntervalSince1970: sqlite3_column_double(statement, 1)),
            rawText: text(statement, 2),
            displayText: text(statement, 3),
            audioPath: optionalText(statement, 4),
            failure: optionalText(statement, 5),
            words: words ?? []
        )
    }

    private func columnNames() throws -> Set<String> {
        Set(try rows("PRAGMA table_info(transcripts)") { text($0, 1) })
    }

    private func backfillLegacyColumns(_ columns: Set<String>) throws {
        if columns.contains("created") {
            try execute("UPDATE transcripts SET date_raw=CASE WHEN CAST(created AS REAL)>1000000000000 THEN CAST(created AS REAL)/1000.0 ELSE CAST(created AS REAL) END WHERE date_raw=0 AND created IS NOT NULL")
            try execute("UPDATE transcripts SET date_display=strftime('%Y-%m-%d %H:%M',date_raw,'unixepoch','localtime') WHERE date_display='' AND created IS NOT NULL")
        }
        if columns.contains("text") {
            try execute("UPDATE transcripts SET raw_text=text WHERE raw_text='' AND text IS NOT NULL")
            try execute("UPDATE transcripts SET display_text=text WHERE display_text='' AND text IS NOT NULL")
        }
    }

    private func backfillImportedInsights() throws {
        // The previous file-import implementation was the only writer of records_insights = 0.
        let entries = try rows("""
            SELECT id, date_raw, COALESCE(NULLIF(display_text, ''), raw_text), audio_path, model
            FROM transcripts WHERE records_insights = 0 AND source = 'mac'
              AND failure IS NULL AND (display_text <> '' OR raw_text <> '')
            """) { row in
            (sqlite3_column_int64(row, 0), sqlite3_column_double(row, 1), text(row, 2),
             optionalText(row, 3), optionalText(row, 4))
        }
        for (id, date, content, path, modelID) in entries {
            var duration: Double?
            if let path, let url = try? managedAudioURL(for: path),
               let audio = try? AVAudioFile(forReading: url), audio.fileFormat.sampleRate > 0 {
                duration = Double(audio.length) / audio.fileFormat.sampleRate
            }
            try insertInsight(id: id, date: date, content: content, duration: duration,
                              measurement: nil, source: "imported", modelID: modelID)
            try write("UPDATE transcripts SET source='imported', records_insights=1 WHERE id=?", [.integer(id)])
        }
    }

    private func backfillInsights() throws {
        let entries = try rows("""
            SELECT t.id, t.date_raw, COALESCE(NULLIF(t.display_text, ''), t.raw_text),
                   (SELECT SUM(MAX(0, s.end_seconds - s.start_seconds))
                    FROM transcript_segments s WHERE s.transcript_id = t.id), t.source
            FROM transcripts t
            WHERE t.records_insights = 1 AND t.failure IS NULL AND t.date_raw > 0
              AND (t.display_text <> '' OR t.raw_text <> '')
              AND NOT EXISTS (SELECT 1 FROM insight_sessions WHERE session_id = t.id)
            """) { row in
            (sqlite3_column_int64(row, 0), sqlite3_column_double(row, 1), text(row, 2), optionalDouble(row, 3), text(row, 4))
        }
        for (id, date, content, duration, source) in entries {
            try insertInsight(id: id, date: date, content: content, duration: duration, measurement: nil, source: source)
        }
    }

    private func insertInsight(id: Int64, date: Double, content: String, duration: Double?,
                               measurement: DictationMeasurement?, source: String = "mac", modelID: String? = nil) throws {
        guard !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let counts = InsightTextCounts(content)
        try write("""
            INSERT INTO insight_sessions(session_id,date_raw,english_words,japanese_characters,duration_seconds,latency_seconds,model_id,source)
            VALUES(?,?,?,?,?,?,?,?)
            """, [.integer(id), .real(date), .integer(Int64(counts.englishWords)), .integer(Int64(counts.japaneseCharacters)),
                  .real(validDuration(duration)), .real(measurement?.latency), .text(measurement?.modelID ?? modelID), .text(source)])
    }

    private func transaction<T>(_ body: () throws -> T) throws -> T {
        try execute("BEGIN IMMEDIATE")
        do {
            let result = try body()
            try execute("COMMIT")
            return result
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    private enum Value {
        case text(String?), integer(Int64), real(Double?)
    }

    private func statement<T>(_ sql: String, _ args: [Value], _ body: (OpaquePointer) throws -> T) throws -> T {
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_bind_parameter_count(stmt) == args.count else { throw HistoryError.database("Invalid parameter count.") }
        for (i, value) in args.enumerated() {
            let index = Int32(i + 1)
            switch value {
            case .text(let string): bind(string, at: index, to: stmt)
            case .integer(let number): sqlite3_bind_int64(stmt, index, number)
            case .real(let number):
                if let number { sqlite3_bind_double(stmt, index, number) }
            }
        }
        return try body(stmt)
    }

    private func rows<T>(_ sql: String, _ args: [Value] = [], _ read: (OpaquePointer) -> T) throws -> [T] {
        try statement(sql, args) { stmt in
            var result: [T] = []
            while try stepRow(stmt) { result.append(read(stmt)) }
            return result
        }
    }

    private func write(_ sql: String, _ args: [Value]) throws {
        try statement(sql, args, stepDone)
    }

    private func databaseError(_ fallback: String) -> HistoryError {
        .database(database.map { String(cString: sqlite3_errmsg($0)) } ?? fallback)
    }

    private func stepRow(_ statement: OpaquePointer) throws -> Bool {
        switch sqlite3_step(statement) {
        case SQLITE_ROW: return true
        case SQLITE_DONE: return false
        default: throw databaseError("SQLite read failed.")
        }
    }

    private func optionalDouble(_ statement: OpaquePointer, _ index: Int32) -> Double? {
        sqlite3_column_type(statement, index) == SQLITE_NULL ? nil : sqlite3_column_double(statement, index)
    }

    private func execute(_ sql: String) throws {
        var message: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(database, sql, nil, nil, &message) == SQLITE_OK else {
            let result = message.map { String(cString: $0) } ?? database.map { String(cString: sqlite3_errmsg($0)) } ?? "SQLite error."
            sqlite3_free(message)
            throw HistoryError.database(result)
        }
    }

    private func prepare(_ sql: String) throws -> OpaquePointer {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw databaseError("SQLite prepare failed.")
        }
        return statement
    }

    private func stepDone(_ statement: OpaquePointer) throws {
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw databaseError("SQLite write failed.")
        }
    }

    private func bind(_ value: String?, at index: Int32, to statement: OpaquePointer) {
        if let value {
            value.withCString { bytes in
                _ = sqlite3_bind_text64(statement, index, bytes, UInt64(value.utf8.count), sqliteTransient, UInt8(SQLITE_UTF8))
            }
        } else {
            sqlite3_bind_null(statement, index)
        }
    }

    private func text(_ statement: OpaquePointer, _ index: Int32) -> String {
        guard let value = sqlite3_column_text(statement, index) else { return "" }
        let count = Int(sqlite3_column_bytes(statement, index))
        return String(decoding: UnsafeBufferPointer(start: value, count: count), as: UTF8.self)
    }

    private func optionalText(_ statement: OpaquePointer, _ index: Int32) -> String? {
        sqlite3_column_type(statement, index) == SQLITE_NULL ? nil : text(statement, index)
    }
}

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)


struct InsightTextCounts {
    let englishWords: Int
    let japaneseCharacters: Int

    private static let latinWord = try! NSRegularExpression(
        pattern: #"[\p{Latin}][\p{Latin}\p{M}]*(?:['’][\p{Latin}][\p{Latin}\p{M}]*)*"#
    )
    private static let japaneseCharacter = try! NSRegularExpression(
        pattern: #"[\p{Han}\p{Hiragana}\p{Katakana}々ー]"#
    )

    init(_ text: String) {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        englishWords = Self.latinWord.numberOfMatches(in: text, range: range)
        japaneseCharacters = Self.japaneseCharacter.numberOfMatches(in: text, range: range)
    }
}

struct DictationMeasurement {
    let duration: TimeInterval
    let latency: TimeInterval
    let modelID: String
}

struct InsightSession: Equatable {
    let date: Date
    let englishWords: Int
    let japaneseCharacters: Int
    let duration: TimeInterval?
    let latency: TimeInterval?
    let modelID: String?
    let source: String
}

func validDuration(_ value: Double?) -> Double? {
    guard let value, value.isFinite, value > 0 else { return nil }
    return value
}

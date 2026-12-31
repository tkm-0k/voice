import Foundation

/// Hex Words v1. Preserve existing rules on collision, and never silently
/// fold a multiline replacement into Voice's line-oriented dictionary.
struct HexWords: Codable {
    struct Term: Codable {
        let term: String
        var soundsLike: [String]?
    }
    struct Replacement: Codable {
        let heard: String
        let write: String
        var learned: Bool?
    }
    var format = "hex.words"
    var version = 1
    var vocabulary: [Term]?
    var replacements: [Replacement]?

    private static func valid(_ text: String, limit: Int) -> Bool {
        !text.isEmpty && text.unicodeScalars.count <= limit &&
        text == text.trimmingCharacters(in: .whitespacesAndNewlines) &&
        text.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil
    }

    private static func pair(_ line: Substring) -> Replacement? {
        guard let arrow = line.range(of: "=>") else { return nil }
        return Replacement(heard: line[..<arrow.lowerBound].trimmingCharacters(in: .whitespaces),
                           write: line[arrow.upperBound...].trimmingCharacters(in: .whitespaces))
    }

    private static func supported(_ rule: Replacement) -> Bool {
        valid(rule.heard, limit: 128) && valid(rule.write, limit: 1000) &&
        !rule.heard.contains("=>") && rule.heard.rangeOfCharacter(from: .alphanumerics) != nil &&
        rule.heard.split(whereSeparator: \.isWhitespace).count <= 8
    }

    static func importing(_ data: Data, into source: String) throws -> (source: String, added: Int, skipped: Int) {
        guard data.count <= 8 * 1024 * 1024 else { throw RecognitionError("Hex file exceeds 8 MB.") }
        let file = try JSONDecoder().decode(Self.self, from: data)
        guard file.format == "hex.words", file.version == 1 else { throw RecognitionError("Expected a Hex Words v1 file.") }
        var seen = Set(source.split(whereSeparator: \.isNewline).compactMap(pair).map { $0.heard.lowercased() })
        var lines = [String](), skipped = 0
        func append(_ rule: Replacement) {
            guard lines.count < 1500, supported(rule), seen.insert(rule.heard.lowercased()).inserted else {
                skipped += 1
                return
            }
            lines.append("\(rule.heard) => \(rule.write)")
        }
        for rule in file.replacements ?? [] { append(rule) }
        for item in file.vocabulary ?? [] {
            for alias in [item.term] + (item.soundsLike ?? []) {
                append(Replacement(heard: alias, write: item.term))
            }
        }
        let result = ([source] + lines).filter { !$0.isEmpty }.joined(separator: "\n")
        _ = try PersonalDictionary(source: result)
        return (result, lines.count, skipped)
    }

    static func export(_ source: String, learned: [LearnedFix]) throws -> Data {
        _ = try PersonalDictionary(source: source)
        var terms = [Term](), rules = [Replacement]()
        var seen = Set<String>()
        for rule in source.split(whereSeparator: \.isNewline).compactMap(pair) {
            guard supported(rule) else { throw RecognitionError("Hex can't represent this correction: \(rule.heard). Export as plain text instead.") }
            seen.insert(rule.heard.lowercased())
            if rule.heard.lowercased() == rule.write.lowercased(), rule.write.unicodeScalars.count <= 64 {
                terms.append(Term(term: rule.write))
            } else { rules.append(rule) }
        }
        for fix in learned where fix.active && seen.insert(fix.id).inserted {
            rules.append(Replacement(heard: fix.heard, write: fix.write, learned: true))
        }
        guard terms.count <= 500, rules.count <= 1000 else {
            throw RecognitionError("Hex supports 500 terms and 1,000 replacements per file.")
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(Self(vocabulary: terms, replacements: rules))
    }
}

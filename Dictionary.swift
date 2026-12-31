import Foundation

func cleanDictation(_ raw: String, dictionary: PersonalDictionary = PersonalDictionary()) -> String {
    let lines = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        .replacingOccurrences(of: "\r\n", with: "\n")
        .components(separatedBy: .newlines)
    let cleaned = lines.map { line in
        line
            .replacingOccurrences(
                of: #"(?i)(?<![\w\p{L}'’"“”@./-])(?:um|uh)(?:[,\.!?…](?=\s|$))?(?![\w\p{L}'’"“”@/-]|\.[\w])"#,
                with: "", options: .regularExpression
            )
            .replacingOccurrences(of: #"[ \t]+"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"[ \t]+([,.!?])"#, with: "$1", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)

    var punctuated = cleaned.replacingOccurrences(
        of: #"(?m)(^|[、。！？!?])えっと(?:、|(?=[ぁ-んァ-ヶ一-龠A-Za-z0-9]))"#,
        with: "$1", options: .regularExpression
    )
    if let first = punctuated.first,
       punctuated.range(of: #"^[A-Za-z]+(?:['’][A-Za-z]+)?(?:[ ,;:]+[A-Za-z]+(?:['’][A-Za-z]+)?)+[.!?]?$"#,
                     options: .regularExpression) != nil {
        punctuated = first.uppercased() + String(punctuated.dropFirst())
        if let last = punctuated.last, !".!?".contains(last) { punctuated += "." }
    }
    let versions = normalizeEnglishVersions(punctuated, dictionary: dictionary)
    let numbers = normalizeSpokenNumbers(versions, dictionary: dictionary)
    let quantities = normalizeEnglishQuantities(numbers, dictionary: dictionary)
    return dictionary.applying(to: normalizeJapaneseNumbers(quantities, dictionary: dictionary))
}

private let numberUnits = [
    "zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine",
    "ten", "eleven", "twelve", "thirteen", "fourteen", "fifteen", "sixteen", "seventeen",
    "eighteen", "nineteen"
]
private let numberTens = ["twenty", "thirty", "forty", "fifty", "sixty", "seventy", "eighty", "ninety"]
private let numberScales = ["billion": 1_000_000_000, "million": 1_000_000, "thousand": 1_000]
private let numberValues = Dictionary(uniqueKeysWithValues:
    numberUnits.enumerated().map { ($0.element, $0.offset) } +
    numberTens.enumerated().map { ($0.element, ($0.offset + 2) * 10) }
)

private let spokenNumberPattern: NSRegularExpression = {
    let digit = "(?:" + numberUnits.prefix(10).joined(separator: "|") + ")"
    let unit = "(?:" + numberUnits[1...9].joined(separator: "|") + ")"
    let small = "(?:(?:" + numberTens.joined(separator: "|") + ")(?:[ -]" + unit + ")?|" +
        numberUnits.dropFirst().joined(separator: "|") + ")"
    let group = "(?:" + unit + " hundred(?:(?: and)? " + small + ")?|" + small + ")"
    let scaleNames = ["billion", "million", "thousand"]
    let scaled = scaleNames.indices.map { index in
        let lower = scaleNames.dropFirst(index + 1).map { "(?: " + group + " " + $0 + ")?" }.joined()
        return group + " " + scaleNames[index] + lower + "(?:(?: and)? " + group + ")?"
    }
    let integer = "(?:" + (scaled + [group, "zero"]).joined(separator: "|") + ")"
    let pattern = #"(?<![\p{L}\p{N}_'’@./-])"#
        + "(" + integer + ")" + "(?: point (" + digit + "(?: " + digit + ")*))?"
        + #"(?![\p{L}\p{N}_'’@/-]|\.[\w])"#
    return try! NSRegularExpression(pattern: pattern, options: .caseInsensitive)
}()

private func normalizeSpokenNumbers(_ text: String, dictionary: PersonalDictionary) -> String {
    replaceNumberMatches(in: text, pattern: spokenNumberPattern, dictionary: dictionary) { groups in
        let whole = groups[1].lowercased()
        let fraction = groups[2]
        if whole == "one", fraction.isEmpty,
           text.trimmingCharacters(in: .punctuationCharacters).lowercased() != "one" { return nil }
        var total = 0
        var group = 0
        var lastScale = Int.max
        for word in whole.split(whereSeparator: { $0 == " " || $0 == "-" }).map(String.init) {
            if let value = numberValues[word] {
                group += value
            } else if word == "hundred" {
                group *= 100
            } else if let scale = numberScales[word] {
                guard scale < lastScale else { return nil }
                total += group * scale
                group = 0
                lastScale = scale
            }
        }
        let integer = String(total + group)
        guard !fraction.isEmpty else { return integer }
        let digits = fraction.lowercased().split(separator: " ")
        return integer + "." + digits.compactMap { numberValues[String($0)].map(String.init) }.joined()
    }
}

private func replaceNumberMatches(
    in text: String, pattern: NSRegularExpression, dictionary: PersonalDictionary,
    replacement: ([String]) -> String?
) -> String {
    let matches = pattern.matches(in: text, range: NSRange(text.startIndex..., in: text))
    guard !matches.isEmpty else { return text }
    let protected = dictionary.protectedNumberRanges(in: text)
    let result = NSMutableString(string: text)
    let source = text as NSString
    for match in matches.reversed() {
        guard !protected.contains(where: { NSIntersectionRange($0, match.range).length > 0 }) else { continue }
        let groups = (0..<match.numberOfRanges).map { index in
            let range = match.range(at: index)
            return range.location == NSNotFound ? "" : source.substring(with: range)
        }
        if let updated = replacement(groups) {
            result.replaceCharacters(in: match.range, with: updated)
        }
    }
    return result as String
}

private let spokenVersionPattern: NSRegularExpression = {
    let component = "(?:[0-9]+|" + numberUnits.joined(separator: "|") + ")"
    return try! NSRegularExpression(
        pattern: #"\b(version) ("# + component + "(?: point " + component + #"){1,})(?!\w|\.\w| point\b)"#,
        options: .caseInsensitive
    )
}()

private func normalizeEnglishVersions(_ text: String, dictionary: PersonalDictionary) -> String {
    replaceNumberMatches(in: text, pattern: spokenVersionPattern, dictionary: dictionary) { groups in
        let parts = groups[2].lowercased().components(separatedBy: " point ")
        let numbers = parts.map { numberValues[$0].map(String.init) ?? $0 }
        return groups[1] + " " + numbers.joined(separator: ".")
    }
}

private let splitPercentPattern = try! NSRegularExpression(
    pattern: #"(?i)(?<![\w.])([0-9]+)%\.[ \t]+point[ \t]+([0-9](?:[ \t]+[0-9])*)[ \t]+percent\b"#
)
private let splitTensPercentPattern = try! NSRegularExpression(
    pattern: #"(?i)\b(by approximately|by about)[ \t]+([2-9])0%\.[ \t]+([1-9]\.[0-9]+)[ \t]+percent\b"#
)
private let contextualClockPattern = try! NSRegularExpression(
    pattern: #"(?i)\b(at) (1[0-2]|[1-9]) (?:oh )?([0-5]?[0-9])(?= *(?:a\.?m\.?|p\.?m\.?|in the (?:morning|afternoon|evening)|at night)\b)"#
)
private let relativeClockPattern = try! NSRegularExpression(
    pattern: #"(?i)\b(at|for) (?:a )?(quarter|half) (past|to) (1[0-2]|[1-9]|one)\b(?![.:][0-9])"#
)
private let signedNumberPattern = try! NSRegularExpression(
    pattern: #"(?i)\b(?:minus|negative) ([0-9]+(?:\.[0-9]+)?)(?![\w]|\.[0-9])"#
)

private func normalizeEnglishQuantities(_ text: String, dictionary: PersonalDictionary) -> String {
    let decimalPercent = replaceNumberMatches(in: text, pattern: splitPercentPattern, dictionary: dictionary) {
        $0[1] + "." + $0[2].replacingOccurrences(of: #"\s+"#, with: "", options: .regularExpression) + "%"
    }
    let percents = replaceNumberMatches(in: decimalPercent, pattern: splitTensPercentPattern, dictionary: dictionary) {
        $0[1] + " " + $0[2] + $0[3] + "%"
    }
    let clocks = replaceNumberMatches(in: percents, pattern: contextualClockPattern, dictionary: dictionary) { groups in
        let minute = groups[3].count == 1 ? "0" + groups[3] : groups[3]
        return groups[1] + " " + groups[2] + ":" + minute
    }
    let relativeClocks = replaceNumberMatches(in: clocks, pattern: relativeClockPattern, dictionary: dictionary) { groups in
        guard let hour = Int(groups[4]) ?? numberValues[groups[4].lowercased()] else { return nil }
        let minute = groups[2].lowercased() == "half" ? 30 : 15
        if groups[3].lowercased() == "to" {
            return "\(groups[1]) \(hour == 1 ? 12 : hour - 1):\(60 - minute)"
        }
        return "\(groups[1]) \(hour):\(minute)"
    }
    return replaceNumberMatches(in: relativeClocks, pattern: signedNumberPattern, dictionary: dictionary) { "-" + $0[1] }
}

private let japaneseDigits: [Character: Int] = [
    "零": 0, "〇": 0, "一": 1, "二": 2, "三": 3, "四": 4,
    "五": 5, "六": 6, "七": 7, "八": 8, "九": 9
]
private let japaneseSmallUnits: [Character: Int] = ["十": 10, "百": 100, "千": 1000]
private let japaneseLargeUnits: [Character: Int] = ["万": 10_000, "億": 100_000_000, "兆": 1_000_000_000_000]

private func japaneseInteger(_ input: String) -> String? {
    let text = input.replacingOccurrences(of: "ゼロ", with: "零")
    if text.allSatisfy({ japaneseDigits[$0] != nil || $0.isASCII && $0.isNumber }) {
        return text.map { japaneseDigits[$0].map(String.init) ?? String($0) }.joined()
    }

    var total = 0
    var group = 0
    var digit: Int?
    var previousSmall = Int.max
    var previousLarge = Int.max
    for character in text {
        if let value = japaneseDigits[character] ?? (character.isASCII ? character.wholeNumberValue : nil) {
            guard digit == nil, value > 0, value < 10 else { return nil }
            digit = value
        } else if let unit = japaneseSmallUnits[character] {
            guard unit < previousSmall else { return nil }
            group += (digit ?? 1) * unit
            digit = nil
            previousSmall = unit
        } else if let unit = japaneseLargeUnits[character] {
            let value = group + (digit ?? 0)
            guard unit < previousLarge, value > 0 else { return nil }
            total += value * unit
            group = 0
            digit = nil
            previousSmall = Int.max
            previousLarge = unit
        } else {
            return nil
        }
    }
    return String(total + group + (digit ?? 0))
}

private let japaneseIntegerToken = "(?:[0-9零〇一二三四五六七八九十百千万億兆]|ゼロ)+"
private let japaneseDigitToken = "(?:[0-9零〇一二三四五六七八九]|ゼロ)+"
private let japaneseAmountPattern = try! NSRegularExpression(
    pattern: #"(?<![\p{Latin}\p{N}])(?:(マイナス)[、 ]*)?("# + japaneseIntegerToken +
        ")(?:点[、 ]*(" + japaneseDigitToken + "))?" +
        #"(年間|年|月間|月(?!雨|曜|並)|日間|日|時間|時|分間|分(?![析野類割配散か])|秒|個|円|パーセント|％|度|メガバイト|ギガバイト|ミリ秒)"#
)
private let japaneseIDPattern = try! NSRegularExpression(
    pattern: "(依頼番号|チケット番号|ビルド番号|確認コード)([は:：、 ]*)(" +
        japaneseIntegerToken + ")(?![ァ-ヺ零〇一二三四五六七八九十百千万億兆0-9])"
)
private let japaneseSpelledCodePattern = try! NSRegularExpression(
    pattern: "(確認コード)([は:：、 ]*)(" + japaneseDigitToken +
        "(?:[、, ]+" + japaneseDigitToken + ")+)(?![ァ-ヺ零〇一二三四五六七八九十百千万億兆0-9])"
)
private let japaneseVersionPattern = try! NSRegularExpression(
    pattern: "(バージョン)([は:：、 ]*)(" + japaneseIntegerToken +
        "(?:点" + japaneseIntegerToken + ")+)(?![ァ-ヺ零〇一二三四五六七八九十百千万億兆0-9点])"
)

private func normalizeJapaneseNumbers(_ text: String, dictionary: PersonalDictionary) -> String {
    let versions = replaceNumberMatches(in: text, pattern: japaneseVersionPattern, dictionary: dictionary) { groups in
        let parts = groups[3].components(separatedBy: "点")
        let numbers = parts.compactMap(japaneseInteger)
        guard parts.count == numbers.count else { return nil }
        return groups[1] + groups[2] + numbers.joined(separator: ".")
    }
    let codes = replaceNumberMatches(in: versions, pattern: japaneseSpelledCodePattern, dictionary: dictionary) { groups in
        let digits = groups[3].filter { !"、, ".contains($0) }
        return japaneseInteger(digits).map { groups[1] + groups[2] + $0 }
    }
    let identifiers = replaceNumberMatches(in: codes, pattern: japaneseIDPattern, dictionary: dictionary) { groups in
        japaneseInteger(groups[3]).map { groups[1] + groups[2] + $0 }
    }
    return replaceNumberMatches(in: identifiers, pattern: japaneseAmountPattern, dictionary: dictionary) { groups in
        guard let whole = japaneseInteger(groups[2]) else { return nil }
        if ["一度", "十分"].contains(groups[0]) { return nil }
        let sign = groups[1].isEmpty ? "" : "-"
        let fraction = groups[3].isEmpty ? "" : "." + (japaneseInteger(groups[3]) ?? groups[3])
        let unit = ["パーセント", "％"].contains(groups[4]) ? "%" : groups[4]
        return sign + whole + fraction + unit
    }
}


struct PersonalDictionary {
    private let regex: NSRegularExpression?
    private let preferredFormsRegex: NSRegularExpression?
    private let replacements: [String]

    init() {
        regex = nil
        preferredFormsRegex = nil
        replacements = []
    }

    init(source: String) throws {
        var rules: [(source: String, target: String)] = []
        var seen: Set<String> = []
        let lines = source.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: .newlines)
        for (index, rawLine) in lines.enumerated() {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            guard let arrow = line.range(of: "=>") else { throw RuleError.format(index + 1) }
            let heard = line[..<arrow.lowerBound].trimmingCharacters(in: .whitespaces)
                .precomposedStringWithCanonicalMapping
            let preferred = line[arrow.upperBound...].trimmingCharacters(in: .whitespaces)
            guard !heard.isEmpty, !preferred.isEmpty else { throw RuleError.format(index + 1) }
            let key = heard.folding(options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            guard seen.insert(key).inserted else { throw RuleError.duplicate(index + 1) }
            rules.append((heard, preferred))
        }
        rules.sort {
            if $0.source.utf16.count != $1.source.utf16.count {
                return $0.source.utf16.count > $1.source.utf16.count
            }
            return $0.source < $1.source
        }

        func pattern(for phrase: String) -> String {
            let leftEdge = #"\A[\p{Latin}\p{N}_]"#
            let rightEdge = #"[\p{Latin}\p{N}_]\z"#
            let wordCharacters = #"[\p{Latin}\p{N}\p{M}_'’]"#
            var pattern = NSRegularExpression.escapedPattern(for: phrase)
            if phrase.range(of: leftEdge, options: .regularExpression) != nil {
                pattern = "(?<!\(wordCharacters))" + pattern
            }
            if phrase.range(of: rightEdge, options: .regularExpression) != nil {
                pattern += "(?!\(wordCharacters))"
            }
            return pattern
        }
        let patterns = rules.map { "(\(pattern(for: $0.source)))" }
        regex = patterns.isEmpty ? nil : try NSRegularExpression(pattern: patterns.joined(separator: "|"), options: .caseInsensitive)
        let preferredForms = Array(Set(rules.map { $0.target.precomposedStringWithCanonicalMapping })).sorted {
            if $0.utf16.count != $1.utf16.count {
                return $0.utf16.count > $1.utf16.count
            }
            return $0 < $1
        }
        let preferredPatterns = preferredForms.map { "(\(pattern(for: $0)))" }
        preferredFormsRegex = preferredPatterns.isEmpty ? nil : try NSRegularExpression(
            pattern: "(?=" + preferredPatterns.joined(separator: "|") + ")",
            options: []
        )
        replacements = rules.map(\.target)
    }

    func protectedNumberRanges(in text: String) -> [NSRange] {
        let range = NSRange(text.startIndex..., in: text)
        let heard = regex?.matches(in: text, range: range).map(\.range) ?? []
        return heard + preferredRanges(in: text, range: range)
    }

    private func preferredRanges(in text: String, range: NSRange) -> [NSRange] {
        preferredFormsRegex?.matches(in: text, range: range).compactMap { match in
            (1..<match.numberOfRanges).lazy.map { match.range(at: $0) }
                .first { $0.location != NSNotFound }
        } ?? []
    }

    func applying(to text: String, protecting manual: PersonalDictionary? = nil) -> String {
        guard let regex else { return text }
        let normalized = text.precomposedStringWithCanonicalMapping
        let fullRange = NSRange(normalized.startIndex..., in: normalized)
        let preferredRanges = preferredRanges(in: normalized, range: fullRange)
        var manualRanges = manual?.protectedNumberRanges(in: normalized) ?? []
        if manual != nil {
            // A learned spelling should never rewrite part of an address, file or identifier.
            manualRanges += Self.literalTokens.matches(in: normalized, range: fullRange).map(\.range)
        }
        let matches = regex.matches(in: normalized, range: fullRange).filter { match in
            !manualRanges.contains { NSIntersectionRange($0, match.range).length > 0 } &&
            !preferredRanges.contains { preferred in
                preferred.location <= match.range.location && NSMaxRange(preferred) >= NSMaxRange(match.range)
            }
        }
        if matches.isEmpty { return text }
        let result = NSMutableString(string: normalized)
        for match in matches.reversed() {
            guard let index = replacements.indices.first(where: { match.range(at: $0 + 1).location != NSNotFound }) else { continue }
            result.replaceCharacters(in: match.range, with: replacements[index])
        }
        return result as String
    }

    private static let literalTokens = try! NSRegularExpression(
        pattern: #"\S*[@/\\_\x60:=#\-]\S*|\S*\w\.\w\S*"#
    )

    private enum RuleError: LocalizedError {
        case format(Int)
        case duplicate(Int)

        var errorDescription: String? {
            switch self {
            case .format(let line): return "Use Heard => Preferred on line \(line). Both phrases are required."
            case .duplicate(let line): return "The heard phrase on line \(line) already has a replacement."
            }
        }
    }
}

extension PersonalDictionary {
    static func correction(from original: String, to edited: String) -> String? {
        let tokenizer = #"[\p{Latin}\p{N}_]+(?:['’][\p{Latin}\p{N}_]+)*|[^\s]"#
        func tokens(_ text: String) -> [Range<String.Index>] {
            let regex = try! NSRegularExpression(pattern: tokenizer)
            return regex.matches(in: text, range: NSRange(text.startIndex..., in: text))
                .compactMap { Range($0.range, in: text) }
        }

        let old = tokens(original)
        let new = tokens(edited)
        var start = 0
        var oldEnd = old.count
        var newEnd = new.count
        while start < min(oldEnd, newEnd), original[old[start]] == edited[new[start]] { start += 1 }
        while start < min(oldEnd, newEnd), original[old[oldEnd - 1]] == edited[new[newEnd - 1]] {
            oldEnd -= 1
            newEnd -= 1
        }
        guard (1...5).contains(oldEnd - start), (1...5).contains(newEnd - start) else { return nil }
        let heard = original[old[start].lowerBound..<old[oldEnd - 1].upperBound]
        let preferred = edited[new[start].lowerBound..<new[newEnd - 1].upperBound]
        guard heard.rangeOfCharacter(from: .letters) != nil,
              preferred.rangeOfCharacter(from: .letters) != nil,
              !heard.contains("=>"), !preferred.contains("=>"),
              !heard.contains(where: \.isNewline), !preferred.contains(where: \.isNewline) else { return nil }
        let rule = "\(heard) => \(preferred)"
        guard let dictionary = try? PersonalDictionary(source: rule),
              dictionary.applying(to: original) == edited else { return nil }
        return rule
    }
}

import CoreML
import os
import Foundation

/// English dictation only. Use the action head of Hex Cleanup Tagger 3.1.
/// Leave punctuation, case, numbers, and vocabulary to Voice.
final class CleanupTagger {
    private struct Tokenizer: Decodable {
        let vocab: [String: Int]
        let merges: [[String]]
    }
    private struct Transitions: Decodable {
        let start, end: [Double]
        let trans: [[Double]]
    }
    private let model: MLModel
    private let vocabulary: [String: Int]
    private var ranks: [String: Int] = [:]
    private let crf: Transitions
    private let pieces = try! NSRegularExpression(pattern: #"'s|'t|'re|'ve|'m|'ll|'d|[a-zA-Z]+|[0-9]+|[^a-zA-Z0-9]+"#)
    private let invalid = RecognitionError("Invalid English cleanup model.")

    init(folder: URL) throws {
        struct Tokens: Decodable { let model: Tokenizer }
        struct Metadata: Decodable { let action_crf: Transitions }
        let decoder = JSONDecoder()
        let tokens = try decoder.decode(Tokens.self, from: Data(contentsOf: folder.appendingPathComponent("tokenizer.json"))).model
        vocabulary = tokens.vocab
        for (index, pair) in tokens.merges.enumerated() where pair.count == 2 {
            ranks[pair[0] + " " + pair[1]] = index
        }
        crf = try decoder.decode(Metadata.self, from: Data(contentsOf: folder.appendingPathComponent("runtime.json"))).action_crf
        guard crf.start.count == 15, crf.end.count == 15, crf.trans.count == 15,
              crf.trans.allSatisfy({ $0.count == 15 }) else { throw invalid }
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuOnly
        model = try MLModel(contentsOf: folder.appendingPathComponent("tagger.mlmodelc"), configuration: configuration)
    }

    // Only printable ASCII is admitted, so byte-level BPE needs no Unicode byte remapping.
    private func encode(_ word: String) throws -> [Int] {
        var ids = [Int]()
        for match in pieces.matches(in: word, range: NSRange(word.startIndex..., in: word)) {
            var symbols = (word as NSString).substring(with: match.range).map(String.init)
            while symbols.count > 1 {
                var best = Int.max, at = 0
                for i in 1..<symbols.count {
                    if let rank = ranks[symbols[i-1] + " " + symbols[i]], rank < best {
                        best = rank
                        at = i
                    }
                }
                guard best != Int.max else { break }
                let right = symbols.remove(at: at)
                symbols[at-1] += right
            }
            for symbol in symbols {
                guard let id = vocabulary[symbol] else { throw invalid }
                ids.append(id)
            }
        }
        return ids
    }

    fileprivate func actions(_ words: [String]) throws -> [(state: Int, margin: Double)] {
        // Pinned tokenizer's CLS, ASR proxy (no Cohere prefix), prose, then SEP.
        var ids = [50281, 50368, 50371], starts = [Int]()
        for word in words {
            starts.append(ids.count)
            ids += try encode(word)
            guard ids.count < 512 else { throw invalid }
        }
        ids.append(50282)
        let shape: [NSNumber] = [1, NSNumber(value: ids.count)]
        let input = try MLMultiArray(shape: shape, dataType: .int32)
        let mask = try MLMultiArray(shape: shape, dataType: .int32)
        for i in ids.indices { input[i] = NSNumber(value: ids[i]); mask[i] = 1 }
        let prediction = try model.prediction(from: MLDictionaryFeatureProvider(dictionary: [
            "input_ids": input, "attention_mask": mask
        ]))
        guard let scores = prediction.featureValue(for: "action_logits")?.multiArrayValue,
              scores.shape.map(\.intValue) == [1, ids.count, 15] else { throw invalid }

        // Viterbi path. Require additional local evidence over KEEP before deleting a word.
        let states = 0..<15
        var path = [[Int]](), values = [[Double]](), prior = crf.start
        for offset in starts {
            let row = states.map { scores[offset * 15 + $0].doubleValue }
            var next = prior, back = Array(repeating: 0, count: 15)
            for j in states {
                if !path.isEmpty {
                    next[j] = -.infinity
                    for i in states {
                        let candidate = prior[i] + crf.trans[i][j]
                        if candidate > next[j] { next[j] = candidate; back[j] = i }
                    }
                }
                next[j] += row[j] + (j == 0 ? 0.2 : 0)
            }
            prior = next
            path.append(back)
            values.append(row)
        }
        let last = zip(prior, crf.end).map(+)
        var state = states.max { last[$0] < last[$1] } ?? 0
        return path.indices.reversed().map { index in
            defer { state = path[index][state] }
            return (state, values[index][state] - values[index][0])
        }.reversed()
    }
}

extension CleanupTagger {
    /// Do not guess which side of a factual correction is right. Only remove
    /// a restart if the same words follow, or an isolated hesitation.
    func cleaned(_ text: String, dictionary: PersonalDictionary) throws -> String {
        guard text.utf8.count <= 1800, text.utf8.allSatisfy({ 32...126 ~= $0 }),
              text.range(of: #"[\x60@/\\<>{}\[\]\"]|\w\.\w"#, options: .regularExpression) == nil else { return text }
        let words = text.split(separator: " ").map(String.init)
        guard (3...200).contains(words.count), words.allSatisfy({ $0.count <= 48 }),
              words.joined(separator: " ") == text else { return text }
        let senses = try actions(words)
        let plain = words.map { $0.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ",")) }
        let protected = dictionary.protectedNumberRanges(in: text)
        var drop = Set<Int>()
        var index = 0
        while index < words.count {
            let start = index
            let state = senses[start].state
            index += 1
            guard [3,4,7,8].contains(state) else { continue }
            if state == 4 || state == 8 {
                while index < words.count, senses[index].state == state + 1 { index += 1 }
                guard index < words.count, senses[index].state == state + 2 else { continue }
                index += 1
            }
            let span = start..<index
            guard span.count <= 6, index < words.count,
                  span.allSatisfy({ senses[$0].margin > 1 && words[$0].range(of: #"^[A-Za-z']+,?$"#, options: .regularExpression) != nil }) else { continue }
            if state <= 4 {
                guard ["uh", "um", "uhh", "umm", "erm", "you know", "i mean"].contains(plain[span].joined(separator: " ")) else { continue }
            } else {
                var next = index
                if ["uh","um"].contains(plain[next]) { next += 1 }
                guard next + span.count <= words.count,
                      plain[span].elementsEqual(plain[next..<(next + span.count)]),
                      !plain[span].contains(where: { ["not","no","never","very","really"].contains($0) }) else { continue }
            }
            let offset = words[..<start].reduce(0) { $0 + $1.count + 1 }
            let range = NSRange(location: offset, length: words[span].joined(separator: " ").count)
            if !protected.contains(where: { NSIntersectionRange($0,range).length > 0 }) {
                drop.formUnion(span)
            }
        }
        guard !drop.isEmpty, drop.count * 2 <= words.count else { return text }
        var kept = words.indices.filter { !drop.contains($0) }.map { words[$0] }
        if drop.contains(0), text.first?.isUppercase == true, kept[0].allSatisfy({ !$0.isUppercase }) {
            kept[0] = kept[0].prefix(1).uppercased() + kept[0].dropFirst()
        }
        return kept.joined(separator: " ")
    }
}

/// The model lives outside the app. Never wait for a download or cold start on paste.
final class EnglishCleanup {
    static let archive = modelFolderURL().appendingPathComponent("cleanup/hex-v3.zip")
    static let digest = "7fe0c6d2d0330ad0ed7ceaf82c518cef4c04b12b28dfd12490a7dca9cdc1f603"
    static let disabledKey = "voice.disableCleanup"
    private let queue = DispatchQueue(label: "local.voice.english-cleanup", qos: .userInitiated)
    private var tagger: CleanupTagger?
    private(set) var ready = false
    private(set) var busy = false
    private(set) var error: String?
    var changed: (() -> Void)?

    static func load(from archive: URL) throws -> CleanupTagger {
        let files = FileManager.default
        let scratch = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: scratch) }
        let copy = scratch.appendingPathComponent("model.zip")
        try files.copyItem(at: archive, to: copy)
        try ModelDownload.verify(copy, expected: digest)
        let unzip = Process()
        unzip.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        unzip.arguments = ["-x", "-k", copy.path, scratch.path]
        try unzip.run()
        unzip.waitUntilExit()
        guard unzip.terminationStatus == 0 else { throw RecognitionError("Could not unpack the cleanup model.") }
        let folder = scratch.appendingPathComponent("cleanup-v3")
        let compiled = try MLModel.compileModel(at: folder.appendingPathComponent("CleanupTaggerV3.mlpackage"))
        try files.moveItem(at: compiled, to: folder.appendingPathComponent("tagger.mlmodelc"))
        let model = try CleanupTagger(folder: folder)
        _ = try model.actions(["Hello", "world."])
        return model
    }

    func prepare(download: Bool = false) {
        guard !busy else { return }
        busy = true
        error = nil
        changed?()
        guard download else {
            queue.async { self.loadInstalled() }
            return
        }
        var request = URLRequest(url: URL(string: "https://api.github.com/repos/anomalyco/hex/releases/assets/830662173")!)
        request.setValue("application/octet-stream", forHTTPHeaderField: "Accept")
        let session = URLSession(configuration: .ephemeral)
        session.downloadTask(with: request) { url, response, issue in
            do {
                guard let url, (response as? HTTPURLResponse)?.statusCode == 200 else {
                    throw issue ?? RecognitionError("Could not download the cleanup model.")
                }
                try ModelDownload.verify(url, expected: Self.digest)
                try FileManager.default.createDirectory(at: Self.archive.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data(contentsOf: url).write(to: Self.archive, options: .atomic)
                self.queue.async { self.loadInstalled() }
            } catch { self.finish(error) }
        }.resume()
        session.finishTasksAndInvalidate()
    }

    private func loadInstalled() {
        do {
            tagger = try Self.load(from: Self.archive)
            finish(nil)
        } catch { finish(error) }
    }

    private func finish(_ failure: Error?) {
        DispatchQueue.main.async { [self] in
            busy = false
            error = failure?.localizedDescription
            let disabled = Settings.standard.bool(forKey: Self.disabledKey)
            ready = failure == nil && (!disabled || Settings.standard.set(false, forKey: Self.disabledKey))
            changed?()
        }
    }

    func disable() {
        guard Settings.standard.set(true, forKey: Self.disabledKey) else { return }
        ready = false
        queue.async { self.tagger = nil }
        changed?()
    }

    // Called on the recording save queue. Ignore a slow result, even if it arrives later.
    func apply(_ raw: String, dictionary: PersonalDictionary) -> String {
        let done = DispatchSemaphore(value: 0)
        let result = OSAllocatedUnfairLock(initialState: raw)
        queue.async { [self] in
            if let cleaned = try? tagger?.cleaned(raw, dictionary: dictionary) {
                result.withLock { $0 = cleaned }
            }
            done.signal()
        }
        guard done.wait(timeout: .now() + .milliseconds(100)) == .success else { return raw }
        return result.withLock { $0 }
    }
}

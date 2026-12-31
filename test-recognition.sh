#!/bin/bash
# Test output-limit recovery without loading a model or opening the live History.
set -euo pipefail
cd "$(dirname "$0")"
arch=arm64
if [[ ${VOICE_INTEL_TEST:-} == 1 && $(uname -m) == x86_64 ]]; then arch=x86_64; fi
if [[ -z ${DEVELOPER_DIR:-} && -d /Applications/Xcode.app/Contents/Developer ]]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
work=$(mktemp -d "${TMPDIR:-/tmp}/voice-test.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
[[ -f runtime.tar.gz ]] || ./rebuild-runtime.sh
tar -xzf runtime.tar.gz -C "$work"
sources=()
for src in ./*.swift; do
    if [[ $src != ./voice.swift ]]; then sources+=("$src"); fi
done
sed '/^@main$/d' voice.swift > "$work/voice.swift"
cat > "$work/Tests.swift" <<'SWIFT'
import Foundation

@main struct Tests {
    static func main() throws {
        precondition(Settings.standard.loadError == nil)
        precondition(AudioRetentionPolicy.current == .neverSave)
        let history = try TranscriptHistory()
        let file = voiceRoot.appendingPathComponent("fixture.wav")
        try Data("abc".utf8).write(to:file)
        try ModelDownload.verify(file,expected:"ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        do { try ModelDownload.verify(file); fatalError("Corrupt file accepted") }
        catch is RecognitionError { }
        let entry = try history.save(audioURL:file,rawText:"example",displayText:"example")
        precondition(entry.audioPath == nil)
        try VoiceNoteExport.save(entry)
        try VoiceNoteExport.save(entry)
        let notes = try FileManager.default.contentsOfDirectory(atPath:voiceRoot.appendingPathComponent("notes").path)
        precondition(notes.count == 1 && notes[0].hasSuffix(".md"))
        try history.delete(entry)
        let remaining = try history.search()
        precondition(remaining.isEmpty)
        print("PASS new-install privacy, download check, history and duplicate-safe notes")
        var sample = EditSample()
        precondition(!sample.check("unrelated field", original: "Get Hub"))
        precondition(sample.check("Get Hub", original: "Get Hub"))
        precondition(!sample.check("Get Hub extra", original: "Get Hub"))
        for i in 1...4 {
            precondition(sample.check("GitHub", original: "Get Hub"))
            precondition(sample.finished == (i == 4))
        }
        precondition(!sample.check("", original: "Get Hub"))
        let book = CorrectionBook()
        let before = "Please open Get Hub today."
        let after = "Please open GitHub today."
        book.observe(before, after, entry: 1)
        book.observe(before, after, entry: 1)
        precondition(book.fixes.count == 1 && book.rules.applying(to: before) == before)
        book.observe(before, after, entry: 2)
        let reloaded = CorrectionBook()
        precondition(reloaded.rules.applying(to: before) == after)
        let manual = try PersonalDictionary(source: "Get Hub => another tool")
        precondition(reloaded.rules.applying(to: before, protecting: manual) == before)
        precondition(reloaded.rules.applying(to: "Forget Hub") == "Forget Hub")
        let literal = try PersonalDictionary(source: "codes => Codex")
        let source = "codes /codes codes.org codes-test"
        precondition(literal.applying(to: source, protecting: PersonalDictionary()) == "Codex /codes codes.org codes-test")
        let savedBook = try String(contentsOf: voiceStorageDirectory().appendingPathComponent("corrections.json"), encoding: .utf8)
        precondition(!savedBook.contains("Please"))
        let exported = try HexWords.export("swift => Swift\nテスト => 試験", learned: reloaded.fixes)
        let imported = try HexWords.importing(exported, into: "テスト => 既存")
        let combined = try PersonalDictionary(source: imported.source)
        precondition(imported.added == 2 && imported.skipped == 1)
        precondition(combined.applying(to: "swift Get Hub テスト") == "Swift GitHub 既存")
        let again = try HexWords.importing(exported, into: imported.source)
        precondition(again.source == imported.source && again.added == 0)
        let fixture = #"{"format":"hex.words","version":1,"vocabulary":[{"term":"Acme","soundsLike":["ack me"]}],"replacements":[{"heard":"one","write":"two\nthree => four"}]}"#
        let parsed = try HexWords.importing(Data(fixture.utf8), into: "")
        precondition(parsed.added == 2 && parsed.skipped == 1)
        let spelling = try PersonalDictionary(source: parsed.source)
        precondition(spelling.applying(to: "ack me") == "Acme")
        do { _ = try HexWords.importing(Data("{}".utf8), into: ""); fatalError("Bad Hex file") } catch {}
        reloaded.observe(after, before, entry: 3)
        precondition(reloaded.fixes[0].blocked && reloaded.rules.applying(to: before) == before)
        reloaded.remove(reloaded.fixes[0])
        reloaded.observe(before, after, entry: 4)
        reloaded.observe(before, "Please open GetHub today.", entry: 5)
        precondition(reloaded.fixes[0].blocked)
        reloaded.clear()
        precondition(CorrectionBook().fixes.isEmpty)
        for (a,b) in [("Send 12", "Send 13"), ("Send it now", "Don't send it"), ("Delete the folder", "Delete the file"),
                      ("Yes please", "No please"), ("Short", "Short note"), ("A = name", "A = id123")] {
            precondition(LearnedFix.candidate(from: a, to: b, entry: 4) == nil)
        }
        print("PASS corrections, vetoes, dictionary priority, local storage and Hex Words v1")

        if let path = ProcessInfo.processInfo.environment["VOICE_TEST_CLEANUP"] {
            let start = Date()
            let model = try EnglishCleanup.load(from: URL(fileURLWithPath: path))
            print("Cleanup cold preparation", Int(-start.timeIntervalSinceNow * 1000), "ms")
            let examples = [
                ("I want to I want to try this again.", "I want to try this again."),
                ("Can you can you show me how this works?", "Can you show me how this works?"),
                ("Could you, uh, could you open the project?", "Could you open the project?"),
                ("I was going to, I was going to use it.", "I was going to use it."),
                ("The the first test worked.", "The first test worked."),
                ("I I want to do it.", "I want to do it.")
            ]
            let unchanged = ["Do not do not send this email.", "That was very very good.", "Please call Bob no actually call Alice.",
                "Use version 15 no 16.", "Open https://example.org/test", "I want the red, sorry, the blue one.",
                "I I need the file.\nNext line.", "今日は Swift を使う。", "The question is whether you know what this means.",
                "Don't change this path /usr/bin/env.", "This is like actually a really good idea.", "one two three",
                "Tell me about version 2.0.", "Copy 'no' literally.", "I think I think we should wait."]
            var times = [Double](), improved = 0
            for (raw, expected) in examples + unchanged.map({ ($0, $0) }) {
                let begin = Date()
                let result = try model.cleaned(raw, dictionary: PersonalDictionary())
                times.append(-begin.timeIntervalSinceNow * 1000)
                if result == expected && expected != raw { improved += 1 }
                precondition(result == raw || result == expected, "Unexpected edit: \(raw) -> \(result)")
            }
            let protected = try PersonalDictionary(source: "I want to => test")
            let original = examples[0].0
            let preserved = try model.cleaned(original, dictionary: protected)
            precondition(preserved == original)
            print("Cleanup: \(improved)/\(examples.count) restarts, \(unchanged.count) controls, median \(times.sorted()[times.count / 2]) ms, max \(times.max()!) ms")
            precondition(improved >= 4)
        }

        var calls: [Int32] = []
        let text = try recognizeBounded(64001) { offset, count in
            calls.append(count)
            if count > 32000 { return nil }
            return RecognizedTranscript(text: String(offset), words: [
                TranscriptWord(start: 0, end: 0.5, text: String(offset))
            ])
        }
        precondition(calls == [64001,32000,32001,16000,16001])
        precondition(text.text == "0 32000 48000")
        precondition(text.words.map(\.start) == [0,2,3])
        var attempts = 0
        do {
            _ = try recognizeBounded(32000) { _, _ in attempts += 1; return nil }
            fatalError("Expected bounded failure")
        } catch { precondition(attempts == 2) }
        enum Failure: Error { case other }
        attempts = 0
        do {
            _ = try recognizeBounded(64000) { _, _ in attempts += 1; throw Failure.other }
            fatalError("Other errors must propagate")
        } catch Failure.other { precondition(attempts == 1) }
        print("PASS split coverage, preserved offsets, bounded retries, other errors")
    }
}
SWIFT
xcrun swiftc -target "$arch-apple-macos15.0" -parse-as-library -swift-version 5 \
    -module-cache-path "$PWD/build.noindex/test-modules" -I "$work/Resources/module" \
    -L "$work/Frameworks" -ltranscribe -lsqlite3 -Xlinker -rpath -Xlinker "$work/Frameworks" \
    "${sources[@]}" "$work/voice.swift" "$work/Tests.swift" -o "$work/tests"
VOICE_DATA_ROOT="$work/profile" "$work/tests"

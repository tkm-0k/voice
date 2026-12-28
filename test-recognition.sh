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

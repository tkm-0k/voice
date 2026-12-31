import AppKit
import SwiftUI

struct LearnedFix: Codable, Identifiable, Equatable {
    var id: String { heard.lowercased() }
    let heard: String
    let write: String
    var examples: [Int64]
    var blocked = false
    var active: Bool { !blocked && examples.count >= 2 }

    /// Only learn small spelling changes. Don't infer intent from rewrites, numbers or commands.
    static func candidate(from original: String, to edited: String, entry: Int64) -> LearnedFix? {
        guard original.utf16.count <= 2000, edited.utf16.count <= 2000,
              let rule = PersonalDictionary.correction(from: original, to: edited) else { return nil }
        let pair = rule.components(separatedBy: " => ")
        guard pair.count == 2, pair.allSatisfy({ text in
            (4...48).contains(text.count) &&
            text.range(of: #"^[A-Za-z]+(?: [A-Za-z]+){0,2}$"#, options: .regularExpression) != nil
        }) else { return nil }
        let a = pair[0].lowercased().filter { $0 != " " }
        let b = pair[1].lowercased().filter { $0 != " " }
        guard a.first == b.first, b.difference(from: a).count <= max(2, max(a.count, b.count) / 2),
              pair.allSatisfy({ !$0.lowercased().split(separator: " ").contains(where: {
                  ["never","not","none","no","yes","only","except","without"].contains($0)
              }) }) else { return nil }
        return LearnedFix(heard: pair[0], write: pair[1], examples: [entry])
    }
}

/// Mutated on the main thread. The recognition queue gets a value snapshot.
final class CorrectionBook: ObservableObject {
    static let key = "voice.learnCorrections"
    @Published private(set) var fixes: [LearnedFix] = []
    @Published var confirm = false
    @Published private(set) var issue: String?
    private let url: URL
    private var unreadable = false
    private(set) var rules = PersonalDictionary()

    init(url: URL = voiceStorageDirectory().appendingPathComponent("corrections.json")) {
        self.url = url
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        do {
            let saved = try JSONDecoder().decode([LearnedFix].self, from: Data(contentsOf: url))
            guard saved.count <= 500, Set(saved.map(\.id)).count == saved.count else { throw CocoaError(.fileReadCorruptFile) }
            try update(saved, persist: false)
        } catch {
            unreadable = true
            issue = "Couldn't load corrections. The original file has been preserved."
        }
    }

    func observe(_ original: String, _ edited: String, entry: Int64) {
        guard !unreadable, let fix = LearnedFix.candidate(from: original, to: edited, entry: entry) else { return }
        var next = fixes
        // A correction of an automatic replacement is a veto, not a new reverse rule.
        let undo = next.indices.filter { next[$0].active && next[$0].write.lowercased() == fix.id }
        if !undo.isEmpty {
            for i in undo { next[i].blocked = true }
        } else if let i = next.firstIndex(where: { $0.id == fix.id }) {
            guard !next[i].blocked else { return }
            if next[i].write != fix.write { next[i].blocked = true }
            else if !next[i].examples.contains(entry), next[i].examples.count < 2 { next[i].examples.append(entry) }
            else { return }
        } else {
            guard next.count < 500 else { issue = "Remove an old correction to learn more."; return }
            next.insert(fix, at: 0)
        }
        save(next)
    }

    func remove(_ fix: LearnedFix) { save(fixes.filter { $0.id != fix.id }) }
    func clear() { save([]) }

    private func save(_ next: [LearnedFix]) {
        guard !unreadable else { return }
        do { try update(next, persist: true) }
        catch { issue = "Could not save corrections. " + error.localizedDescription }
    }

    private func update(_ next: [LearnedFix], persist: Bool) throws {
        let source = next.filter(\.active).map { "\($0.heard) => \($0.write)" }.joined(separator: "\n")
        let compiled = try PersonalDictionary(source: source)
        if persist {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(next).write(to: url, options: .atomic)
        }
        rules = compiled
        fixes = next
        issue = nil
    }
}

struct CorrectionReview: View {
    @ObservedObject var book: CorrectionBook
    let dismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Learned Corrections").font(.title2.bold())
            Text("Repeat a spelling fix in two different dictations to apply it. Conflicting changes pause it. Your dictionary takes priority.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let issue = book.issue { Text(issue).foregroundStyle(.red) }
            List(book.fixes) { fix in
                HStack {
                    Text(fix.heard).foregroundStyle(.secondary)
                    Image(systemName: "arrow.right")
                    Text(fix.write).fontWeight(.medium)
                    Spacer()
                    Text(fix.blocked ? "Conflict" : fix.active ? "Active" : "Seen once").foregroundStyle(.secondary)
                    Button("Forget") { book.remove(fix) }.buttonStyle(.borderless)
                }.padding(.vertical, 5)
            }.overlay {
                if book.fixes.isEmpty { Text("No corrections yet").foregroundStyle(.secondary) }
            }
            HStack {
                Button("Forget All…") { book.confirm = true }.disabled(book.fixes.isEmpty)
                    .confirmationDialog("Forget all learned corrections?", isPresented: $book.confirm) {
                        Button("Forget All", role: .destructive) { book.clear() }
                    }
                Spacer()
                Button("Done", action: dismiss).keyboardShortcut(.defaultAction)
            }
        }.padding(22).frame(width: 570, height: 400)
    }
}

/// Require an exact first sample, then a stable edit. Stop on new writing or a cleared field.
struct EditSample {
    private var last = ""
    private var count = 0
    var verified: Bool { !last.isEmpty }
    var finished: Bool { count >= 4 }

    mutating func check(_ value: String, original: String) -> Bool {
        guard !value.isEmpty, !value.contains("\n"), verified || value == original else { return false }
        if value == original { count = 0 }
        else {
            guard !value.hasPrefix(original), !value.hasSuffix(original) else { return false }
            count = last == value ? count + 1 : 1
        }
        last = value
        return true
    }
}

/// No key logger or whole-field AXValue reads. Only follow a verified, just-pasted
/// selection in a standard text control. Unsupported editors simply skip learning.
final class PasteObserver {
    private let queue = DispatchQueue(label: "local.voice.paste-observer", qos: .utility)
    private var session: UUID?

    private var pending: Cursor?

    func stop() {
        session = nil
        pending = nil
    }

    // Check the field while recognition finishes. Never delay the paste for AX.
    func prepare(pid: pid_t) {
        let cursor = Cursor(pid: pid)
        pending = cursor
        queue.async { cursor.checkEmpty() }
    }

    func follow(_ text: String, pid: pid_t, accept: @escaping (String) -> Void) {
        guard let cursor = pending, cursor.pid == pid else { return }
        stop()
        guard (4...2000).contains(text.utf16.count), !text.contains("\n") else { return }
        let id = UUID()
        session = id
        let deadline = ProcessInfo.processInfo.systemUptime + 45
        func poll() {
            guard session == id else { return }
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { stop(); return }
            queue.async { [weak self] in
                let result = cursor.sample(original: text)
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.session == id else { return }
                    if result != nil, !cursor.sampleState.finished,
                       ProcessInfo.processInfo.systemUptime < deadline {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { poll() }
                    } else {
                        self.stop()
                        if let result, cursor.sampleState.finished { accept(result) }
                    }
                }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { poll() }
    }

    private final class Cursor {
        let app: AXUIElement
        let pid: pid_t
        var field: AXUIElement?
        var sampleState = EditSample()

        init(pid: pid_t) {
            self.pid = pid
            app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, 0.15)
        }

        func checkEmpty() {
            if let (element, count) = focusedInput(), count == 0 { field = element }
        }

        private func focusedInput() -> (AXUIElement, Int)? {
            func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
                var value: CFTypeRef?
                guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
                return value
            }
            guard let focused = attribute(app, kAXFocusedUIElementAttribute),
                  CFGetTypeID(focused) == AXUIElementGetTypeID() else { return nil }
            let control = focused as! AXUIElement
            AXUIElementSetMessagingTimeout(control, 0.15)
            guard field.map({ CFEqual($0, control) }) ?? true,
                  let role = attribute(control, kAXRoleAttribute) as? String,
                  [kAXTextAreaRole, kAXTextFieldRole].contains(role),
                  attribute(control, kAXSubroleAttribute) as? String != kAXSecureTextFieldSubrole,
                  let length = attribute(control, kAXNumberOfCharactersAttribute) as? Int else { return nil }
            return (control, length)
        }

        func sample(original: String) -> String? {
            guard field != nil, let (control, length) = focusedInput(),
                  length > 0, length <= 2000, abs(length - original.utf16.count) <= 48,
                  sampleState.verified || length == original.utf16.count else { return nil }
            // Restrict automatic observation to a dictation that occupied the entire
            // empty input on arrival. Never fall back to fetching arbitrary context.
            var range = CFRange(location: 0, length: length)
            var response: CFTypeRef?
            guard let param = AXValueCreate(.cfRange, &range),
                  AXUIElementCopyParameterizedAttributeValue(control, kAXStringForRangeParameterizedAttribute as CFString,
                      param, &response) == .success, let string = response as? String,
                  sampleState.check(string, original: original) else { return nil }
            return string
        }
    }
}

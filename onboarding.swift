import SwiftUI
import AVFoundation
import AppKit
import UniformTypeIdentifiers

final class VoiceSetup: ObservableObject {
    @Published var model: String?
    @Published var mic = false
    @Published var keys = false
    @Published var paste = false
    @Published var progress: Double?
    @Published var problem = ""
    var shortcut = "Fn + Left Control"
    var finish: () -> Void = {}
    var didSelect: () -> Void = {}
    private var task: URLSessionDownloadTask?
    private var timer: Timer?

    func refresh() {
        mic = AVCaptureDevice.authorizationStatus(for:.audio) == .authorized
        keys = CGPreflightListenEventAccess()
        paste = AXIsProcessTrusted()
        model = (try? selectedModel())?.name
    }

    func request(_ permission: String) {
        switch permission {
        case "Microphone":
            if AVCaptureDevice.authorizationStatus(for:.audio) == .notDetermined {
                AVCaptureDevice.requestAccess(for:.audio) { [weak self] _ in
                    DispatchQueue.main.async { self?.refresh() }
                }
                return
            }
        case "ListenEvent": _ = CGRequestListenEventAccess()
        default: break
        }
        if let url = URL(string:"x-apple.systempreferences:com.apple.preference.security?Privacy_" + permission) {
            NSWorkspace.shared.open(url)
        }
    }

    private func use(_ file: URL) throws {
        let selected = try selectedModel(id:file.lastPathComponent)
        guard selectModel(selected) else { throw RecognitionError("Could not save your model choice.") }
        refresh()
        didSelect()
    }

    func choose() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension:"gguf") ?? .data]
        panel.message = "Choose a compatible speech model. Voice copies it into the model folder."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        problem = ""
        do {
            let target = try createModelFolder().appendingPathComponent(url.lastPathComponent)
            let isCopy = target.resolvingSymlinksInPath() != url.resolvingSymlinksInPath()
            if isCopy { try FileManager.default.copyItem(at:url,to:target) }
            do { try use(target) } catch {
                if isCopy { try? FileManager.default.removeItem(at:target) }
                throw error
            }
        } catch { problem = error.localizedDescription }
    }

    func download() {
        if let task { task.cancel(); return }
        problem = ""
        let local = modelFolderURL().appendingPathComponent(defaultModelFilename)
        if FileManager.default.fileExists(atPath:local.path) {
            do { try use(local) } catch { problem = "Check the existing file in Models → Open Model Folder." }
            return
        }
        progress = 0
        task = ModelDownload.fetch { [weak self] result in
            guard let self else { return }
            self.timer?.invalidate()
            self.task = nil
            self.progress = nil
            do { try self.use(result.get()) }
            catch let error as URLError where error.code == .cancelled { }
            catch { self.problem = error.localizedDescription }
        }
        timer = Timer.scheduledTimer(withTimeInterval:0.3,repeats:true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let task=self.task else { return }
                self.progress = min(1,Double(task.countOfBytesReceived)/Double(ModelDownload.bytes))
            }
        }
    }
}

struct SetupView: View {
    @ObservedObject var setup: VoiceSetup
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 12) {
                ParticleOrb(phase: .recording, level: 0.32, drawsOutline: false)
                    .frame(width: 64, height: 64).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 5) {
                    VoiceTitle("Set Up Voice", size: 23)
                    Text("Dictate in any app. Audio stays on your Mac.").foregroundStyle(.secondary)
                }
            }
            section("Speech Model") {
                HStack {
                    VStack(alignment: .leading, spacing: 5) {
                        VoiceTitle(setup.model == nil ? "Cohere Transcribe 2" : "Selected Model")
                        Text(setup.model ?? "2.35 GB from Hugging Face")
                            .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    }
                    Spacer()
                    if let fraction = setup.progress {
                        Text(fraction == 1 ? "Verifying…" : "\(Int(fraction * 100))%").monospacedDigit()
                        if fraction < 1 { action("Cancel", setup.download) }
                    } else {
                        action("Choose File…", setup.choose)
                        if setup.model == nil { action("Download", setup.download, primary: true) }
                    }
                }
                if !setup.problem.isEmpty {
                    Text(setup.problem).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                }
            }
            section("Permissions") {
                permission("Microphone", "Record your voice.", setup.mic, "Microphone")
                VoiceDivider()
                permission("Input Monitoring", "Start and stop with " + setup.shortcut + ".", setup.keys, "ListenEvent")
                VoiceDivider()
                permission("Accessibility", "Paste automatically or use ⌘V manually.", setup.paste, "Accessibility")
            }
            HStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 5) {
                    VoiceTitle("Audio Retention", size: 13)
                    Text(AudioRetentionPolicy.current.title + " · Change in General")
                        .foregroundStyle(.secondary)
                    Text("Dictation saves text to History and the clipboard.").foregroundStyle(.secondary)
                }
                Spacer()
                action(setup.mic && setup.model != nil ? "Done" : "Set Up Later", setup.finish, primary: true)
            }
        }.font(.system(size: 12)).padding(.horizontal, 24).padding(.top, 28).padding(.bottom, 24)
            .frame(width: 520).background(Color(nsColor: .windowBackgroundColor)).preferredColorScheme(.dark)
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            VoiceTitle(title, size: 15)
            VStack(alignment: .leading, spacing: 12, content: content)
                .padding(15).overlay { VoiceCardEdge().allowsHitTesting(false) }
        }
    }

    private func action(_ title: String, _ run: @escaping () -> Void, primary: Bool = false) -> some View {
        Button(action: run) { VoiceTitle(title, size: 12) }
            .buttonStyle(ParticleButtonStyle(selected: primary)).accessibilityLabel(title)
    }

    private func permission(_ title: String, _ detail: String, _ granted: Bool, _ key: String) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                VoiceTitle(title)
                Text(detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            if granted {
                HStack { ParticleIcon(name: "checkmark"); VoiceTitle("Ready", secondary: true) }
            } else {
                action("Allow", { setup.request(key) }).accessibilityLabel("Allow " + title)
            }
        }
    }
}

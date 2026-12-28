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

private struct SetupButton: ButtonStyle {
    var primary = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size:13,weight:.medium))
            .padding(.horizontal,14).frame(height:30)
            .foregroundStyle(primary ? Color(nsColor:.windowBackgroundColor) : Color.primary)
            .background(primary ? Color.primary : Color.primary.opacity(0.075), in: Capsule())
            .opacity(configuration.isPressed ? 0.6 : 1)
    }
}

struct SetupView: View {
    @ObservedObject var setup: VoiceSetup
    var body: some View {
        VStack(alignment:.leading,spacing:0) {
            HStack(spacing:18) {
                if let path=Bundle.main.url(forResource:"voice",withExtension:"icns"),
                   let icon=NSImage(contentsOf:path) {
                    Image(nsImage:icon).resizable().frame(width:72,height:72).clipShape(RoundedRectangle(cornerRadius:16,style:.continuous)).accessibilityHidden(true)
                }
                VStack(alignment:.leading,spacing:5) {
                    Text("Set up Voice").font(.system(size:27,weight:.semibold))
                    Text("Dictate in any app. Audio stays on this Mac.").foregroundStyle(.secondary)
                }
            }.padding(.bottom,16)
            HStack {
                VStack(alignment:.leading,spacing:5) {
                    Text(setup.model == nil ? "Cohere Transcribe 2" : "Speech model").font(.headline)
                    Text(setup.model ?? "2.35 GB from Hugging Face · Runs offline")
                        .lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                }
                Spacer()
                if let fraction=setup.progress {
                    Text(fraction == 1 ? "Verifying…" : "\(Int(fraction*100))%").monospacedDigit()
                    if fraction < 1 { Button("Cancel",action:setup.download).buttonStyle(SetupButton()) }
                } else if setup.model == nil {
                    Button("Download",action:setup.download).buttonStyle(SetupButton(primary:true))
                } else { ready }
            }
            if setup.progress == nil {
                Button("Choose a local GGUF file…",action:setup.choose)
                    .buttonStyle(.plain).foregroundStyle(.blue).padding(.top,8)
            }
            if !setup.problem.isEmpty {
                Text(setup.problem).font(.callout).foregroundStyle(.red).fixedSize(horizontal:false,vertical:true).padding(.top,6)
            }
            Divider().padding(.vertical,16)
            permission("mic","Microphone","Record your voice.",setup.mic,"Microphone")
            permission("keyboard","Input Monitoring","Start and stop with " + setup.shortcut + ".",setup.keys,"ListenEvent")
            permission("doc.on.clipboard","Accessibility","Paste automatically. Otherwise, use ⌘V.",setup.paste,"Accessibility")
            Divider().padding(.top,8).padding(.bottom,16)
            Text("Transcripts stay in History and are copied to the clipboard. You can change audio retention in General.")
                .fixedSize(horizontal:false,vertical:true).foregroundStyle(.secondary).font(.callout)
            HStack {
                Text("Save audio: " + (AudioRetentionPolicy.current == .neverSave ? "Off" : AudioRetentionPolicy.current.title)).font(.callout.weight(.medium))
                Spacer()
                Button(setup.mic && setup.model != nil ? "Done" : "Set up later",action:setup.finish)
                    .buttonStyle(SetupButton(primary:setup.mic && setup.model != nil))
            }.padding(.top,16)
        }
        .font(.system(size:13)).padding(.horizontal,30).padding(.top,26).padding(.bottom,24)
        .frame(width:500).background(Color(nsColor:.windowBackgroundColor))
    }

    private var ready: some View {
        Label("Ready",systemImage:"checkmark.circle.fill").foregroundStyle(.secondary).font(.callout)
    }
    private func permission(_ icon:String,_ title:String,_ detail:String,_ granted:Bool,_ key:String) -> some View {
        HStack(spacing:14) {
            Image(systemName:icon).font(.system(size:18)).frame(width:24)
            VStack(alignment:.leading,spacing:3) {
                Text(title).font(.headline)
                Text(detail).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            }
            Spacer()
            if granted { ready }
            else {
                Button("Allow") { setup.request(key) }.buttonStyle(SetupButton()).accessibilityLabel("Allow "+title)
            }
        }.padding(.bottom,14)
    }
}

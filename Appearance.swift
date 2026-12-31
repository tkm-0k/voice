import AppKit
import SwiftUI
import CoreText
import Combine
import ScreenCaptureKit

enum CapsulePhase: Hashable {
    case starting(at: Date)
    case recording
    case transcribing
    case result(OrbResult, startedAt: Date, fromTranscription: Bool)
    case notice(String)

    var accessibilityLabel: String {
        switch self {
        case .starting: return "Opening microphone"
        case .recording: return "Recording"
        case .transcribing: return "Transcribing"
        case .result(let result, _, _): return result.rawValue
        case .notice(let title): return title
        }
    }
}

private final class CapsulePanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

enum ParticleContrast: Equatable {
    case light, dark, outlined

    static func select(luminances: [Double], previous: Self) -> Self {
        guard !luminances.isEmpty else { return .outlined }
        let count = Double(luminances.count)
        let shadows = Double(luminances.filter { $0 < 0.30 }.count) / count
        let highlights = Double(luminances.filter { $0 > 0.70 }.count) / count
        let mixedThreshold = previous == .outlined ? 0.12 : 0.18
        if shadows > mixedThreshold && highlights > mixedThreshold { return .outlined }
        let average = luminances.reduce(0, +) / count
        switch previous {
        case .light: return average > 0.55 ? .dark : .light
        case .dark: return average < 0.45 ? .light : .dark
        case .outlined: return average > 0.50 ? .dark : .light
        }
    }

    static func select(image: CGImage, previous: Self) -> Self {
        let side = 24
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        return pixels.withUnsafeMutableBytes { buffer in
            guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(data: buffer.baseAddress, width: side, height: side,
                                          bitsPerComponent: 8, bytesPerRow: side * 4, space: colorSpace,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
                return .outlined
            }
            context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
            var luminances: [Double] = []
            for y in 0..<side {
                for x in 0..<side {
                    let radius = hypot(Double(x) + 0.5 - Double(side) / 2,
                                       Double(y) + 0.5 - Double(side) / 2)
                    guard radius < Double(side) / 2 else { continue }
                    let offset = (y * side + x) * 4
                    guard buffer[offset + 3] > 240 else { continue }
                    let luminance = 0.2126 * Double(buffer[offset]) + 0.7152 * Double(buffer[offset + 1])
                        + 0.0722 * Double(buffer[offset + 2])
                    luminances.append(luminance / 255)
                }
            }
            return select(luminances: luminances, previous: previous)
        }
    }
}

final class RecordingCapsule: ObservableObject {
    @Published private(set) var phase: CapsulePhase?
    @Published private(set) var level: Float = 0
    @Published private(set) var processingFrame: Date?
    @Published private(set) var particleContrast: ParticleContrast = .outlined
    private(set) var processingStart: Date?
    private var processingTimer: Timer?
    private var panel: NSPanel?
    private var hideTimer: Timer?
    private var hidePanelWork: DispatchWorkItem?
    private var backgroundSamplingTask: Task<Void, Never>?
    fileprivate static let fadeDuration = 0.28

    var adaptiveColorEnabled = UserDefaults.standard.bool(forKey: "adaptiveParticleColor") {
        didSet {
            UserDefaults.standard.set(adaptiveColorEnabled, forKey: "adaptiveParticleColor")
            if !adaptiveColorEnabled { stopBackgroundSampling() }
        }
    }

    static var hasBackgroundSamplingPermission: Bool { CGPreflightScreenCaptureAccess() }

    @discardableResult static func requestBackgroundSamplingPermission() -> Bool {
        CGRequestScreenCaptureAccess()
    }

    func showResult(_ result: OrbResult) {
        if case .result(let current, _, _) = phase, current == result { return }
        show(.result(result, startedAt: .now, fromTranscription: phase == .transcribing))
    }

    func show(_ phase: CapsulePhase) {
        hideTimer?.invalidate()
        hidePanelWork?.cancel()
        let duration: TimeInterval?
        switch phase {
        case .result:
            duration = 1.9
        case .notice:
            duration = 2.6
        case .transcribing:
            duration = nil
        case .starting, .recording:
            level = 0
            duration = nil
        }
        self.phase = phase
        updateProcessingTimer(active: phase == .transcribing)

        if panel?.isVisible != true {
            let panel = panel ?? makePanel()
            self.panel = panel
            let pointer = NSEvent.mouseLocation
            if let screen = NSScreen.screens.first(where: { $0.frame.contains(pointer) }) ?? NSScreen.main {
                let area = screen.visibleFrame
                panel.setFrameOrigin(NSPoint(x: area.midX - panel.frame.width / 2, y: area.minY + 12))
            }
            panel.orderFrontRegardless()
        }
        if case .notice = phase {
            stopBackgroundSampling()
        } else {
            startBackgroundSampling()
        }
        if let duration {
            let timer = Timer(timeInterval: duration, repeats: false) { [weak self] _ in self?.hide() }
            hideTimer = timer
            RunLoop.main.add(timer, forMode: .common)
        }
    }

    static func displayLevel(rms: Float, previous: Float) -> Float {
        let db = 20 * log10(max(0.000001, rms.isFinite ? rms : 0))
        let target = min(1, max(0, (db + 48) / 21))
        let next = previous + (target - previous) * (target > previous ? 1.0 : 0.32)
        return next < 0.01 ? 0 : next
    }

    func updateLevel(_ rms: Float) {
        level = Self.displayLevel(rms: rms, previous: level)
    }

    func hide() {
        hideTimer?.invalidate()
        hideTimer = nil
        guard phase != nil else { return }
        phase = nil
        stopBackgroundSampling()
        updateProcessingTimer(active: false)
        let delay = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : Self.fadeDuration
        let hidePanel = DispatchWorkItem { [weak self] in self?.panel?.orderOut(nil) }
        hidePanelWork = hidePanel
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: hidePanel)
    }

    private func startBackgroundSampling() {
        guard adaptiveColorEnabled, backgroundSamplingTask == nil, Self.hasBackgroundSamplingPermission,
              let panel, let screen = panel.screen,
              let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return }
        let screenID = CGDirectDisplayID(number.uint32Value)
        let panelID = CGWindowID(panel.windowNumber)
        let screenFrame = screen.frame
        let panelFrame = panel.frame
        let configuration = SCStreamConfiguration()
        configuration.sourceRect = CGRect(x: panelFrame.midX - screenFrame.minX - 34,
                                          y: screenFrame.maxY - panelFrame.midY - 34,
                                          width: 68, height: 68)
        configuration.width = 24
        configuration.height = 24
        configuration.showsCursor = false
        configuration.capturesAudio = false
        configuration.scalesToFit = true

        backgroundSamplingTask = Task { @MainActor [weak self] in
            var filter: SCContentFilter?
            while !Task.isCancelled && self != nil && Self.hasBackgroundSamplingPermission {
                var delay = Duration.milliseconds(400)
                do {
                    if filter == nil {
                        let content = try await SCShareableContent.current
                        guard !Task.isCancelled else { return }
                        if let display = content.displays.first(where: { $0.displayID == screenID }) {
                            if let window = content.windows.first(where: { $0.windowID == panelID }) {
                                filter = SCContentFilter(display: display, excludingWindows: [window])
                            } else if let voice = content.applications.first(where: {
                                $0.processID == ProcessInfo.processInfo.processIdentifier
                            }) {
                                filter = SCContentFilter(display: display, excludingApplications: [voice], exceptingWindows: [])
                            }
                        }
                    }
                    if let filter {
                        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
                        guard !Task.isCancelled, let self else { return }
                        let contrast = ParticleContrast.select(image: image, previous: self.particleContrast)
                        if contrast != self.particleContrast { self.particleContrast = contrast }
                    } else {
                        self?.particleContrast = .outlined
                        delay = .seconds(2)
                    }
                } catch {
                    guard !Task.isCancelled else { return }
                    self?.particleContrast = .outlined
                    filter = nil
                    delay = .seconds(2)
                }
                try? await Task.sleep(for: delay)
            }
            if !Task.isCancelled { self?.particleContrast = .outlined }
        }
    }

    private func stopBackgroundSampling() {
        backgroundSamplingTask?.cancel()
        backgroundSamplingTask = nil
        particleContrast = .outlined
    }

    private func updateProcessingTimer(active: Bool) {
        processingTimer?.invalidate()
        processingTimer = nil
        processingStart = active ? .now : nil
        processingFrame = processingStart
        guard active, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let timer = Timer(timeInterval: 1.0 / 24, repeats: true) { [weak self] _ in
            self?.processingFrame = .now
        }
        processingTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func makePanel() -> NSPanel {
        let panel = CapsulePanel(contentRect: NSRect(x: 0, y: 0, width: 360, height: 76),
                                 styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.isMovable = false
        panel.ignoresMouseEvents = true
        panel.setAccessibilityLabel("Voice recording status")
        panel.contentView = NSHostingView(rootView: CapsuleContent(capsule: self))
        return panel
    }
}

private struct CapsuleContent: View {
    @ObservedObject var capsule: RecordingCapsule

    var body: some View {
        RecordingCapsuleView(phase: capsule.phase, level: capsule.level, processingFrame: capsule.processingFrame,
                             processingStart: capsule.processingStart, particleContrast: capsule.particleContrast)
    }
}

struct RecordingCapsuleView: View {
    let phase: CapsulePhase?
    let level: Float
    var processingFrame: Date? = nil
    var processingStart: Date? = nil
    var particleContrast: ParticleContrast = .outlined
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            if let phase {
                Group {
                    switch phase {
                    case .notice(let title):
                        Text(title)
                            .font(.system(size: 13, weight: .medium))
                            .padding(.horizontal, 14)
                            .frame(height: 36)
                            .foregroundStyle(.white)
                            .background(.black, in: Capsule())
                    case .transcribing:
                        let orb = ParticleOrb(phase: phase, level: Double(level), processingStart: processingStart, contrast: particleContrast)
                        let frame = processingFrame ?? .now
                        orb.frame(at: frame, reduceMotion: reduceMotion)
                            .frame(width: 68, height: 68)
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel(phase.accessibilityLabel)
                    default:
                        ParticleOrb(phase: phase, level: Double(level), contrast: particleContrast)
                            .frame(width: 68, height: 68)
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel(phase.accessibilityLabel)
                    }
                }
                .transition(.asymmetric(insertion: .identity, removal: .opacity))
            }
        }
        .frame(width: 360, height: 76)
        .preferredColorScheme(.dark)
        .animation(reduceMotion ? nil : .easeOut(duration: RecordingCapsule.fadeDuration), value: phase)
    }
}


enum OrbResult: String {
    case recoverable = "Recording available to retry"
    case failure = "Recording unavailable"

    fileprivate var strokes: [(CGPoint, CGPoint)] {
        switch self {
        case .recoverable:
            return [(CGPoint(x: 0, y: -0.7), CGPoint(x: 0, y: 0.13)),
                    (CGPoint(x: 0, y: 0.58), CGPoint(x: 0, y: 0.66))]
        case .failure:
            return [(CGPoint(x: -0.56, y: -0.56), CGPoint(x: 0.56, y: 0.56)),
                    (CGPoint(x: 0.56, y: -0.56), CGPoint(x: -0.56, y: 0.56))]
        }
    }
}

struct ParticleOrb: View, Animatable {
    let phase: CapsulePhase
    var level: Double
    var processingStart: Date? = nil
    var contrast: ParticleContrast = .outlined
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var animatableData: Double {
        get { level }
        set { level = newValue }
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60, paused: reduceMotion)) { frame in
            self.frame(at: frame.date, reduceMotion: reduceMotion)
        }
    }

    func frame(at date: Date, reduceMotion: Bool) -> some View {
        Canvas { context, size in
            draw(in: context, size: size, date: date, reduceMotion: reduceMotion)
        }
    }

    @MainActor static func menuBarImage(from artwork: NSImage) -> NSImage? {
        guard let source = artwork.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let size = 84
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bytesPerRow = size * 4
        guard let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8,
                                      bytesPerRow: bytesPerRow, space: colorSpace,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let pixels = context.data?.assumingMemoryBound(to: UInt8.self) else { return nil }

        context.interpolationQuality = .high
        let crop = CGFloat(size) * 0.09
        context.draw(source, in: CGRect(x: -crop, y: -crop, width: CGFloat(size) + 2 * crop,
                                        height: CGFloat(size) + 2 * crop))
        for offset in stride(from: 0, to: bytesPerRow * size, by: 4) {
            let light = Double(max(pixels[offset], pixels[offset + 1], pixels[offset + 2])) / 255
            pixels[offset + 3] = UInt8(min(1, 1.45 * pow(max(0, light - 0.01), 0.66)) * 255)
            pixels[offset] = 0
            pixels[offset + 1] = 0
            pixels[offset + 2] = 0
        }
        guard let mask = context.makeImage() else { return nil }
        let icon = NSImage(cgImage: mask, size: NSSize(width: 21, height: 21))
        icon.isTemplate = true
        return icon
    }

    private func draw(in context: GraphicsContext, size: CGSize, date: Date, reduceMotion: Bool) {
        let result: OrbResult?
        let progress: Double
        let transcribing: Bool
        if case .result(let outcome, let start, let fromTranscription) = phase {
            result = outcome
            transcribing = fromTranscription
            progress = reduceMotion ? 1 : min(1, max(0, date.timeIntervalSince(start) / 0.72))
        } else {
            result = nil
            transcribing = phase == .transcribing
            progress = 0
        }
        let t = reduceMotion ? 0 : date.timeIntervalSinceReferenceDate
        let mix = progress * progress * (3 - 2 * progress)
        let strokes = result?.strokes ?? []
        let w = min(size.width, size.height)
        let recording = phase == .recording || phase == .transcribing
        let voice = recording ? max(0, min(level, 1)) : 0
        let elapsed = processingStart.map { max(0, date.timeIntervalSince($0)) } ?? 1
        let processing = transcribing ? (reduceMotion ? 1 : min(1, elapsed / 0.18)) : 0
        let energy = reduceMotion ? 0 : voice + (0.46 - voice) * processing
        let responsive = recording && !reduceMotion
        var scale = 1.0
        if case .starting(let start) = phase, !reduceMotion {
            let elapsed = max(0, date.timeIntervalSince(start))
            scale += 0.12 * exp(-elapsed * 3) * cos(elapsed * 8)
        }
        let radius = w * (responsive ? 0.284 + 0.119 * voice : 0.375 + 0.003 * sin(t * 1.6)) * scale
        let rippleStrength = responsive ? 0.30 + 0.78 * voice : 1.0
        let intensity = recording ? 0.62 + 0.86 * voice + processing * 0.12 : 1.0
        let rot = t * 0.12
        let c = cos(rot), s = sin(rot)
        var paths = Array(repeating: Path(), count: 16)
        var outlines = Array(repeating: Path(), count: 16)
        for (index, p) in Self.particles.enumerated() {
            let x = p.x*c+p.z*s
            let z = p.z*c-p.x*s
            let y = p.y*0.96-z*0.28
            let depth = p.y*0.28+z*0.96
            let rim = exp(-depth*depth*14)
            let a = atan2(y, x)
            let front = sin(4*a-1.38*t+depth*3.2)
            let crest = sin(9*a+2.0*t+depth*6+front)
            let pulse = pow(0.5+0.5*sin(5*a-2.3*t+front), 3)
            let fold = sin(16*a-2.6*t+depth*11+crest*1.4)
            let movement = 0.032*front+0.026*crest+0.018*fold
            let spray = p.travel>0.73 ? p.scatter*(0.04+0.12*pulse) : p.scatter*0.014
            let filament = sin(depth*26+3*front+2*fold-2.25*t)
            let ridge = sin(depth*13+crest*1.5+front+t*1.5)
            let dr = (0.76+0.59*energy)*movement+spray+0.015*filament+0.049*ridge
            let current = cos(9*x-5*y+depth*4+t*1.4)
            let twist = sin(6*y+depth*4-1.28*t+current*1.6)
            let sweep = processing * pow(0.5 + 0.5 * cos(a - 3.8 * t + 1.6 * depth), 5)
            let r = radius * (1 + rippleStrength * (rim * dr + 0.046 * twist * current) + 0.018 * sweep)
            let dx = r*x+radius*0.068*twist*depth
            let dy = r*y+radius*0.059*current*depth
            let interior = 0.045+0.14*max(0, depth)+0.055*twist
            let lightWave = 0.45+0.41*pulse+0.20*crest+0.12*filament+0.15*ridge
            let brightness = (interior+rim*lightWave)*(0.29+0.94*p.brightness)
            let star = p.strokeScatter>0.994 ? 0.42 : 0.0
            var light = max(0, min(1, intensity * (brightness + star) + sweep * (0.28 + rim * 0.24)))
            var point = CGPoint(x: dx, y: dy)
            if let result {
                let segment: Int
                switch result {
                case .recoverable: segment = index % 5 == 0 ? 1 : 0
                case .failure: segment = index % 2
                }
                let (start, end) = strokes[segment]
                let along = p.travel
                let width = result == .recoverable && segment == 1 ? 0.09 : 0.075
                let jitter = 2 * p.strokeScatter - 1
                let drift = reduceMotion ? 0 : sin(t * 1.1 + Double(index) * 3.2) * 0.014
                let targetRadius = min(size.width, size.height) * 0.36
                let targetX = (start.x + (end.x - start.x) * along + p.scatter * width + drift) * targetRadius
                let targetY = (start.y + (end.y - start.y) * along + jitter * width + drift) * targetRadius
                point.x += (targetX - point.x) * mix
                point.y += (targetY - point.y) * mix
                light += (p.brightness * 0.85 - light) * mix
            }
            guard light >= 0.031 else { continue }
            let dot = w * (recording ? 0.0105 + 0.0025 * voice : 0.0115) * (0.62 + 0.45 * p.brightness + 0.28 * rim + star)
            let rect = CGRect(x: w / 2 + point.x - dot / 2, y: w / 2 + point.y - dot / 2, width: dot, height: dot)
            paths[Int(light * 15)].addEllipse(in: rect)
            if contrast == .outlined {
                outlines[Int(light * 15)].addEllipse(in: rect.insetBy(dx: -0.32, dy: -0.32))
            }
        }
        if contrast == .outlined {
            for (i, path) in outlines.enumerated() {
                context.fill(path, with: .color(.black.opacity(min(1, (Double(i) + 0.45) / 12))))
            }
        }
        let color: Color = contrast == .dark ? .black : .white
        for (i, path) in paths.enumerated() {
            context.fill(path, with: .color(color.opacity((Double(i) + 0.45) / 15.5)))
        }
    }

    private struct Particle {
        let x: Double
        let y: Double
        let z: Double
        let scatter: Double
        let brightness: Double
        let travel: Double
        let strokeScatter: Double
    }

    private static let particles = shell(42)

    private static func shell(_ rows: Int) -> [Particle] {
        var dots = [Particle]()
        for row in 0..<rows {
            let phi = Double.pi * ((Double(row)+0.5)/Double(rows)-0.5)
            let n = max(4, Int(2*Double(rows)*cos(phi)))
            for col in 0..<n {
                let a = 2*Double.pi*Double(col)/Double(n)
                let id = UInt32(dots.count+101)
                let noise = unitNoise(id)
                dots.append(Particle(x: cos(phi)*sin(a), y: sin(phi), z: cos(phi)*cos(a),
                    scatter: 2*noise-1, brightness: unitNoise(id+40000), travel: unitNoise(id+80000),
                    strokeScatter: unitNoise(id+120000)))
            }
        }
        return dots
    }
    private static func unitNoise(_ seed: UInt32) -> Double {
        var bits = seed &+ 0x9e3779b9
        bits = (bits ^ (bits >> 16)) &* 0x85ebca6b
        bits = (bits ^ (bits >> 13)) &* 0xc2b2ae35
        return Double(bits ^ (bits >> 16)) / Double(UInt32.max)
    }

}


private typealias ParticleState<Value> = SwiftUI.State<Value>

struct ParticleLettering: View {
    let text: String
    let cloud: LetterCloud
    let intensity: Double
    let nativeScroll: Bool
    @Environment(\.accessibilityReduceMotion) private var reducedMotion
    @ParticleState private var started = Date.now
    @ParticleState private var settled = false
    @ParticleState private var visibilityPass = 0

    init(_ text: String, size: CGFloat, intensity: Double = 1, nativeScroll: Bool = false) {
        self.text = text
        self.intensity = intensity
        self.nativeScroll = nativeScroll
        cloud = LetterCloud(text, size: size)
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: reducedMotion || settled)) { frame in
            let elapsed = frame.date.timeIntervalSince(started)
            Canvas { context, size in
                let progress = reducedMotion || settled ? 1 : min(1, max(0, elapsed / 0.76))
                let travel = 1 - pow(1 - progress, 3)
                let orbit = sin(progress * .pi) * (1 - progress)
                let legibility = max(0, (progress - 0.45) / 0.55)
                if let outline = cloud.outline {
                    var base = context
                    base.opacity = intensity * 0.68 * legibility
                    base.draw(Image(decorative: outline, scale: 3), in: CGRect(origin: .zero, size: size))
                }
                for bucket in 0..<4 {
                    var path = Path()
                    for dot in cloud.dots where dot.bucket == bucket {
                        let x = dot.x + dot.fromX * (1 - travel) + orbit * dot.fromY * 0.48
                        let y = dot.y + dot.fromY * (1 - travel) - orbit * dot.fromX * 0.42
                        let radius = dot.radius * (0.7 + 0.3 * travel)
                        path.addEllipse(in: CGRect(x: x - radius, y: y - radius,
                                                   width: radius * 2, height: radius * 2))
                    }
                    let brightness = (0.56 + Double(bucket) * 0.14) * (0.42 + 0.58 * progress)
                    context.fill(path, with: .color(.white.opacity(brightness * intensity * (1 - 0.29 * legibility))))
                }
            }
            .frame(width: cloud.width, height: cloud.height)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(text)
        .background {
            if nativeScroll { ParticleClipVisibility { visibilityPass += 1 } }
        }
        .onScrollVisibilityChange(threshold: 0.25) { visible in
            if visible { visibilityPass += 1 }
        }
        .task(id: visibilityPass) {
            started = .now
            settled = false
            try? await Task.sleep(for: .milliseconds(775))
            if !Task.isCancelled { settled = true }
        }
    }
}

private struct ParticleClipVisibility: NSViewRepresentable {
    let onVisible: () -> Void

    func makeNSView(context: Context) -> Tracker { Tracker() }
    func updateNSView(_ view: Tracker, context: Context) { view.onVisible = onVisible }

    final class Tracker: NSView {
        var onVisible: (() -> Void)?
        private var visible = false
        private weak var clip: NSClipView?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self)
            visible = false
            clip = window == nil ? nil : enclosingScrollView?.contentView
            if let clip {
                clip.postsBoundsChangedNotifications = true
                NotificationCenter.default.addObserver(self, selector: #selector(checkVisibility),
                    name: NSView.boundsDidChangeNotification, object: clip)
            }
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        @objc private func checkVisibility() {
            guard let clip, bounds.height > 0 else { return }
            let intersection = convert(bounds, to: clip).intersection(clip.bounds)
            let next = !intersection.isNull && intersection.height >= bounds.height * 0.25
            if next && !visible {
                DispatchQueue.main.async { [weak self] in self?.onVisible?() }
            }
            visible = next
        }

        override func layout() {
            super.layout()
            checkVisibility()
        }
    }
}

struct LetterCloud {
    struct Dot {
        let x: CGFloat
        let y: CGFloat
        let fromX: CGFloat
        let fromY: CGFloat
        let radius: CGFloat
        let bucket: Int
    }

    let width: CGFloat
    let height: CGFloat
    let dots: [Dot]
    let outline: CGImage?

    init(_ text: String, size: CGFloat) {
        let font = NSFont.systemFont(ofSize: size, weight: .semibold)
        let attributed = NSAttributedString(string: text, attributes: [
            .font: font, .foregroundColor: NSColor.white, .kern: size >= 20 ? 0.9 : 0.55
        ])
        let line = CTLineCreateWithAttributedString(attributed)
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        let advance = CTLineGetTypographicBounds(line, &ascent, &descent, nil)
        let scale: CGFloat = 3
        let pixelWidth = max(1, Int(ceil((advance + 4) * scale)))
        let pixelHeight = max(1, Int(ceil((ascent + descent + 2) * scale)))
        width = CGFloat(pixelWidth) / scale
        height = CGFloat(pixelHeight) / scale
        guard let context = CGContext(data: nil, width: pixelWidth, height: pixelHeight, bitsPerComponent: 8,
                                      bytesPerRow: pixelWidth * 4, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let pixels = context.data?.assumingMemoryBound(to: UInt8.self) else {
            dots = []
            outline = nil
            return
        }
        context.scaleBy(x: scale, y: scale)
        context.textPosition = CGPoint(x: 2, y: descent + 1)
        CTLineDraw(line, context)
        outline = context.makeImage()

        let spacing = size >= 20 ? 5 : 3
        var points: [Dot] = []
        for row in stride(from: 1, to: pixelHeight, by: spacing) {
            for column in stride(from: 1, to: pixelWidth, by: spacing) {
                let seed = Double(row * pixelWidth + column)
                let offsetX = sin(seed * 2.381)
                let offsetY = sin(seed * 5.121)
                let x = min(pixelWidth - 1, max(0, column + Int(offsetX.rounded())))
                let y = min(pixelHeight - 1, max(0, row + Int(offsetY.rounded())))
                let alpha = pixels[(y * pixelWidth + x) * 4 + 3]
                guard alpha > 90 else { continue }
                points.append(Dot(x: CGFloat(x) / scale, y: CGFloat(y) / scale,
                                  fromX: CGFloat(sin(seed * 3.2) * 21 + offsetY * 5),
                                  fromY: CGFloat(cos(seed * 1.9) * 10),
                                  radius: CGFloat(size >= 20 ? 0.62 + 0.28 * abs(offsetX) : 0.41 + 0.16 * abs(offsetX)),
                                  bucket: min(3, Int(alpha) / 72)))
            }
        }
        dots = points
    }
}

struct ParticleCardEdge: View {
    var cornerRadius: CGFloat = 12

    var body: some View {
        Canvas { context, size in
            let inset: CGFloat = 1
            let radius = min(cornerRadius - inset, (min(size.width, size.height) - 2 * inset) / 2)
            guard radius > 0 else { return }
            let left = inset, right = size.width - inset
            let top = inset, bottom = size.height - inset
            var layers = Array(repeating: Path(), count: 3)
            var index = 0

            func dot(_ x: CGFloat, _ y: CGFloat) {
                index += 1
                let noise = sin(Double(index) * 7.325)
                let jitter = CGFloat(noise * 0.34)
                let width = CGFloat(0.55 + 0.5 * abs(noise))
                layers[index % 3].addEllipse(in: CGRect(x: x + jitter - width / 2,
                    y: y - jitter - width / 2, width: width, height: width))
            }

            for x in stride(from: left + radius, through: right - radius, by: 2.4) {
                dot(x, top)
                dot(x, bottom)
            }
            for y in stride(from: top + radius, through: bottom - radius, by: 2.4) {
                dot(left, y)
                dot(right, y)
            }
            let corners = [
                (right - radius, top + radius, -Double.pi / 2),
                (right - radius, bottom - radius, 0),
                (left + radius, bottom - radius, Double.pi / 2),
                (left + radius, top + radius, Double.pi)
            ]
            for (x, y, angle) in corners {
                let step = 2.4 / radius
                for offset in stride(from: step, to: Double.pi / 2, by: step) {
                    dot(x + cos(angle + offset) * radius, y + sin(angle + offset) * radius)
                }
            }

            context.stroke(RoundedRectangle(cornerRadius: cornerRadius).path(in: CGRect(origin: .zero, size: size).insetBy(dx: 0.5, dy: 0.5)),
                           with: .color(.white.opacity(0.07)), lineWidth: 1)
            for (index, layer) in layers.enumerated() {
                context.fill(layer, with: .color(.white.opacity(0.17 + 0.10 * Double(index))))
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

struct ParticleDivider: View {
    var vertical = false

    var body: some View {
        Canvas { context, size in
            let length = vertical ? size.height : size.width
            for (index, offset) in stride(from: CGFloat(1), to: length, by: 2).enumerated() {
                let diameter = index % 5 == 0 ? 1.0 : 0.66
                let point = vertical ? CGPoint(x: size.width / 2, y: offset) : CGPoint(x: offset, y: size.height / 2)
                let rect = CGRect(x: point.x - diameter / 2, y: point.y - diameter / 2,
                                  width: diameter, height: diameter)
                context.fill(Path(ellipseIn: rect), with: .color(.white.opacity(index % 5 == 0 ? 0.33 : 0.19)))
            }
        }
        .frame(width: vertical ? 1 : nil, height: vertical ? nil : 1)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

struct ParticleControl: ViewModifier {
    var highlighted = false

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(.white.opacity(highlighted ? 0.15 : 0.045), in: RoundedRectangle(cornerRadius: 6))
            .overlay { ParticleCardEdge(cornerRadius: 6) }
    }
}

struct ParticleButtonStyle: ButtonStyle {
    var selected = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.modifier(ParticleControl(highlighted: selected || configuration.isPressed))
    }
}

struct ParticleIcon: View {
    let name: String

    var body: some View {
        Canvas { context, size in
            guard let symbol = context.resolveSymbol(id: name) else { return }
            context.drawLayer { layer in
                layer.draw(symbol, at: CGPoint(x: size.width / 2, y: size.height / 2))
                layer.blendMode = .destinationIn
                layer.drawLayer { grain in
                    let rect = CGRect(origin: .zero, size: size)
                    grain.fill(Path(rect), with: .color(.white.opacity(0.54)))
                    var dots = Path()
                    for y in stride(from: CGFloat(1), to: size.height, by: 1.7) {
                        for x in stride(from: CGFloat(1), to: size.width, by: 1.7) {
                            let jitter = sin(x * y * 0.41) * 0.27
                            dots.addEllipse(in: CGRect(x: x + jitter, y: y - jitter, width: 0.86, height: 0.86))
                        }
                    }
                    grain.fill(dots, with: .color(.white))
                }
            }
        } symbols: {
            Image(systemName: name)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white)
                .tag(name)
        }
        .frame(width: 17, height: 17)
        .accessibilityHidden(true)
    }
}

struct ParticleFill: View {
    let density: Double
    var seed = 0

    var body: some View {
        Canvas { context, size in
            let rows: Int = max(1, Int(size.height / 1.8))
            let columns: Int = max(1, Int(size.width / 1.8))
            let base: Int = seed * 317 + 1
            for bucket in 0..<3 {
                var path = Path()
                for row in 0..<rows {
                    let rowBase: Int = base + row * 131
                    for column in 0..<columns {
                        let index = Double(rowBase + column * 29)
                        let random = abs(sin(index * 49.7))
                        guard random < 0.10 + density * 0.88, (row + column) % 3 == bucket else { continue }
                        let x = 0.8 + Double(column) * 1.8 + sin(index * 6.1) * 0.55
                        let y = 0.8 + Double(row) * 1.8 + cos(index * 9.4) * 0.55
                        let radius = 0.27 + 0.30 * density + 0.12 * random
                        path.addEllipse(in: CGRect(x: x - radius, y: y - radius, width: radius * 2, height: radius * 2))
                    }
                }
                context.fill(path, with: .color(.white.opacity(0.14 + density * 0.60 + Double(bucket) * 0.10)))
            }
        }
        .background(Color(white: 0.14))
        .clipShape(RoundedRectangle(cornerRadius: 2))
        .accessibilityHidden(true)
    }
}

struct VoiceTitle: View {
    let text: String
    let size: CGFloat
    var secondary = false
    let nativeScroll: Bool

    init(_ text: String, size: CGFloat = 13, secondary: Bool = false, nativeScroll: Bool = false) {
        self.text = text
        self.size = size
        self.secondary = secondary
        self.nativeScroll = nativeScroll
    }

    var body: some View {
        ParticleLettering(text, size: size, intensity: secondary ? 0.83 : 1, nativeScroll: nativeScroll)
    }
}

struct VoiceDivider: View {

    var body: some View {
        ParticleDivider()
    }
}

struct VoiceButtonLabel: View {
    let title: String
    let icon: String?
    var iconOnly = false

    var body: some View {
        HStack(spacing: 4) {
            if let icon { ParticleIcon(name: icon) }
            if !iconOnly { ParticleLettering(title, size: 12) }
        }
        .modifier(ParticleControl())
        .accessibilityLabel(title)
    }
}

private struct VoiceButtonAppearance: ViewModifier {

    func body(content: Content) -> some View {
        content.buttonStyle(.plain)
    }
}

extension View {
    func voiceButtonAppearance() -> some View { modifier(VoiceButtonAppearance()) }
}

struct VoiceCardEdge: View {

    var body: some View {
        ParticleCardEdge()
    }
}

/// Keep NSButton's switch semantics, keyboard navigation and accessibility.
/// Draw the indicator separately so the label never receives a button bezel.
final class VoiceCheckbox: NSButton {
    init(_ label: String, target: AnyObject?, action: Selector?) {
        super.init(frame: .zero)
        setButtonType(.switch)
        isBordered = false
        title = label
        font = .systemFont(ofSize: NSFont.systemFontSize)
        self.target = target
        self.action = action
        setAccessibilityLabel(label)
        setContentHuggingPriority(.required, for: .horizontal)
    }

    required init?(coder: NSCoder) { nil }

    private var caption: NSAttributedString {
        NSAttributedString(string: title, attributes: [
            .font: font ?? NSFont.systemFont(ofSize: NSFont.systemFontSize),
            .foregroundColor: isEnabled ? NSColor.labelColor : NSColor.disabledControlTextColor
        ])
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: 23 + ceil(caption.size().width), height: 24)
    }

    override func draw(_ dirtyRect: NSRect) {
        let checked = state == .on
        let ink = NSColor.labelColor
        let alpha: CGFloat = !isEnabled ? 0.35 : isHighlighted ? 0.60 : 1
        let rect = NSRect(x: 0.5, y: bounds.midY - 7.5, width: 15, height: 15)
        let box = NSBezierPath(roundedRect: rect, xRadius: 4, yRadius: 4)
        ink.withAlphaComponent(checked ? alpha : 0.055 * alpha).setFill()
        box.fill()
        ink.withAlphaComponent((checked ? 0.85 : 0.45) * alpha).setStroke()
        box.stroke()
        if checked {
            let mark = NSBezierPath()
            mark.lineCapStyle = .round
            mark.lineJoinStyle = .round
            mark.lineWidth = 1.9
            let direction: CGFloat = isFlipped ? 1 : -1
            mark.move(to: NSPoint(x: 4, y: rect.midY))
            mark.line(to: NSPoint(x: 7, y: rect.midY + 3 * direction))
            mark.line(to: NSPoint(x: 12, y: rect.midY - 3 * direction))
            NSColor.textBackgroundColor.setStroke()
            mark.stroke()
        }
        let label = caption
        label.draw(at: NSPoint(x: 23, y: floor(bounds.midY - label.size().height / 2)))
    }
}

final class VoiceParticleOverlay: NSHostingView<AnyView> {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    static func attach<Content: View>(to view: NSView, @ViewBuilder content: @escaping () -> Content) {
        let overlay = VoiceParticleOverlay(rootView: AnyView(content()))
        overlay.sizingOptions = []
        view.fill(with: overlay)
    }
}

struct VoiceSmallControlEdge: View {

    var body: some View {
        ParticleCardEdge(cornerRadius: 6)
    }
}

extension NSView {
    func fill(with child: NSView, horizontal: CGFloat = 0, vertical: CGFloat = 0) {
        child.translatesAutoresizingMaskIntoConstraints = false
        addSubview(child)
        NSLayoutConstraint.activate([
            child.leadingAnchor.constraint(equalTo: leadingAnchor, constant: horizontal),
            child.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -horizontal),
            child.topAnchor.constraint(equalTo: topAnchor, constant: vertical),
            child.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -vertical)
        ])
    }
}

import AppKit
import SwiftUI

// MARK: - Geometry

struct NotchMetrics {
    var notchWidth: CGFloat
    var notchHeight: CGFloat
    static func of(_ screen: NSScreen) -> NotchMetrics {
        let top = screen.safeAreaInsets.top
        if top > 0, let l = screen.auxiliaryTopLeftArea, let r = screen.auxiliaryTopRightArea {
            return .init(notchWidth: screen.frame.width - l.width - r.width, notchHeight: top)
        }
        return .init(notchWidth: 190, notchHeight: NSStatusBar.system.thickness)
    }
}

enum NotchState { case idle, compact, expanded }

/// The notch's sizes, measured from a 2x screen recording (1 pt = 2 px) of a 179×32 pt notch.
enum Spec {
    static let compactSide: CGFloat = 35.5                      // 250 pt pill while playing
    static let swellW: CGFloat = 40, swellH: CGFloat = 4.5      // hover: 290 × 36.5
    // Paused (recording 9.05.59): an empty black pill 191 × 32 (6 pt past each side of the
    // notch), no artwork or waveform; hover swells it to 217.5 × 36.5 with a spring.
    static let pausedSide: CGFloat = 6, pausedSwellW: CGFloat = 26.5
    static let openW: CGFloat = 342, openH: CGFloat = 181
    // Claude Code's pill: 280 × 32, room for the mascot on one side and "✓ 23s" on the other. While
    // it's up, playing music moves to a small bubble beside it.
    static let claudeSide: CGFloat = 50.5
    /// Extra room on each side for a five- or six-digit token count.
    static func claudeWide(digits: Int) -> CGFloat { digits < 5 ? 0 : digits == 5 ? 7 : 15 }
    static let bubble: CGFloat = 30, bubbleGap: CGFloat = 5
    /// How much of the pill's left end (when hovered) opens Claude.
    static let claudeLabel: CGFloat = 78
    static let flareRest: CGFloat = 6, flareSwell: CGFloat = 7, flareOpen: CGFloat = 14
    static let radiusRest: CGFloat = 8, radiusSwell: CGFloat = 9, radiusOpen: CGFloat = 25
    // Outputs section under the player (separator at y 178, label centre 195, rows from 210.5)
    static let outsHeader: CGFloat = 29.5, rowH: CGFloat = 29.5, rowGap: CGFloat = 12.5, outsBottom: CGFloat = 11
    static func outputsHeight(rows: Int) -> CGFloat {
        let n = CGFloat(max(1, rows))
        return outsHeader + n * rowH + (n - 1) * rowGap + outsBottom
    }

    // Motion, timed from the recording.
    /// Open: reaches full size in ~0.2 s with a ~1 pt overshoot, settled by ~0.35 s.
    static let openSpring = Animation.spring(response: 0.32, dampingFraction: 0.78)
    /// Close: no bounce; ~60 % in 0.13 s, ~95 % by 0.3 s.
    static let closeSpring = Animation.spring(response: 0.38, dampingFraction: 1.0)
    static let swellSpring = Animation.spring(response: 0.3, dampingFraction: 0.82)
    /// Playing ↔ paused: the pill grows/shrinks and the artwork and waveform come and go.
    static let liveSpring = Animation.spring(response: 0.42, dampingFraction: 0.86)
    static let outputsSpring = Animation.spring(response: 0.36, dampingFraction: 0.86)
    /// Player content blurs in over ~0.25 s; on close it is gone in ~70 ms.
    static let contentIn = Animation.timingCurve(0.3, 0, 0.55, 1, duration: 0.26)
    static let contentOut = Animation.easeOut(duration: 0.08)
    /// Between two pills: down to the bare notch in ~0.25 s, then out again.
    static let dipSpring = Animation.spring(response: 0.26, dampingFraction: 0.95)
    static let dipTime = 0.27
}

/// The values the notch animates. Everything on screen is derived from them each frame.
struct NotchFrame: Equatable {
    var open: CGFloat = 0     // 0 = pill, 1 = player (springs slightly past 1)
    var swell: CGFloat = 0    // hover swell of the pill
    var media: CGFloat = 0    // 0 = bare notch (nothing playing), 1 = music pill
    var extra: CGFloat = 0    // height of the outputs section
    var live: CGFloat = 1     // 1 = playing (art + waveform pill), 0 = paused (empty pill)
    var claude: CGFloat = 0   // 1 = the pill is Claude Code's, 0 = the music's
    var bubble: CGFloat = 0   // 1 = music bubble out beside Claude's pill
    var wide: CGFloat = 0     // extra width on each side of Claude's pill
}

/// Sizes and content rects for one frame. Content rects are relative to the body's top-left.
struct NotchGeometry {
    var W: CGFloat, H: CGFloat, flare: CGFloat, radius: CGFloat
    var art: CGRect, artCorner: CGFloat
    var wave: CGRect

    init(_ f: NotchFrame, _ m: NotchMetrics) {
        let p = f.open, pc = clamp01(f.open), s = f.swell
        let nW = m.notchWidth, nH = m.notchHeight
        let side = lerp(lerp(Spec.pausedSide, Spec.compactSide, f.live), Spec.claudeSide + f.wide, f.claude)
        let swellW = lerp(lerp(Spec.pausedSwellW, Spec.swellW, f.live), Spec.swellW, f.claude)
        let restW = lerp(nW, nW + 2 * side + s * swellW, f.media)
        let restH = nH + s * Spec.swellH * f.media
        // Height leads width (recording: 43 % / 27 % at 0.05 s, 100 % / 92 % at 0.15 s); on close it lags.
        let ph = p < 1 ? 1 - pow(1 - p, 1.4) : 1 + (p - 1) * 0.5
        W = lerp(restW, Spec.openW, p)
        H = max(nH, lerp(restH, Spec.openH, ph) + f.extra)
        flare = lerp(lerp(Spec.flareRest, Spec.flareSwell, s), Spec.flareOpen, pc)
        radius = min(lerp(lerp(Spec.radiusRest, Spec.radiusSwell, s), Spec.radiusOpen, pc), H / 2)

        let artRest = lerpRect(CGRect(x: 4.7, y: (nH - 22) / 2, width: 22, height: 22),
                               CGRect(x: 5.3, y: (nH + Spec.swellH - 25) / 2, width: 25, height: 25), s)
        art = lerpRect(artRest, CGRect(x: 18, y: 32, width: 55, height: 55), p)
        artCorner = lerp(lerp(5, 5.5, s), 9, pc)

        // Waveform: right inset, centre y, size.
        let inset = lerp(lerp(8.7, 10.3, s), 23, p)
        let cy = lerp(restH / 2, 59.5, p)
        let w = lerp(lerp(16.7, 19.5, s), 17, p), h = lerp(lerp(14, 16, s), 14, p)
        wave = CGRect(x: W - inset - w, y: cy - h / 2, width: w, height: h)
    }
}

final class NotchUI: ObservableObject {
    @Published var state: NotchState = .idle
    @Published var swell = false
    @Published var showOutputs = false
    @Published var hoverWave = false
    @Published var outputRows = 1
    /// Music is playing (pill shows art + waveform) vs paused (empty pill).
    @Published var live = true

    /// Whose pill it is. Claude Code's comes first while it works, and until its result is seen.
    enum Subject { case music, claude }
    @Published var subject = Subject.music
    /// Between two pills: the notch shrinks back to its bare shape, then grows with the new content.
    @Published var dip = false
    /// What Claude's pill shows. Set by the controller, so it only changes at the right moment.
    @Published var claude = ClaudeActivity.Status()
    @Published var hoverClaude = false
    @Published var claudeWide: CGFloat = 0
    @Published var showClaude = UserDefaults.standard.object(forKey: "showClaude") as? Bool ?? true {
        didSet { UserDefaults.standard.set(showClaude, forKey: "showClaude") }
    }
    /// Liquid Glass variant for the player: clear (default, like Apple's) or frosted (regular).
    @Published var clearGlass = UserDefaults.standard.object(forKey: "clearGlass") as? Bool ?? true {
        didSet { UserDefaults.standard.set(clearGlass, forKey: "clearGlass") }
    }
    /// Native glass tuning (variant / lensing), chosen from the right-click menu.
    @Published var glass = GlassConfig.saved { didSet { glass.save() } }
    var metrics = NotchMetrics(notchWidth: 179, notchHeight: 32)
    var onTap: () -> Void = {}
    /// Clicking the artwork in the open player brings Apple Music to the front.
    var onArtTap: () -> Void = {}

    /// Target frame for the current state.
    var frame: NotchFrame {
        NotchFrame(open: state == .expanded ? 1 : 0,
                   swell: swell && state == .compact ? 1 : 0,
                   media: state == .idle || dip ? 0 : 1,
                   extra: showOutputs && state == .expanded ? Spec.outputsHeight(rows: outputRows) : 0,
                   live: live ? 1 : 0,
                   claude: subject == .claude && state != .expanded ? 1 : 0,
                   bubble: subject == .claude && state == .compact && live && !swell && !dip ? 1 : 0,
                   wide: claude.phase == .working ? claudeWide : 0)
    }
}

// MARK: - Shape

/// Notch silhouette: small outward flares at the top corners, rounded bottom corners.
struct NotchShape: Shape {
    var topRadius: CGFloat
    var bottomRadius: CGFloat
    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { .init(topRadius, bottomRadius) }
        set { topRadius = newValue.first; bottomRadius = newValue.second }
    }
    func path(in r: CGRect) -> Path {
        var p = Path()
        let t = topRadius, b = min(bottomRadius, r.height / 2)
        p.move(to: CGPoint(x: r.minX, y: r.minY))
        p.addQuadCurve(to: CGPoint(x: r.minX + t, y: r.minY + t), control: CGPoint(x: r.minX + t, y: r.minY))
        p.addLine(to: CGPoint(x: r.minX + t, y: r.maxY - b))
        p.addQuadCurve(to: CGPoint(x: r.minX + t + b, y: r.maxY), control: CGPoint(x: r.minX + t, y: r.maxY))
        p.addLine(to: CGPoint(x: r.maxX - t - b, y: r.maxY))
        p.addQuadCurve(to: CGPoint(x: r.maxX - t, y: r.maxY - b), control: CGPoint(x: r.maxX - t, y: r.maxY))
        p.addLine(to: CGPoint(x: r.maxX - t, y: r.minY + t))
        p.addQuadCurve(to: CGPoint(x: r.maxX, y: r.minY), control: CGPoint(x: r.maxX - t, y: r.minY))
        p.closeSubpath()
        return p
    }
}

// MARK: - Window

/// Hosting view that opens the notch's menu on right-click or Control-click.
final class NotchHostingView<Content: View>: NSHostingView<Content> {
    var makeMenu: () -> NSMenu? = { nil }
    override func rightMouseDown(with e: NSEvent) {
        if let m = makeMenu() { NSMenu.popUpContextMenu(m, with: e, for: self) } else { super.rightMouseDown(with: e) }
    }
    override func mouseDown(with e: NSEvent) {
        if e.modifierFlags.contains(.control), let m = makeMenu() { NSMenu.popUpContextMenu(m, with: e, for: self); return }
        super.mouseDown(with: e)
    }
}

final class NotchPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    // Liquid Glass only draws its full active look (lensing, specular rim, depth) in the key
    // window; other windows get a flat inactive version. The notch never takes keyboard focus,
    // so report an active appearance instead (Apple forums 818901).
    override var isKeyWindow: Bool { true }
    @objc func _hasActiveAppearance() -> Bool { true }
    @objc func _hasActiveAppearanceIgnoringKeyFocus() -> Bool { true }
    @objc func _hasKeyAppearance() -> Bool { true }
}

/// Everything outside a shape (even-odd), so a shadow can be drawn around the glass
/// without darkening the glass itself.
struct OutsideOf<S: Shape>: Shape {
    var inner: S
    var animatableData: S.AnimatableData {
        get { inner.animatableData }
        set { inner.animatableData = newValue }
    }
    func path(in r: CGRect) -> Path {
        var p = Path(r.insetBy(dx: -120, dy: -120))
        p.addPath(inner.path(in: r))
        return p
    }
}

final class NotchController: NSObject {
    let ui = NotchUI()
    let media = MediaModel.shared
    let claude = ClaudeActivity.shared
    private var panel: NotchPanel!
    private var timer: Timer?
    private var leaveSince: Date?
    static let canvas = CGSize(width: 720, height: 500)

    func start() {
        panel = NotchPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .init(rawValue: NSWindow.Level.mainMenu.rawValue + 3)
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        panel.isMovable = false
        panel.ignoresMouseEvents = true
        let host = NotchHostingView(rootView: NotchRoot().environmentObject(ui).environmentObject(media))
        host.frame = NSRect(origin: .zero, size: Self.canvas)
        host.makeMenu = { [weak self] in self?.makeMenu() }
        panel.contentView = host
        layout()
        panel.orderFrontRegardless()
        ui.onTap = { [weak self] in self?.tapPill() }
        ui.onArtTap = { [weak self] in self?.openMusic() }

        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in self?.layout() }
        // Debug hook for side-by-side captures: `open` (stays open until `close`), `outputs`, `close`.
        DistributedNotificationCenter.default().addObserver(forName: .init("com.notchplayer.debug"), object: nil, queue: .main) { [weak self] n in
            guard let self, self.media.hasMedia else { return }
            switch n.object as? String {
            case "open": self.pinned = true; if self.ui.state != .expanded { self.tapPill() }
            case "outputs": withAnimation(Spec.outputsSpring) { self.ui.showOutputs.toggle() }
            case "close": self.pinned = false; self.collapse()
            default: break
            }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 1 / 60, repeats: true) { [weak self] _ in self?.tick() }
    }

    private var screen: NSScreen {
        NSScreen.screens.first { $0.safeAreaInsets.top > 0 } ?? NSScreen.main ?? NSScreen.screens[0]
    }

    private func layout() {
        let s = screen
        ui.metrics = NotchMetrics.of(s)
        let f = s.frame
        panel.setFrame(NSRect(x: f.midX - Self.canvas.width / 2, y: f.maxY - Self.canvas.height,
                              width: Self.canvas.width, height: Self.canvas.height), display: true)
    }

    /// Screen rect of the notch shape (flares included) at the current target state.
    private func shapeRect() -> NSRect {
        let g = NotchGeometry(ui.frame, ui.metrics), f = screen.frame
        return NSRect(x: f.midX - g.W / 2 - g.flare, y: f.maxY - g.H, width: g.W + 2 * g.flare, height: g.H)
    }

    private var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    private func tick() {
        let m = NSEvent.mouseLocation
        let status = claude.status
        let claudeUp = ui.showClaude && status.phase != .none
        guard media.hasMedia || claudeUp else {
            if ui.state != .idle {
                withAnimation(reduceMotion ? .easeInOut(duration: 0.2) : Spec.closeSpring) {
                    ui.state = .idle; ui.swell = false; ui.showOutputs = false; ui.hoverWave = false; ui.hoverClaude = false
                }
            }
            panel.ignoresMouseEvents = true
            return
        }
        let playing = media.hasMedia && media.isPlaying
        if ui.live != playing { withAnimation(reduceMotion ? .easeInOut(duration: 0.2) : Spec.liveSpring) { ui.live = playing } }
        if ui.state == .idle {
            // From the bare notch any pill can grow straight away.
            ui.subject = claudeUp ? .claude : .music
            ui.claude = status
            withAnimation(Spec.swellSpring) { ui.state = .compact }
        }
        if ui.state == .expanded, !media.hasMedia { collapse() }
        if ui.state == .compact { updateSubject(claudeUp, status) }
        let wide = Spec.claudeWide(digits: claude.count.digits)
        if ui.claudeWide != wide { withAnimation(reduceMotion ? .easeInOut(duration: 0.2) : Spec.swellSpring) { ui.claudeWide = wide } }

        let r = shapeRect()
        let inside = r.insetBy(dx: -3, dy: -3).contains(m)
        switch ui.state {
        case .compact:
            guard !ui.dip else { break }
            // Hover only swells the pill; a click opens it (see tapPill).
            if ui.swell != inside {
                withAnimation(reduceMotion ? .easeOut(duration: 0.15) : Spec.swellSpring) { ui.swell = inside }
                if inside { lookedAt = ui.subject == .claude && ui.claude.phase == .done ? ui.claude.turn : nil }
                else if let t = lookedAt, t == status.turn { lookedAt = nil; claude.dismiss() }   // seen it
            }
            let mine = ui.subject == .music
            let wave = mine && inside && media.isPlaying && m.x > r.maxX - 46
            if wave != ui.hoverWave { withAnimation(.easeOut(duration: 0.16)) { ui.hoverWave = wave } }
            let label = !mine && inside && m.x < r.minX + Spec.claudeLabel
            if label != ui.hoverClaude { withAnimation(.easeOut(duration: 0.16)) { ui.hoverClaude = label } }
        case .expanded:
            if inside || pinned { leaveSince = nil }
            else if leaveSince == nil { leaveSince = Date() }
            else if Date().timeIntervalSince(leaveSince!) > 0.1 { collapse() }
        case .idle:
            break
        }
        panel.ignoresMouseEvents = !inside
    }

    /// The finished turn the pointer is on: leaving it counts as having seen it.
    private var lookedAt: Int?

    /// Gives the pill to Claude or the music. Going from one to the other, or from a finished turn
    /// to a new one, passes through the bare notch; a turn that finishes changes in place.
    private func updateSubject(_ claudeUp: Bool, _ status: ClaudeActivity.Status) {
        guard !ui.dip else { return }
        let want: NotchUI.Subject = claudeUp ? .claude : .music
        let newTurn = want == .claude && ui.claude.turn != status.turn && ui.claude.phase == .done
        if want != ui.subject || newTurn {
            withAnimation(reduceMotion ? .easeInOut(duration: 0.15) : Spec.dipSpring) {
                ui.dip = true; ui.swell = false; ui.hoverWave = false; ui.hoverClaude = false
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + Spec.dipTime) { [self] in
                let now = claude.status
                ui.subject = ui.showClaude && now.phase != .none ? .claude : .music
                if ui.subject == .claude { ui.claude = now }
                withAnimation(reduceMotion ? .easeInOut(duration: 0.15) : Spec.swellSpring) { ui.dip = false }
            }
        } else if want == .claude, ui.claude != status {
            withAnimation(.smooth(duration: 0.35)) { ui.claude = status }
        }
    }

    /// Click on the pill: over the waveform it plays/pauses, anywhere else it opens the player.
    private var pinned = false

    /// Artwork click: open (or bring forward) Apple Music, then fold the player away.
    private func openMusic() {
        NSLog("NotchPlayer: artwork tap → open Music")
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Music") {
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = true
            NSWorkspace.shared.openApplication(at: url, configuration: cfg) { _, _ in }
        }
        pinned = false
        collapse()
    }

    private func tapPill() {
        guard ui.state == .compact, !ui.dip else { return }
        if ui.subject == .claude {
            let done = ui.claude.phase == .done
            if ui.hoverClaude || !media.hasMedia {
                NSLog("NotchPlayer: pill tap → open Claude")
                claude.openApp()
                if done { claude.dismiss() }
                return
            }
            if done { claude.dismiss() }
        }
        if ui.hoverWave { NSLog("NotchPlayer: pill tap → toggle"); media.send("toggle"); return }
        NSLog("NotchPlayer: pill tap → open")
        AudioOutputs.shared.refresh()
        ui.outputRows = AudioOutputs.shared.devices.count
        leaveSince = nil
        withAnimation(reduceMotion ? .easeInOut(duration: 0.2) : Spec.openSpring) {
            ui.state = .expanded; ui.hoverWave = false; ui.hoverClaude = false
        }
    }

    // MARK: Right-click menu

    private func makeMenu() -> NSMenu {
        let m = NSMenu()
        let glassItem = NSMenuItem(title: "Glass", action: nil, keyEquivalent: "")
        let sub = NSMenu()
        for (v, name) in GlassConfig.variantNames {
            let it = NSMenuItem(title: "Liquid Glass: \(name)", action: #selector(setVariant(_:)), keyEquivalent: "")
            it.target = self
            it.tag = v
            it.state = ui.clearGlass && ui.glass.variant == v ? .on : .off
            sub.addItem(it)
        }
        let lens = NSMenuItem(title: "Edge Lensing", action: #selector(toggleLensing), keyEquivalent: "")
        lens.target = self
        lens.state = ui.glass.lensing != 0 ? .on : .off
        sub.addItem(lens)
        sub.addItem(.separator())
        for (tone, name) in [(1, "Tone: Dark"), (0, "Tone: Auto"), (2, "Tone: Light")] {
            let it = NSMenuItem(title: name, action: #selector(setTone(_:)), keyEquivalent: "")
            it.target = self
            it.tag = tone
            it.state = ui.glass.adaptive == tone ? .on : .off
            sub.addItem(it)
        }
        sub.addItem(.separator())
        let frost = NSMenuItem(title: "Frosted", action: #selector(setGlass(_:)), keyEquivalent: "")
        frost.target = self
        frost.representedObject = false
        frost.state = ui.clearGlass ? .off : .on
        sub.addItem(frost)
        glassItem.submenu = sub
        m.addItem(glassItem)
        let cl = NSMenuItem(title: "Show Claude Code", action: #selector(toggleClaude), keyEquivalent: "")
        cl.target = self
        cl.state = ui.showClaude ? .on : .off
        m.addItem(cl)
        m.addItem(.separator())
        let quit = NSMenuItem(title: "Quit NotchPlayer", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quit.target = NSApp
        m.addItem(quit)
        return m
    }

    @objc private func setVariant(_ sender: NSMenuItem) {
        ui.glass.variant = sender.tag
        withAnimation(.easeInOut(duration: 0.25)) { ui.clearGlass = true }
    }

    @objc private func setTone(_ sender: NSMenuItem) { ui.glass.adaptive = sender.tag }

    @objc private func toggleClaude() { ui.showClaude.toggle() }

    @objc private func toggleLensing() { ui.glass.lensing = ui.glass.lensing == 0 ? 1 : 0 }

    @objc private func setGlass(_ sender: NSMenuItem) {
        guard let clear = sender.representedObject as? Bool else { return }
        withAnimation(.easeInOut(duration: 0.25)) { ui.clearGlass = clear }
    }

    private func collapse() {
        leaveSince = nil
        let up = ui.showClaude && claude.status.phase != .none
        withAnimation(reduceMotion ? .easeInOut(duration: 0.2) : Spec.closeSpring) {
            ui.subject = up ? .claude : .music
            if up { ui.claude = claude.status }
            ui.state = .compact; ui.swell = false; ui.showOutputs = false
        }
    }
}

// MARK: - Views

struct NotchRoot: View {
    @EnvironmentObject var ui: NotchUI
    @EnvironmentObject var media: MediaModel
    var snapshot = false
    /// Snapshot-only: render a fixed point of the morph.
    var forced: NotchFrame? = nil
    var forcedContent: CGFloat? = nil

    var body: some View {
        MorphNotch(f: forced ?? ui.frame, metrics: ui.metrics, isOpen: ui.state == .expanded,
                   snapshot: snapshot, forcedContent: forcedContent)
            .frame(width: NotchController.canvas.width, height: NotchController.canvas.height, alignment: .top)
            .preferredColorScheme(.dark)
    }
}

/// Animates the notch frame and derives every layer from it each frame, so the shape,
/// glass, artwork and waveform move in lockstep (the artwork and waveform travel between
/// their pill and player positions instead of cross-fading).
struct MorphNotch: View, Animatable {
    var f: NotchFrame
    let metrics: NotchMetrics
    let isOpen: Bool
    let snapshot: Bool
    var forcedContent: CGFloat?
    @EnvironmentObject var ui: NotchUI
    @EnvironmentObject var media: MediaModel

    typealias Pair = AnimatablePair<CGFloat, CGFloat>
    var animatableData: AnimatablePair<AnimatablePair<Pair, Pair>, AnimatablePair<Pair, Pair>> {
        get { .init(.init(.init(f.open, f.swell), .init(f.media, f.extra)), .init(.init(f.live, f.claude), .init(f.bubble, f.wide))) }
        set {
            let a = newValue.first, b = newValue.second
            f = NotchFrame(open: a.first.first, swell: a.first.second, media: a.second.first, extra: a.second.second,
                           live: b.first.first, claude: b.first.second, bubble: b.second.first, wide: b.second.second)
        }
    }

    var body: some View {
        let g = NotchGeometry(f, metrics)
        let cw = NotchController.canvas.width
        let x0 = (cw - g.W) / 2
        let shape = NotchShape(topRadius: g.flare, bottomRadius: g.radius)
        let sr = CGRect(x: x0 - g.flare, y: 0, width: g.W + 2 * g.flare, height: g.H)
        let glass = clamp01(f.open)
        let contentTarget = forcedContent ?? (isOpen ? 1 : 0)

        ZStack(alignment: .topLeading) {
            // Background. The glass is drawn untouched (no mask, opacity or blur on it: those
            // flatten Liquid Glass into a plain frosted blur); a black layer above hides it
            // while it's a pill, and the gradient keeps the top solid black as it opens.
            ZStack {
                // Soft drop shadow around the open player, kept
                // outside the shape so it doesn't muddy the glass.
                if glass > 0.01 {
                    shape.fill(Color.black)
                        .shadow(color: .black.opacity(0.34 * Double(glass)), radius: 24, y: 10)
                        .mask { OutsideOf(inner: shape).fill(style: FillStyle(eoFill: true)) }
                        .allowsHitTesting(false)
                }
                if glass > 0.01 {
                    GlassLayer(shape: shape, clear: ui.clearGlass, snapshot: snapshot,
                               standIn: Color(red: 0.3, green: 0.36, blue: 0.38),
                               native: ui.clearGlass ? ui.glass : nil)
                }
                shape.fill(Color.black.opacity(Double(1 - glass)))
                if glass > 0.01 {
                    // Calibrated from a reference screenshot: how much of the backdrop shows through,
                    // by height: 18 % at 0.54, 47 % at 0.68, 65 % at 0.76, 80 % at 0.83, 90 % at 0.95.
                    // Apple's glass itself adds ~18 % brightness (measured over a flat colour), so
                    // each stop is 1 − target / 1.18.
                    let k: Double = ui.clearGlass ? 1 : 1.25
                    LinearGradient(stops: [
                        .init(color: .black, location: 0),
                        .init(color: .black, location: 0.47),
                        .init(color: .black.opacity(0.86), location: 0.54),
                        .init(color: .black.opacity(0.74), location: 0.61),
                        .init(color: .black.opacity(min(1, 0.6 * k)), location: 0.68),
                        .init(color: .black.opacity(min(1, 0.46 * k)), location: 0.76),
                        .init(color: .black.opacity(min(1, 0.33 * k)), location: 0.84),
                        .init(color: .black.opacity(min(1, 0.27 * k)), location: 0.92),
                        .init(color: .black.opacity(min(1, 0.23 * k)), location: 1),
                    ], startPoint: .top, endPoint: .bottom)
                    .clipShape(shape)
                    .allowsHitTesting(false)
                }
            }
            .frame(width: sr.width, height: sr.height)
            .offset(x: sr.minX)

            // Content, in body coordinates.
            ZStack(alignment: .topLeading) {
                ExpandedContent(c: contentTarget)
                    .animation(forcedContent != nil ? nil : (isOpen ? Spec.contentIn : Spec.contentOut), value: isOpen)
                    .frame(width: Spec.openW, height: Spec.openH + f.extra, alignment: .topLeading)
                    .offset(x: (g.W - Spec.openW) / 2)

                let paused = 1 - f.live, pc = clamp01(f.open)
                MorphSwap(key: media.trackID, alignment: .center) {
                    ArtworkView(image: media.artwork, corner: g.artCorner)
                }
                .frame(width: g.art.width, height: g.art.height)
                .contentShape(Rectangle())
                .onTapGesture { if isOpen { ui.onArtTap() } }
                .allowsHitTesting(isOpen)
                .scaleEffect(1 - 0.12 * paused * pc)
                .opacity(Double(clamp01(lerp(f.live * (1 - f.claude), 1 - 0.55 * paused, f.open))))
                .offset(x: g.art.minX, y: g.art.minY)

                ZStack {
                    if ui.hoverWave && !isOpen {
                        Image(systemName: media.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(.white)
                            .transition(.morph)
                    } else {
                        Waveform(playing: media.isPlaying, color: media.accent).transition(.morph)
                    }
                }
                .frame(width: g.wave.width, height: g.wave.height)
                .opacity(Double(clamp01(lerp(f.live * (1 - f.claude), 1, f.open))))
                .offset(x: g.wave.minX, y: g.wave.minY)

                if f.claude > 0.01 {
                    ClaudePill(status: ui.claude, hover: ui.swell, overLabel: ui.hoverClaude, still: snapshot)
                        .frame(width: g.W, height: g.H)
                        .opacity(Double(clamp01(f.claude * 2 - 1) * (1 - pc)))
                }
            }
            .blur(radius: 5 * (1 - clamp01(f.media)))
            .opacity(Double(clamp01(f.media * 1.5 - 0.5)))
            .frame(width: g.W, height: g.H, alignment: .topLeading)
            .mask(alignment: .topLeading) {
                shape.frame(width: sr.width, height: sr.height).offset(x: -g.flare)
            }
            .offset(x: x0)

            // The music's bubble, sliding out from behind Claude's pill.
            if f.bubble > 0.01 {
                let b = clamp01(f.bubble), d = Spec.bubble
                ArtworkView(image: media.artwork, corner: 4.5)
                    .frame(width: 18, height: 18)
                    .frame(width: d, height: d)
                    .background(Circle().fill(Color.black))
                    .scaleEffect(lerp(0.5, 1, f.bubble))
                    .opacity(Double(b))
                    .offset(x: x0 + g.W + lerp(-d, Spec.bubbleGap, f.bubble), y: (metrics.notchHeight - d) / 2)
                    .zIndex(-1)
                    .allowsHitTesting(false)
            }

            // Pill tap target (the player's own buttons take clicks once open).
            if !isOpen {
                Color.black.opacity(0.001)
                    .frame(width: sr.width, height: sr.height)
                    .contentShape(Rectangle())
                    .onTapGesture { ui.onTap() }
                    .offset(x: sr.minX)
            }
        }
        .frame(width: cw, height: NotchController.canvas.height, alignment: .topLeading)
    }
}

/// Title, progress, transport and outputs, laid out at measured positions in the
/// 342 pt player. `c` (0…1) blurs and fades it in/out on its own, faster curve.
struct ExpandedContent: View, Animatable {
    var c: CGFloat
    var animatableData: CGFloat { get { c } set { c = newValue } }
    @EnvironmentObject var ui: NotchUI
    @EnvironmentObject var media: MediaModel
    @ObservedObject var outputs = AudioOutputs.shared

    var body: some View {
        if c > 0.005 {
            ZStack(alignment: .topLeading) {
                MorphSwap(key: media.trackID) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(media.title).font(.system(size: 13, weight: .bold)).foregroundStyle(.white)
                        Text(media.artist).font(.system(size: 11, weight: .regular)).foregroundStyle(.white.opacity(0.55))
                    }
                    .lineLimit(1)
                }
                .frame(width: 205, height: 32, alignment: .topLeading)
                .offset(x: 82, y: 45.2)

                ProgressBar(fontSize: 10, labelWidths: (30, 34.5))
                    .frame(width: 305, height: 14)
                    .offset(x: 18.5, y: 101)

                button(x: 32.5) {
                    ControlButton(symbol: media.isFavorite ? "star.fill" : "star", size: 17, color: .white.opacity(0.85),
                                  hoverCircle: 44, weight: .regular) { media.toggleFavorite() }
                }
                button(x: 114.5) { ControlButton(symbol: "backward.fill", size: 17, hoverCircle: 44) { media.send("prev") } }
                button(x: 171) {
                    ControlButton(symbol: media.isPlaying ? "pause.fill" : "play.fill", size: 27, hoverCircle: 44) { media.send("toggle") }
                }
                button(x: 227.5) { ControlButton(symbol: "forward.fill", size: 17, hoverCircle: 44) { media.send("next") } }
                button(x: 308.5) {
                    ControlButton(symbol: outputs.current?.symbol ?? "laptopcomputer", size: 17, color: .white.opacity(0.75),
                                  hoverCircle: 44, weight: .regular) {
                        outputs.refresh()
                        ui.outputRows = outputs.devices.count
                        withAnimation(Spec.outputsSpring) { ui.showOutputs.toggle() }
                    }
                }

                if ui.showOutputs {
                    OutputsSection().transition(.opacity.animation(.easeOut(duration: 0.12)))
                }
            }
            .frame(width: Spec.openW, alignment: .topLeading)
            .blur(radius: 8 * (1 - c))
            .opacity(Double(min(1, c * 1.6)))
        }
    }

    private func button<V: View>(x: CGFloat, @ViewBuilder _ v: () -> V) -> some View {
        v().frame(width: 44, height: 44).offset(x: x - 22, y: 144.5 - 22)
    }
}

/// "Outputs" list: every output device; rows morph in one after another once the panel has grown.
struct OutputsSection: View {
    @ObservedObject var outputs = AudioOutputs.shared
    @EnvironmentObject var ui: NotchUI
    /// Current device first.
    private var rows: [AudioOutputs.Device] {
        outputs.devices.filter { $0.id == outputs.currentID } + outputs.devices.filter { $0.id != outputs.currentID }
    }
    var body: some View {
        ZStack(alignment: .topLeading) {
            Rectangle().fill(Color.white.opacity(0.1)).frame(width: Spec.openW, height: 1).offset(y: 178)
            Text("Outputs").font(.system(size: 13, weight: .bold)).foregroundStyle(.white.opacity(0.85))
                .frame(height: 16).offset(x: 20, y: 187)
            ForEach(Array(rows.enumerated()), id: \.element.id) { i, d in
                OutputRow(device: d, selected: d.id == outputs.currentID)
                    .frame(width: Spec.openW - 38, height: Spec.rowH)
                    .offset(x: 19, y: 181 + Spec.outsHeader + CGFloat(i) * (Spec.rowH + Spec.rowGap))
                    .transition(.asymmetric(
                        insertion: .morph.animation(.easeOut(duration: 0.26).delay(0.1 + 0.08 * Double(i))),
                        removal: .morph.animation(.easeOut(duration: 0.1))))
            }
        }
    }
}

/// Glassy pill: tap an unselected device to switch to it; on the selected one the lighter
/// fill is the volume, drag across it to change it.
struct OutputRow: View {
    @ObservedObject var outputs = AudioOutputs.shared
    let device: AudioOutputs.Device
    let selected: Bool
    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(selected ? 0.33 : 0.08))
                if selected {
                    Rectangle().fill(Color.white.opacity(0.62)).frame(width: g.size.width * outputs.volume)
                }
                HStack(spacing: 0) {
                    Image(systemName: device.symbol).font(.system(size: 14, weight: .regular)).frame(width: 37)
                    Text(device.name).font(.system(size: 13, weight: .regular)).lineLimit(1).padding(.leading, 5)
                    Spacer(minLength: 6)
                    if selected { Image(systemName: "checkmark").font(.system(size: 13, weight: .semibold)).frame(width: 38) }
                }
                .foregroundStyle(selected ? Color.black.opacity(0.85) : Color.white.opacity(0.45))
            }
            .clipShape(Capsule())
            .contentShape(Capsule())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { v in if selected { outputs.setVolume(Double(max(0, min(1, v.location.x / g.size.width)))) } }
                .onEnded { _ in if !selected { withAnimation(.easeOut(duration: 0.2)) { outputs.select(device) } } })
        }
    }
}

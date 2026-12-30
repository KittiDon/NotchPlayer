import AppKit
import Combine
import CoreAudio
import CoreImage
import SwiftUI

// The lock screen's album view: click the small card's artwork and it grows to fill the screen, over
// a slowly drifting background made from the album's own colours, with the clock, a slim player and,
// if you like, the lyrics beside it.

// MARK: - Layout

/// Where everything goes. Measured from the reference at 1470 × 956 pt and scaled to the screen's height.
struct AlbumLayout {
    let size: CGSize
    var s: CGFloat { min(size.height / 956, size.width / 1200) }

    static let card = CGSize(width: 282, height: 116)
    var side: CGFloat { 404 * s }
    var midX: CGFloat { size.width / 2 }
    /// With lyrics open the artwork moves left to make room.
    func artX(_ lyrics: CGFloat) -> CGFloat { lerp(midX, size.width * 0.241, lyrics) }
    var artTop: CGFloat { size.height / 2 - 201.5 * s }
    var cardTop: CGFloat { artTop + side + 39.5 * s }
    var lyricsX: CGFloat { size.width * 0.49 }
    /// In whole points: SwiftUI rounds a view's edges one by one, so any other size would keep
    /// changing by half a point while the lyrics slide.
    var lyrics: CGSize { CGSize(width: min(size.width * 0.41, 640 * s).rounded(), height: (side + 60 * s).rounded()) }

    /// The small card's artwork, where the big one grows from.
    var thumb: CGRect {
        let c = LockScreenController.self
        return CGRect(x: midX - c.size.width / 2 + 16, y: size.height - c.bottomOffset - c.size.height + 13, width: 62, height: 62)
    }
    var smallCard: CGRect {
        let c = LockScreenController.self
        return CGRect(x: midX - c.size.width / 2, y: size.height - c.bottomOffset - c.size.height, width: c.size.width, height: c.size.height)
    }
}

// MARK: - Artwork for the big view

/// The current cover in full size, and the soft pictures the background is made from.
final class AlbumArt: ObservableObject {
    static let shared = AlbumArt()
    struct Soft { let base: CGImage, blob: CGImage, dim: Double }
    @Published private(set) var big: NSImage?
    @Published private(set) var soft: Soft?
    /// The cover the background is made from.
    @Published private(set) var cover: NSImage?
    private var watch: AnyCancellable?
    private weak var source: NSImage?
    private static let queue = DispatchQueue(label: "notchplayer.albumart", qos: .userInitiated)

    /// Keeps the pictures in step with the track until `stop`.
    func start() {
        let m = MediaModel.lastPlayed
        prepare(m.artwork, m.artPath)
        watch = m.$artwork.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.prepare(m.artwork, m.artPath) }
    }
    func stop() { watch = nil }

    private func prepare(_ art: NSImage?, _ path: String) {
        guard let art, art !== source else { return }
        source = art
        cover = art
        Self.queue.async { [weak self] in
            let large = MediaModel.loadArtwork(path, maxPixels: 1200)
            // The file can already belong to the next track: the small artwork always matches.
            let big = large.map { abs($0.size.width / $0.size.height - art.size.width / art.size.height) < 0.05 } == true ? large! : art
            let soft = AppleBackdrop.available ? nil : Self.soften(art)
            DispatchQueue.main.async {
                guard let self, self.source === art else { return }
                withAnimation(.smooth(duration: 0.6)) { self.big = big; self.soft = soft }
            }
        }
    }

    /// Blurs the cover once, small. Core Animation then moves these around, which costs almost
    /// nothing, where blurring a full screen every frame would keep the graphics chip busy.
    static func soften(_ img: NSImage) -> Soft? {
        guard let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let n: CGFloat = 256
        let e = CGRect(x: 0, y: 0, width: n, height: n)
        let small = CIImage(cgImage: cg)
            .transformed(by: .init(scaleX: n / CGFloat(cg.width), y: n / CGFloat(cg.height)))
            .cropped(to: e).clampedToExtent()
        let rich = small.applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 1.3])
        let base = rich.applyingGaussianBlur(sigma: 52).cropped(to: e)
        let mask = CIFilter(name: "CIRadialGradient", parameters: [
            "inputCenter": CIVector(x: n / 2, y: n / 2), "inputRadius0": n * 0.06, "inputRadius1": n * 0.5,
            "inputColor0": CIColor.white, "inputColor1": CIColor.clear])?.outputImage
        let blob = rich.applyingGaussianBlur(sigma: 24).cropped(to: e)
            .applyingFilter("CIBlendWithAlphaMask", parameters: [kCIInputBackgroundImageKey: CIImage(color: .clear).cropped(to: e),
                                                                kCIInputMaskImageKey: (mask ?? CIImage.white).cropped(to: e)])
        let ctx = CIContext()
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        // Half floats: eight bits leave visible bands in gradients this large.
        guard let b = ctx.createCGImage(base, from: e, format: .RGBAh, colorSpace: space),
              let o = ctx.createCGImage(blob, from: e, format: .RGBAh, colorSpace: space) else { return nil }
        var px = [UInt8](repeating: 0, count: 4)
        let avg = base.applyingFilter("CIAreaAverage", parameters: [kCIInputExtentKey: CIVector(cgRect: e)])
        ctx.render(avg, toBitmap: &px, rowBytes: 4, bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBA8, colorSpace: space)
        let lum = (0.299 * Double(px[0]) + 0.587 * Double(px[1]) + 0.114 * Double(px[2])) / 255
        // Bright covers are dimmed more, so white text stays readable on all of them.
        return Soft(base: b, blob: o, dim: min(0.66, max(0.08, (lum - 0.2) * 0.95)))
    }
}

// MARK: - Background

/// Large soft patches of the cover turning and drifting over a blurred copy of it, for a macOS
/// without Music's own background.
struct FlowingArt: NSViewRepresentable {
    let soft: AlbumArt.Soft?
    let moving: Bool
    func makeNSView(context: Context) -> FlowView { FlowView() }
    func updateNSView(_ v: FlowView, context: Context) { v.show(soft); v.moving = moving }
}

final class FlowView: NSView {
    private let base = CALayer(), shade = CALayer()
    private let blobs = (0..<4).map { _ in CALayer() }
    /// Centre and size as parts of the view, seconds per turn, drift.
    private static let plan: [(x: CGFloat, y: CGFloat, size: CGFloat, turn: Double, drift: CGFloat, angle: CGFloat)] = [
        (0.10, 0.85, 1.15, 78, 0.10, 0.4), (0.95, 0.70, 1.05, -96, 0.12, 2.1),
        (0.30, 0.10, 1.00, 88, 0.13, 3.6), (0.80, 0.05, 1.20, -70, 0.09, 5.2)]
    private var shown: CGImage?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = true
        layer?.backgroundColor = .black
        base.contentsGravity = .resizeAspectFill
        shade.backgroundColor = .black
        for l in [base] + blobs + [shade] { l.actions = ["position": NSNull(), "bounds": NSNull()]; layer?.addSublayer(l) }
    }
    required init?(coder: NSCoder) { fatalError() }

    func show(_ s: AlbumArt.Soft?) {
        guard let s, s.base !== shown else { return }
        let first = shown == nil
        shown = s.base
        for l in [base] + blobs {
            if !first { let t = CATransition(); t.type = .fade; t.duration = 0.9; l.add(t, forKey: "contents") }
            l.contents = l === base ? s.base : s.blob
        }
        CATransaction.begin(); CATransaction.setAnimationDuration(first ? 0 : 0.9)
        shade.opacity = Float(s.dim)
        CATransaction.commit()
    }

    var moving = false { didSet { if moving != oldValue { animate() } } }

    override func layout() {
        super.layout()
        base.frame = bounds.insetBy(dx: -bounds.width * 0.05, dy: -bounds.height * 0.05)
        shade.frame = bounds
        let w = max(bounds.width, bounds.height)
        for (l, p) in zip(blobs, Self.plan) {
            l.bounds = CGRect(x: 0, y: 0, width: w * p.size, height: w * p.size)
            l.position = CGPoint(x: bounds.width * p.x, y: bounds.height * p.y)
            l.transform = CATransform3DMakeRotation(p.angle, 0, 0, 1)
        }
        if moving { animate() }
    }

    private func animate() {
        for (l, p) in zip(blobs, Self.plan) {
            l.removeAnimation(forKey: "turn"); l.removeAnimation(forKey: "drift")
            guard moving, bounds.width > 0, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { continue }
            let turn = CABasicAnimation(keyPath: "transform.rotation.z")
            turn.fromValue = p.angle
            turn.toValue = p.angle + (p.turn > 0 ? 1 : -1) * 2 * .pi
            turn.duration = abs(p.turn)
            turn.repeatCount = .infinity
            let drift = CABasicAnimation(keyPath: "position")
            let d = p.drift * bounds.width
            drift.byValue = CGPoint(x: p.x < 0.5 ? d : -d, y: (p.y < 0.5 ? d : -d) * 0.8)
            drift.duration = abs(p.turn) * 0.31
            drift.autoreverses = true
            drift.repeatCount = .infinity
            drift.timingFunction = .init(name: .easeInEaseOut)
            for a in [turn, drift] { a.preferredFrameRateRange = .init(minimum: 15, maximum: 30, preferred: 30) }
            l.add(turn, forKey: "turn"); l.add(drift, forKey: "drift")
        }
    }
}

// MARK: - Clock

/// A plain date and time, for a macOS where the lock screen's own can't be loaded.
struct PlainClock: View {
    let layout: AlbumLayout
    private static let date: DateFormatter = { let f = DateFormatter(); f.setLocalizedDateFormatFromTemplate("EEEdMMM"); return f }()
    var body: some View {
        let h = layout.size.height
        TimelineView(.everyMinute) { ctx in
            VStack(spacing: 0) {
                Text(Self.date.string(from: ctx.date)).font(.system(size: h * 0.028, weight: .semibold))
                Text(ctx.date, format: .dateTime.hour(.defaultDigits(amPM: .omitted)).minute())
                    .font(.system(size: h * 0.14, weight: .semibold))
                    .padding(.top, -h * 0.018)
            }
            .foregroundStyle(.white.opacity(0.85))
        }
        .fixedSize()
        .position(x: layout.midX, y: h * 0.162)
    }
}

// MARK: - The view

struct AlbumRoot: View {
    @ObservedObject var ui = LockUI.shared
    @EnvironmentObject var media: MediaModel
    var snapshot = false
    var body: some View {
        GeometryReader { g in
            AlbumStage(p: ui.album ? 1 : 0, l: ui.lyrics ? 1 : 0, layout: AlbumLayout(size: g.size), snapshot: snapshot)
        }
        .ignoresSafeArea()
        .preferredColorScheme(.dark)
        .onChange(of: media.trackID) { _, _ in ui.loadLyrics() }
        // A new song's length can arrive a moment after its title, and the lookup needs both.
        .onChange(of: media.duration) { _, _ in ui.loadLyrics() }
    }
}

/// `p` opens the view (0 = the small card) and `l` makes room for the lyrics. Everything is placed
/// from these two each frame, so the artwork, card and background move as one.
struct AlbumStage: View, Animatable {
    var p: CGFloat, l: CGFloat
    let layout: AlbumLayout
    var snapshot = false
    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { .init(p, l) }
        set { p = newValue.first; l = newValue.second }
    }
    @EnvironmentObject var media: MediaModel
    @ObservedObject var ui = LockUI.shared
    @ObservedObject var art = AlbumArt.shared
    @ObservedObject var outputs = AudioOutputs.shared

    var body: some View {
        let s = layout.s, pc = clamp01(p)
        let big = CGRect(x: layout.artX(l) - layout.side / 2, y: layout.artTop, width: layout.side, height: layout.side)
        let a = lerpRect(layout.thumb, big, p)
        ZStack(alignment: .topLeading) {
            Group {
                // Only there while the view is open: it draws all the time it exists.
                if AppleBackdrop.available, !snapshot { if p > 0 { AppleBackdrop(cover: art.cover) } }
                else { FlowingArt(soft: art.soft, moving: ui.album && !snapshot) }
            }
            .opacity(Double(pc))

            // The lock screen's clock stands in the same place underneath, so this one doesn't fade:
            // it's there from the first frame to the last and the clock never seems to change.
            if AppleClock.available, !snapshot { AppleClock().opacity(p > 0 ? 1 : 0) }
            else { PlainClock(layout: layout).opacity(Double(pc)).allowsHitTesting(false) }

            if l > 0.01, p > 0.3 {
                LyricsColumn(s: s)
                    .frame(width: layout.lyrics.width, height: layout.lyrics.height)
                    .opacity(Double(clamp01(l * 1.4 - 0.4) * pc))
                    .offset(x: layout.lyricsX + 40 * (1 - l), y: layout.artTop - 30 * s)
            }

            // The cover. A little smaller while paused, like Music's own.
            MorphSwap(key: media.trackID, alignment: .center) {
                ArtworkView(image: art.big ?? media.artwork, corner: lerp(12, 14 * s, pc))
            }
            .frame(width: a.width, height: a.height)
            .shadow(color: .black.opacity(0.32 * Double(pc)), radius: 26 * s, y: 12 * s)
            .contentShape(Rectangle())
            .onTapGesture { ui.close() }
            .scaleEffect(media.isPlaying ? 1 : lerp(1, 0.84, pc))
            .animation(.spring(response: 0.45, dampingFraction: 0.72), value: media.isPlaying)
            .offset(x: a.minX, y: a.minY)
            .opacity(Double(clamp01(p * 6)))

            let extra = ui.showOutputs ? LockScreenController.outputsHeight(rows: outputs.devices.count) : 0
            let from = layout.smallCard
            let bottom = lerp(from.maxY, layout.cardTop + AlbumLayout.card.height * s, p)
            SlimCard(extra: extra, snapshot: snapshot)
                .scaleEffect(s, anchor: .bottom)
                .frame(width: AlbumLayout.card.width, height: 0, alignment: .bottom)
                .offset(x: lerp(from.midX, layout.artX(l), p) - AlbumLayout.card.width / 2, y: bottom)
                .opacity(Double(clamp01(p * 2.2 - 0.5)))

            AlbumButtons(snapshot: snapshot)
                .offset(x: 24, y: 26)
                .opacity(Double(clamp01(p * 2 - 1)))
        }
        .frame(width: layout.size.width, height: layout.size.height, alignment: .topLeading)
        .clipped()
    }
}

/// Close and lyrics, together in one glass capsule at the top left.
struct AlbumButtons: View {
    @ObservedObject var ui = LockUI.shared
    var snapshot = false
    var body: some View {
        HStack(spacing: 0) {
            ControlButton(symbol: "xmark", size: 13, color: .white.opacity(0.9), hoverCircle: 30, weight: .bold) { ui.close() }
                .accessibilityLabel("Close album view")
            ControlButton(symbol: ui.lyrics ? "quote.bubble.fill" : "quote.bubble", size: 14, color: .white.opacity(ui.lyrics ? 1 : 0.85),
                          hoverCircle: 30, weight: .semibold) { ui.toggleLyrics() }
                .accessibilityLabel("Lyrics")
        }
        .padding(3)
        .background {
            ZStack {
                GlassLayer(shape: Capsule(), clear: true, snapshot: snapshot, standIn: .white.opacity(0.18), native: snapshot ? nil : GlassConfig.saved)
                Capsule().fill(Color.white.opacity(0.10))
            }
        }
    }
}

/// The player under the big artwork: the small card without its cover.
struct SlimCard: View, Animatable {
    var extra: CGFloat
    var snapshot: Bool
    var animatableData: CGFloat { get { extra } set { extra = newValue } }
    @EnvironmentObject var media: MediaModel
    @ObservedObject var ui = LockUI.shared
    @ObservedObject var outputs = AudioOutputs.shared

    var body: some View {
        let size = AlbumLayout.card
        let shape = RoundedRectangle(cornerRadius: 26, style: .continuous)
        VStack(spacing: 0) {
            ZStack {
                MorphSwap(key: media.trackID, alignment: .center) {
                    VStack(spacing: 1) {
                        Text(media.title.isEmpty ? "Not Playing" : media.title).font(.system(size: 11.5, weight: .semibold)).foregroundStyle(.white)
                        Text(media.artist).font(.system(size: 10.5, weight: .medium)).foregroundStyle(.white.opacity(0.75))
                    }
                    .lineLimit(1)
                }
                .padding(.horizontal, 32)
                HStack {
                    Spacer()
                    Waveform(playing: media.isPlaying, color: .white.opacity(0.7), bars: 6).frame(width: 19, height: 12)
                }
            }
            .frame(height: 30)
            .padding(.top, 15)
            ProgressBar(fill: .white.opacity(0.78), track: .white.opacity(0.24), fontSize: 8.5, barHeight: 5, spacing: 5,
                        labelColor: .white.opacity(0.75), labelWeight: .semibold)
                .padding(.top, 4.5)
                .padding(.horizontal, 3)
            ZStack {
                HStack(spacing: 21.5) {
                    ControlButton(symbol: "backward.fill", size: 15, hoverCircle: 32) { media.send("prev") }
                    ControlButton(symbol: media.isPlaying ? "pause.fill" : "play.fill", size: 21.5, hoverCircle: 34) { media.send("toggle") }
                    ControlButton(symbol: "forward.fill", size: 15, hoverCircle: 32) { media.send("next") }
                }
                HStack {
                    ControlButton(symbol: media.isFavorite ? "star.fill" : "star", size: 15, color: .white.opacity(0.7), hoverCircle: 32) { media.toggleFavorite() }
                        .padding(.leading, -6)
                    Spacer()
                    ControlButton(symbol: outputs.current?.symbol ?? "laptopcomputer", size: 13.5, color: .white.opacity(ui.showOutputs ? 1 : 0.7), hoverCircle: 32) {
                        outputs.refresh()
                        withAnimation(Spec.outputsSpring) { ui.showOutputs.toggle() }
                    }
                    .padding(.trailing, -6)
                }
            }
            .padding(.top, 6)
            if ui.showOutputs {
                LockOutputsList()
                    .transition(.asymmetric(insertion: .opacity.animation(.easeOut(duration: 0.12)),
                                            removal: .opacity.animation(.easeOut(duration: 0.08))))
            }
        }
        .padding(.horizontal, 22)
        .frame(width: size.width, height: size.height + extra, alignment: .top)
        .mask(shape)
        .background(
            ZStack {
                GlassLayer(shape: shape, clear: true, snapshot: snapshot, standIn: .white.opacity(0.05),
                           native: snapshot ? nil : GlassConfig(variant: 1, lensing: 1, scrim: 0, subdued: 0, adaptive: 0))
                // The list opens over the artwork, so the card darkens to stay readable.
                shape.fill(Color.black.opacity(0.12 + 0.35 * Double(clamp01(extra / 80))))
                shape.strokeBorder(LinearGradient(colors: [.white.opacity(0.34), .white.opacity(0.14)], startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 1)
            }
        )
    }
}

// MARK: - Lyrics

/// The song's lines beside the artwork; `LyricsStage` moves them.
struct LyricsColumn: View {
    let s: CGFloat
    @EnvironmentObject var media: MediaModel
    @ObservedObject var lyrics = LyricsModel.shared

    var body: some View {
        Group {
            switch lyrics.state {
            case .ready:
                LyricsStage(lines: lyrics.lines, s: s)
                    .padding(.horizontal, -LyricsStage.inset(s))
                    .id(media.trackID)
                    .transition(.opacity)
            case .loading:
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            case .missing, .offline, .idle:
                Text(lyrics.state == .offline ? "Can’t reach the lyrics right now" : lyrics.state == .missing ? "No lyrics for this song" : "")
                    .font(.system(size: 22 * s, weight: .semibold)).foregroundStyle(.white.opacity(0.6))
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            }
        }
        .animation(.smooth(duration: 0.4), value: lyrics.state)
    }
}

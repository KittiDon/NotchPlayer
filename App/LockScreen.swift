import AppKit
import SwiftUI

/// Player shown on the lock screen. Its window lives in a private SkyLight space
/// that draws above the login window; shown on com.apple.screenIsLocked.
final class LockScreenController {
    private var window: NSWindow!
    private let preview: Bool
    static let size = CGSize(width: 330, height: 167)
    /// Card bottom, in points above the screen bottom. 124 covered the account picture and name
    /// on the macOS 27 lock screen (the avatar's top sits ~170 pt up), so the card clears it.
    static let bottomOffset: CGFloat = 196
    /// Room around the card for its soft shadow (the window is this much bigger on each side).
    static let margin: CGFloat = 36

    init(preview: Bool) { self.preview = preview }

    func start() {
        // NotchPanel always reports an active appearance: a plain non-key window renders
        // Liquid Glass flat ("inactive"), which is what made the card look frosted.
        window = NotchPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.level = .init(rawValue: Int(CGShieldingWindowLevel()))
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        (window as? NSPanel)?.hidesOnDeactivate = false   // the login window takes over activation
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: LockScreenPlayer().environmentObject(MediaModel.lastPlayed))
        window.contentView = host
        place()
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.orderFrontRegardless()
        if !preview { SkyLightOperator.shared.delegate(window) }

        let dnc = DistributedNotificationCenter.default()
        dnc.addObserver(forName: .init("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in self?.show(true) }
        dnc.addObserver(forName: .init("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in self?.show(false) }
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in self?.place() }
        if preview { show(true) }
    }

    private func place() {
        let s = NSScreen.screens.first ?? NSScreen.main!
        let f = s.frame
        // Centred, low on the screen, just above the account picture and "Touch ID or Enter Password".
        let m = Self.margin
        window.setFrame(NSRect(x: f.midX - Self.size.width / 2 - m, y: f.minY + Self.bottomOffset - m,
                               width: Self.size.width + 2 * m, height: Self.size.height + 2 * m), display: true)
    }

    private func show(_ on: Bool) {
        // Shows the last track played whether or not it's playing (or Music is even open).
        let visible = on && (MediaModel.lastPlayed.hasMedia || preview)
        NSLog("NotchPlayer: screen %@ → lock card %@", on ? "locked" : "unlocked", visible ? "shown" : "hidden")
        // While hidden (alpha 0) the card must not swallow clicks on the desktop.
        window.ignoresMouseEvents = !visible
        if visible {
            window.orderFrontRegardless()
            // Ordering front can re-home the window to the current space: put it back in the
            // lock-screen space every time.
            if !preview { SkyLightOperator.shared.delegate(window) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.diagnose() }
        }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.35
            window.animator().alphaValue = visible ? 1 : 0
        }
    }
}

extension LockScreenController {
    /// Logs where the card ended up while locked, next to every high-level window on screen
    /// (the lock screen's own included), to compare layers.
    func diagnose() {
        guard let w = window else { return }
        NSLog("NotchPlayer: lock card visible=%d occluded=%d alpha=%.2f level=%d num=%d",
              w.isVisible ? 1 : 0, w.occlusionState.contains(.visible) ? 0 : 1, w.alphaValue, w.level.rawValue, w.windowNumber)
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        for info in list {
            let layer = info[kCGWindowLayer as String] as? Int ?? 0
            let owner = info[kCGWindowOwnerName as String] as? String ?? "?"
            let num = info[kCGWindowNumber as String] as? Int ?? 0
            guard layer >= 25 || owner.contains("NotchPlayer") || num == w.windowNumber else { continue }
            let b = info[kCGWindowBounds as String] as? [String: Any] ?? [:]
            NSLog("NotchPlayer:   win %d owner=%@ layer=%d alpha=%@ bounds=%@", num, owner, layer,
                  "\(info[kCGWindowAlpha as String] ?? "-")", "\(b)")
        }
    }
}

/// Frosted card measured from the reference lock-screen recording (≈1.285 px per pt):
/// 330×167 pt, 20 pt corners, sitting ~124 pt above the bottom of the screen.
struct LockScreenPlayer: View {
    @EnvironmentObject var media: MediaModel
    var snapshot = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 13) {
                MorphSwap(key: media.trackID, alignment: .center) { ArtworkView(image: media.artwork, corner: 12) }
                    .frame(width: 62, height: 62)
                MorphSwap(key: media.trackID) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(media.title.isEmpty ? "Not Playing" : media.title)
                            .font(.system(size: 14, weight: .semibold)).foregroundStyle(.white)
                        Text(media.artist).font(.system(size: 12)).foregroundStyle(.white.opacity(0.7))
                    }
                    .lineLimit(1)
                }
                Spacer(minLength: 8)
                Waveform(playing: media.isPlaying, color: .white.opacity(0.85), bars: 8)
                    .frame(width: 18, height: 14)
                    .padding(.trailing, 8)
            }
            ProgressBar(fill: .white.opacity(0.85), showRemaining: false).padding(.top, 14)
            HStack(spacing: 38) {
                ControlButton(symbol: "backward.fill", size: 17, color: .white.opacity(0.85)) { media.send("prev") }
                ControlButton(symbol: media.isPlaying ? "pause.fill" : "play.fill", size: 24, color: .white.opacity(0.85)) { media.send("toggle") }
                ControlButton(symbol: "forward.fill", size: 17, color: .white.opacity(0.85)) { media.send("next") }
            }
            .padding(.top, 6)
        }
        .padding(.top, 13)
        .padding(.horizontal, 16)
        .padding(.bottom, 10)
        .frame(width: LockScreenController.size.width, height: LockScreenController.size.height, alignment: .top)
        .background(
            ZStack {
                // Soft shadow, kept outside the card so it doesn't muddy the glass.
                shape.fill(Color.black)
                    .shadow(color: .black.opacity(0.3), radius: 20, y: 8)
                    .mask { OutsideOf(inner: shape).fill(style: FillStyle(eoFill: true)) }
                // The notch's own Liquid Glass (same native glass and tuning, no clip, mask or
                // shadow on it: those flatten it), without the notch's black top: just the light
                // dim the notch has at its bottom edge, so the text stays legible (user, 2026-12-05).
                GlassLayer(shape: shape, clear: true, snapshot: snapshot,
                           standIn: Color(red: 0.22, green: 0.27, blue: 0.34).opacity(0.75),
                           native: snapshot ? nil : GlassConfig.saved)
                shape.fill(Color.black.opacity(0.23))
                if snapshot {
                    shape.strokeBorder(Color.white.opacity(0.2), lineWidth: 1)
                }
            }
        )
        .padding(LockScreenController.margin)
        .preferredColorScheme(.dark)
    }
}

import AppKit
import Combine
import CoreAudio
import SwiftUI

/// Player shown on the lock screen. Its window lives in a private SkyLight space
/// that draws above the login window; shown on com.apple.screenIsLocked.
final class LockScreenController {
    private var window: NSWindow!
    /// The album view, over the whole screen. Only on screen while it's open.
    private var album: NSWindow!
    private var albumWatch: AnyCancellable?
    private let preview: Bool
    /// `--preview-lock-behind`: keeps the preview under every other window, for captures.
    private let behind = CommandLine.arguments.contains("--preview-lock-behind")
    static let size = CGSize(width: 330, height: 167)
    /// Card bottom, in points above the screen bottom. 124 covered the account picture and name
    /// on the macOS 27 lock screen (the avatar's top sits ~170 pt up), so the card clears it.
    static let bottomOffset: CGFloat = 196
    /// Room around the card for its soft shadow (the window is this much bigger on each side).
    static let margin: CGFloat = 36

    // The outputs list the card opens under its controls. The card's bottom stays put and it grows
    // upwards, so the window is tall enough for the list from the start (the empty part is clear).
    static let outsTop: CGFloat = 8, outsHeader: CGFloat = 30, rowH: CGFloat = 29.5, rowGap: CGFloat = 9
    static let maxRows = 6
    static func outputsHeight(rows: Int) -> CGFloat {
        let n = CGFloat(min(max(1, rows), maxRows))
        return outsTop + 1 + outsHeader + n * rowH + (n - 1) * rowGap + 4
    }
    static var windowHeight: CGFloat { size.height + outputsHeight(rows: maxRows) + 2 * margin }

    init(preview: Bool) { self.preview = preview }

    func start() {
        // NotchPanel always reports an active appearance: a plain non-key window renders
        // Liquid Glass flat ("inactive"), which is what made the card look frosted.
        window = makeWindow(LockScreenPlayer().environmentObject(MediaModel.lastPlayed))
        album = makeWindow(AlbumRoot().environmentObject(MediaModel.lastPlayed))
        album.alphaValue = 0
        album.ignoresMouseEvents = true
        LockUI.shared.beforeOpen = { [weak self] in self?.showAlbum(true) }
        albumWatch = LockUI.shared.$album.removeDuplicates().dropFirst().receive(on: RunLoop.main)
            .sink { [weak self] open in if !open { self?.showAlbum(false) } }
        place()
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.orderFrontRegardless()
        if !preview { SkyLightOperator.shared.delegate(window) }

        let dnc = DistributedNotificationCenter.default()
        dnc.addObserver(forName: .init("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in self?.show(true) }
        dnc.addObserver(forName: .init("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in self?.show(false) }
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in self?.place() }
        // Debug hook, like the notch's: `lock-outputs` opens or closes the card's outputs list.
        dnc.addObserver(forName: .init("com.notchplayer.debug"), object: nil, queue: .main) { n in
            switch n.object as? String {
            case "lock-outputs":
                AudioOutputs.shared.refresh()
                withAnimation(Spec.outputsSpring) { LockUI.shared.showOutputs.toggle() }
            case "lock-album": LockUI.shared.album ? LockUI.shared.close() : LockUI.shared.open()
            case "lock-lyrics": LockUI.shared.toggleLyrics()
            default: break
            }
        }
        if preview { show(true) }
    }

    private func makeWindow<V: View>(_ root: V) -> NSWindow {
        let w = NotchPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        w.isOpaque = false
        w.backgroundColor = .clear
        w.hasShadow = false
        w.level = behind ? .init(rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) + 1) : .init(rawValue: Int(CGShieldingWindowLevel()))
        w.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        w.hidesOnDeactivate = false   // the login window takes over activation
        w.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: root)
        host.sizingOptions = []       // the windows are sized in place(), never by their content
        w.contentView = host
        return w
    }

    /// Opens or folds away the album view. The small card fades under it, and the album window only
    /// exists on screen while it's needed, so it can never cover the desktop or take its clicks.
    private func showAlbum(_ open: Bool) {
        albumOff?.cancel()
        if open {
            album.alphaValue = 1
            album.ignoresMouseEvents = false
            album.orderFrontRegardless()
            if !preview { SkyLightOperator.shared.delegate(album) }
            window.ignoresMouseEvents = true
        } else {
            album.ignoresMouseEvents = true
            window.ignoresMouseEvents = !cardUp
            let off = DispatchWorkItem { [weak self] in self?.album.orderOut(nil) }
            albumOff = off
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: off)
        }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = open ? 0.18 : 0.3
            window.animator().alphaValue = cardUp && !open ? 1 : 0
        }
    }
    private var albumOff: DispatchWorkItem?
    private var cardUp = false

    private func place() {
        let s = NSScreen.screens.first ?? NSScreen.main!
        let f = s.frame
        // Centred, low on the screen, just above the account picture and "Touch ID or Enter Password".
        let m = Self.margin
        window.setFrame(NSRect(x: f.midX - Self.size.width / 2 - m, y: f.minY + Self.bottomOffset - m,
                               width: Self.size.width + 2 * m, height: Self.windowHeight), display: true)
        album.setFrame(f, display: false)
    }

    private func show(_ on: Bool) {
        // Shows the last track played whether or not it's playing (or Music is even open).
        let visible = on && (MediaModel.lastPlayed.hasMedia || preview)
        NSLog("NotchPlayer: screen %@ → lock card %@", on ? "locked" : "unlocked", visible ? "shown" : "hidden")
        // While hidden (alpha 0) the card must not swallow clicks on the desktop.
        window.ignoresMouseEvents = !visible
        cardUp = visible
        if on { AlbumArt.shared.start() } else { AlbumArt.shared.stop() }
        if !on {
            // The next lock starts with the small card and its list closed.
            LockUI.shared.showOutputs = false
            if LockUI.shared.album {
                // Unlocked from the album view: fade it out as it is, don't fold it up first.
                NSAnimationContext.runAnimationGroup({ $0.duration = 0.35; album.animator().alphaValue = 0 }) {
                    if !LockUI.shared.album { return }
                    LockUI.shared.album = false; LockUI.shared.lyrics = false
                }
                album.ignoresMouseEvents = true
            }
        }
        watch?.invalidate(); watch = nil
        if visible {
            window.orderFrontRegardless()
            // Ordering front can re-home the window to the current space: put it back in the
            // lock-screen space every time.
            if !preview { SkyLightOperator.shared.delegate(window) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.diagnose() }
            if !preview { watchForUnlock() }
        }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.35
            window.animator().alphaValue = visible ? 1 : 0
        }
    }

    // MARK: Unlock watchdog
    //
    // The lock and unlock notices can go missing or arrive out of order when the Mac is locked and
    // unlocked quickly, which left the card on the desktop (user, 2026-12-11). So while the card is
    // up, check the session's own lock flag every second and hide the card once the screen is
    // unlocked. The flag only exists while locked, so it's trusted only once it has been seen set:
    // during this lock, or (remembered) during an earlier one. If this macOS never sets it, the
    // watchdog never acts and the notices alone decide, as before.

    private var watch: Timer?
    private static let flagSeenKey = "lockFlagSeen"

    /// macOS puts CGSSessionScreenIsLocked = 1 in the session dictionary while the screen is locked.
    private static var sessionLocked: Bool {
        (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool ?? false
    }

    private func watchForUnlock() {
        var sawLocked = false
        let started = Date()
        watch = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self else { return }
            let d = UserDefaults.standard
            if Self.sessionLocked {
                sawLocked = true
                if !d.bool(forKey: Self.flagSeenKey) { d.set(true, forKey: Self.flagSeenKey) }
            } else if sawLocked || (d.bool(forKey: Self.flagSeenKey) && Date().timeIntervalSince(started) > 3) {
                NSLog("NotchPlayer: the screen is unlocked but no unlock notice came: hiding the lock card")
                self.show(false)
            }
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

/// Lock-card state that outlives the view: the controller closes the outputs list on unlock.
final class LockUI: ObservableObject {
    static let shared = LockUI()
    @Published var showOutputs = false
    /// The album view, and the lyrics beside it.
    @Published var album = false
    @Published var lyrics = false

    /// Puts the album window on screen; set by the controller.
    var beforeOpen: () -> Void = {}

    static let openSpring = Animation.spring(response: 0.52, dampingFraction: 0.86)
    static let lyricsSpring = Animation.spring(response: 0.6, dampingFraction: 0.9)

    private var motion: Animation? { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? .easeInOut(duration: 0.25) : nil }

    func open() {
        guard !album else { return }
        AlbumArt.shared.start()
        showOutputs = false
        // The window comes up first, still showing the closed state, and the change follows a beat
        // later. Doing both at once left the first opening blank: the window laid itself out with
        // the old value and missed the new one.
        beforeOpen()
        DispatchQueue.main.async { withAnimation(self.motion ?? Self.openSpring) { self.album = true } }
    }
    func close() {
        guard album else { return }
        withAnimation(motion ?? Self.openSpring) { album = false; showOutputs = false; lyrics = false }
    }
    func toggleLyrics() {
        withAnimation(motion ?? Self.lyricsSpring) { lyrics.toggle() }
        loadLyrics()
    }
    /// Lyrics are only looked up while they're open.
    func loadLyrics() {
        let m = MediaModel.lastPlayed
        guard lyrics, m.duration > 0 else { return }
        LyricsModel.shared.load(title: m.title, artist: m.artist, album: m.album, duration: m.duration)
    }
}

/// Frosted card measured from the reference lock-screen recording (≈1.285 px per pt):
/// 330×167 pt, 20 pt corners, sitting ~124 pt above the bottom of the screen. Like the iPhone's,
/// it has a favourite star at the left of the controls and an audio output button at the right,
/// which opens the outputs list under the controls.
struct LockScreenPlayer: View {
    @ObservedObject var ui = LockUI.shared
    @ObservedObject var outputs = AudioOutputs.shared
    var snapshot = false

    var body: some View {
        let extra = ui.showOutputs ? LockScreenController.outputsHeight(rows: outputs.devices.count) : 0
        let card = LockCard(extra: extra, snapshot: snapshot)
        // In the window the card sits at the bottom, so it grows upwards when the list opens.
        if snapshot { card } else { card.frame(maxHeight: .infinity, alignment: .bottom) }
    }
}

/// The card itself. `extra` (the outputs list's height) is animated frame by frame, so the glass,
/// which takes its shape from its size, grows with the card instead of jumping to the end size.
struct LockCard: View, Animatable {
    var extra: CGFloat
    var snapshot: Bool
    var animatableData: CGFloat { get { extra } set { extra = newValue } }
    @EnvironmentObject var media: MediaModel
    @ObservedObject var ui = LockUI.shared
    @ObservedObject var outputs = AudioOutputs.shared

    /// The iPhone shows AirPlay's symbol while the Mac's own speakers play, else the device's own.
    private var outputSymbol: String {
        guard let d = outputs.current, d.transport != kAudioDeviceTransportTypeBuiltIn else { return "airplayaudio" }
        return d.symbol
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)
        let dim = Color.white.opacity(0.7)
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 13) {
                MorphSwap(key: media.trackID, alignment: .center) { ArtworkView(image: media.artwork, corner: 12) }
                    .frame(width: 62, height: 62)
                    .contentShape(Rectangle())
                    .onTapGesture { ui.open() }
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
            ZStack {
                HStack(spacing: 38) {
                    ControlButton(symbol: "backward.fill", size: 17, color: .white.opacity(0.85)) { media.send("prev") }
                    ControlButton(symbol: media.isPlaying ? "pause.fill" : "play.fill", size: 24, color: .white.opacity(0.85)) { media.send("toggle") }
                    ControlButton(symbol: "forward.fill", size: 17, color: .white.opacity(0.85)) { media.send("next") }
                }
                // Star and output at the edges, their symbols lined up with the artwork and the time.
                HStack {
                    ControlButton(symbol: media.isFavorite ? "star.fill" : "star", size: 16, color: dim,
                                  hoverCircle: 32, weight: .regular) { media.toggleFavorite() }
                        .padding(.leading, -8)
                    Spacer()
                    ControlButton(symbol: outputSymbol, size: 16, color: ui.showOutputs ? .white : dim,
                                  hoverCircle: 32, weight: .regular) {
                        outputs.refresh()
                        withAnimation(Spec.outputsSpring) { ui.showOutputs.toggle() }
                    }
                    .padding(.trailing, -8)
                }
            }
            .padding(.top, 6)
            if ui.showOutputs {
                LockOutputsList()
                    .transition(.asymmetric(insertion: .opacity.animation(.easeOut(duration: 0.12)),
                                            removal: .opacity.animation(.easeOut(duration: 0.08))))
            }
        }
        .padding(.top, 13)
        .padding(.horizontal, 16)
        .padding(.bottom, 10)
        .frame(width: LockScreenController.size.width, height: LockScreenController.size.height + extra, alignment: .top)
        .mask(shape)   // the list is revealed as the card grows, never drawn past its edge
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

/// The card's outputs list: every output device, the current one first. Tap a row to switch to it;
/// drag across the selected row to set its volume. Rows morph in one after another.
struct LockOutputsList: View {
    private typealias L = LockScreenController
    @ObservedObject var outputs = AudioOutputs.shared
    private var rows: [AudioOutputs.Device] {
        let all = outputs.devices.filter { $0.id == outputs.currentID } + outputs.devices.filter { $0.id != outputs.currentID }
        return Array(all.prefix(LockScreenController.maxRows))
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Rectangle().fill(Color.white.opacity(0.12)).frame(height: 1)
                .padding(.horizontal, -16)   // edge to edge, past the card's padding
                .padding(.top, L.outsTop)
            Text("Outputs").font(.system(size: 13, weight: .bold)).foregroundStyle(.white.opacity(0.85))
                .frame(height: L.outsHeader)
            VStack(spacing: L.rowGap) {
                ForEach(Array(rows.enumerated()), id: \.element.id) { i, d in
                    OutputRow(device: d, selected: d.id == outputs.currentID)
                        .frame(height: L.rowH)
                        .transition(.asymmetric(
                            insertion: .morph.animation(.easeOut(duration: 0.26).delay(0.1 + 0.08 * Double(i))),
                            removal: .morph.animation(.easeOut(duration: 0.1))))
                }
            }
        }
        .frame(height: L.outputsHeight(rows: rows.count), alignment: .top)
    }
}

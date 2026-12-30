import AppKit
import SwiftUI

/// Renders the notch (compact + expanded) and lock-screen player to PNGs, for
/// visual comparison without Screen Recording permission. Trigger with the
/// distributed notification "com.notchplayer.snapshot" (userInfo["dir"] = output folder).
enum Snapshotter {
    static func listen(metrics: @escaping () -> NotchMetrics) {
        DistributedNotificationCenter.default().addObserver(forName: .init("com.notchplayer.snapshot"), object: nil, queue: .main) { n in
            let dir = (n.userInfo?["dir"] as? String) ?? NSTemporaryDirectory()
            render(dir: dir, metrics: metrics())
        }
    }

    @MainActor static func render(dir: String, metrics: NotchMetrics) {
        let media = MediaModel.shared.hasMedia ? MediaModel.shared : demoMedia()
        let wallpaper = LinearGradient(colors: [Color(red: 0.36, green: 0.40, blue: 0.70), Color(red: 0.62, green: 0.55, blue: 0.75)],
                                       startPoint: .top, endPoint: .bottom)
        // 600×400 pt at 2x = the reference crops (reference/rec/f, notch centred at x 300 pt).
        func notch(_ ui: NotchUI, forced: NotchFrame? = nil, content: CGFloat? = nil) -> some View {
            NotchRoot(snapshot: true, forced: forced, forcedContent: content).environmentObject(ui).environmentObject(media)
                .frame(width: 600, height: 400, alignment: .top).clipped()
                .background(wallpaper)
        }
        let states: [(String, NotchState, Bool, Bool, Bool)] = [
            ("collapsed", .compact, false, false, false), ("hover", .compact, true, false, false),
            ("hoverwave", .compact, true, false, true), ("expanded", .expanded, false, false, false),
            ("outputs", .expanded, false, true, false)]
        for (name, st, swell, outs, wave) in states {
            let ui = NotchUI(); ui.metrics = metrics; ui.state = st; ui.swell = swell; ui.showOutputs = outs; ui.hoverWave = wave
            ui.outputRows = AudioOutputs.shared.devices.count
            save(notch(ui), to: "\(dir)/notch-\(name).png")
        }
        // Paused: empty pill, its hover swell, and the player with dimmed artwork.
        for (name, st, swell) in [("paused", NotchState.compact, false), ("paused-hover", .compact, true), ("paused-expanded", .expanded, false)] {
            let ui = NotchUI(); ui.metrics = metrics; ui.state = st; ui.swell = swell; ui.live = false
            save(notch(ui), to: "\(dir)/notch-\(name).png")
        }
        // Claude Code's pill: (name, phase, hover, pointer over the word, music playing).
        let claude: [(String, ClaudeActivity.Phase, Bool, Bool, Bool)] = [
            ("working", .working, false, false, false), ("done", .done, false, false, false), ("waiting", .waiting, false, false, false),
            ("working-music", .working, false, false, true), ("done-hover", .done, true, false, true), ("open-hover", .done, true, true, false)]
        for (name, phase, swell, label, music) in claude {
            let ui = NotchUI(); ui.metrics = metrics; ui.state = .compact; ui.swell = swell; ui.live = music
            ui.subject = .claude; ui.hoverClaude = label; ui.claudeWide = Spec.claudeWide(digits: 5)
            ui.claude = .init(phase: phase, tokens: 12_345, took: name == "done" ? 23 : 252, working: 1, turn: 1)
            save(notch(ui), to: "\(dir)/claude-\(name).png")
        }
        // Mid-morph frames: (open progress, content progress).
        for (p, c, tag) in [(0.27, 0.1, "open-05"), (0.75, 0.42, "open-12"), (0.94, 0.6, "open-15"), (1.05, 0.9, "open-22"),
                             (0.6, 0.0, "close-13"), (0.3, 0.0, "close-20")] {
            let ui = NotchUI(); ui.metrics = metrics; ui.state = c > 0 ? .expanded : .compact
            save(notch(ui, forced: NotchFrame(open: p, swell: 0, media: 1, extra: 0), content: c), to: "\(dir)/anim-\(tag).png")
        }
        let lock = LockScreenPlayer(snapshot: true).environmentObject(media)
            .padding(.vertical, 40).padding(.horizontal, 60)
            .background(LinearGradient(colors: [Color(red: 0.25, green: 0.3, blue: 0.38), Color(red: 0.1, green: 0.13, blue: 0.18)],
                                       startPoint: .top, endPoint: .bottom))
        save(lock, to: "\(dir)/lockscreen.png")
    }

    /// Stand-in track so snapshots work when Apple Music isn't playing.
    static func demoMedia() -> MediaModel {
        let m = MediaModel()
        m.title = "Demo Song Title"; m.artist = "Demo Artist"; m.album = "Demo Album"
        m.duration = 248; m.elapsed = 74; m.elapsedAt = Date(); m.isPlaying = true
        let img = NSImage(size: NSSize(width: 300, height: 300), flipped: false) { r in
            NSGradient(colors: [.systemPink, .systemOrange, .systemPurple])?.draw(in: r, angle: 45); return true
        }
        m.artwork = img; m.accent = MediaModel.accentColor(img)
        return m
    }

    @MainActor private static func save<V: View>(_ v: V, to path: String) {
        let r = ImageRenderer(content: v)
        r.scale = 2
        guard let cg = r.cgImage else { return }
        let rep = NSBitmapImageRep(cgImage: cg)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }
}

import AppKit
import SwiftUI
import CoreImage
import ImageIO
import Combine

/// Now-playing state, fed by NotchMRHelper over distributed notifications.
final class MediaModel: ObservableObject {
    static let shared = MediaModel()

    /// The last track that played, kept when Music pauses, stops or quits, and across launches.
    /// The lock-screen card always shows this one (user, 2026-12-05: "it should show the last
    /// music played… if it's playing or if it's not, that doesn't matter").
    static let lastPlayed: MediaModel = {
        let m = MediaModel()
        m.isLastPlayed = true
        m.restoreLast()
        m.mirror = shared.objectWillChange.sink { [weak m] _ in
            DispatchQueue.main.async { m?.copyFromShared() }
        }
        return m
    }()
    private var isLastPlayed = false
    private var mirror: AnyCancellable?

    @Published var title = ""
    @Published var artist = ""
    @Published var album = ""
    @Published var duration: Double = 0
    @Published var elapsed: Double = 0
    @Published var elapsedAt = Date()
    @Published var isPlaying = false {
        didSet {
            guard !isLastPlayed, isPlaying != oldValue else { return }
            mediaLog.log("shown: \(self.isPlaying ? "playing" : "paused", privacy: .public)")
            AudioLevels.shared.update(playing: isPlaying && hasMedia)
        }
    }
    @Published var artwork: NSImage?
    @Published var accent: Color = .white
    @Published var bundleID = ""
    @Published var isFavorite = false

    var hasMedia: Bool { !title.isEmpty }
    /// The artwork's file, for views that want it larger than `artwork`.
    private(set) var artPath = ""
    private let dnc = DistributedNotificationCenter.default()
    private var helper: Process?

    func currentElapsed(at date: Date = Date()) -> Double {
        guard duration > 0 else { return 0 }
        let e = isPlaying ? elapsed + date.timeIntervalSince(elapsedAt) : elapsed
        return min(max(e, 0), duration)
    }

    func start() {
        dnc.addObserver(forName: .init("com.notchplayer.nowPlaying"), object: nil, queue: .main) { [weak self] n in
            self?.receive(n.userInfo ?? [:])
        }
        launchHelper()
        dnc.postNotificationName(.init("com.notchplayer.request"), object: nil, userInfo: nil, deliverImmediately: true)
        // Debug: `toggle` presses play/pause exactly as the button does, for timing it from outside.
        dnc.addObserver(forName: .init("com.notchplayer.debug"), object: nil, queue: .main) { [weak self] n in
            if n.object as? String == "toggle" { self?.send("toggle") }
        }
    }

    private func launchHelper() {
        let exe = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Helpers/NotchMRHelper.app/Contents/MacOS/NotchMRHelper")
        guard FileManager.default.isExecutableFile(atPath: exe.path) else { NSLog("NotchPlayer: helper missing at \(exe.path)"); return }
        let p = Process()
        p.executableURL = exe
        p.arguments = [String(ProcessInfo.processInfo.processIdentifier)]
        p.terminationHandler = { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self?.launchHelper() }
        }
        try? p.run()
        helper = p
    }

    func stop() { helper?.terminationHandler = nil; helper?.terminate() }

    // MARK: Music open but not the now-playing app

    /// True while the shown track comes from asking Music directly (it is paused, or another
    /// app such as a browser video owns "now playing"). Commands then go to Music by AppleScript
    /// so they never pause the other app.
    private(set) var viaScript = false
    private var scriptBusy = false
    private static let scriptQueue = DispatchQueue(label: "notchplayer.musicscript", qos: .userInitiated)

    private func receive(_ u: [AnyHashable: Any]) {
        let title = u["title"] as? String ?? ""
        if title.isEmpty, u["musicRunning"] as? Bool == true {
            fetchFromMusic()
        } else {
            viaScript = false
            apply(u)
        }
    }

    private func fetchFromMusic() {
        guard !scriptBusy else { return }
        scriptBusy = true
        Self.scriptQueue.async { [weak self] in
            let src = """
            tell application "Music"
                if player state is stopped then return {}
                set t to current track
                return {name of t, artist of t, album of t, duration of t, player position, (player state as text), (persistent ID of t)}
            end tell
            """
            var err: NSDictionary?
            let r = NSAppleScript(source: src)?.executeAndReturnError(&err)
            var payload: [String: Any] = ["title": "", "playing": false, "bundle": "com.apple.Music"]
            if err == nil, let r, r.numberOfItems >= 7 {
                let str = { (i: Int) in r.atIndex(i)?.stringValue ?? "" }
                let pid = str(7)
                payload = [
                    "title": str(1), "artist": str(2), "album": str(3),
                    "duration": r.atIndex(4)?.doubleValue ?? 0, "elapsed": r.atIndex(5)?.doubleValue ?? 0,
                    "at": Date().timeIntervalSince1970, "playing": str(6) == "playing",
                    "art": Self.musicArtwork(persistentID: pid), "bundle": "com.apple.Music",
                ]
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.scriptBusy = false
                self.viaScript = true
                self.apply(payload)
            }
        }
    }

    /// Current track's artwork from Music, cached by persistent ID next to the helper's cache.
    private static func musicArtwork(persistentID pid: String) -> String {
        guard !pid.isEmpty else { return "" }
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("NotchPlayer", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("art-music-\(pid).img")
        if FileManager.default.fileExists(atPath: url.path) { return url.path }
        for prop in ["raw data", "data"] {
            var err: NSDictionary?
            let r = NSAppleScript(source: "tell application \"Music\" to get \(prop) of artwork 1 of current track")?.executeAndReturnError(&err)
            if err == nil, let d = r?.data, d.count > 64 {
                try? d.write(to: url)
                return url.path
            }
        }
        return ""
    }

    private func musicScript(_ cmd: String, value: Double?) {
        let line: String
        switch cmd {
        case "play": line = "play"
        case "pause": line = "pause"
        case "toggle": line = "playpause"
        case "next": line = "next track"
        case "prev": line = "previous track"
        case "seek": line = "set player position to \(value ?? 0)"
        default: return
        }
        Self.scriptQueue.async { [weak self] in
            var err: NSDictionary?
            Self.compiled("tell application \"Music\" to \(line)")?.executeAndReturnError(&err)
            for d in [0.15, 0.6] { DispatchQueue.main.asyncAfter(deadline: .now() + d) { self?.fetchFromMusic() } }
        }
    }

    /// Compiled once and reused: compiling an AppleScript costs more than running it, and a press
    /// should reach Music as fast as possible. Script queue only.
    private static var scriptCache: [String: NSAppleScript] = [:]
    private static func compiled(_ src: String) -> NSAppleScript? {
        if let s = scriptCache[src] { return s }
        guard let s = NSAppleScript(source: src) else { return nil }
        var err: NSDictionary?
        s.compileAndReturnError(&err)
        scriptCache[src] = s
        return s
    }

    /// Bumped on every track change; views use it as an identity to morph old → new.
    @Published var trackID = 0
    private var pendingTrack: DispatchWorkItem?
    private static let decodeQueue = DispatchQueue(label: "notchplayer.artwork", qos: .userInitiated)

    private func apply(_ u: [AnyHashable: Any]) {
        let newTitle = u["title"] as? String ?? ""
        let newArtist = u["artist"] as? String ?? ""
        let newAlbum = u["album"] as? String ?? ""
        let path = u["art"] as? String ?? ""
        let at = Date(timeIntervalSince1970: u["at"] as? Double ?? Date().timeIntervalSince1970)
        let e = u["elapsed"] as? Double ?? 0
        var playing = u["playing"] as? Bool ?? false
        if let p = promised {
            if playing == p.playing || Date() > p.until {
                promised = nil                // Music caught up, or never did: show the truth
            } else {
                playing = p.playing           // a report from before the command took effect
            }
        }
        bundleID = u["bundle"] as? String ?? ""

        let trackChanged = newTitle != title || newArtist != artist || newAlbum != album
        if trackChanged {
            // Rapid skips send a burst of half-updated payloads. Wait for them to settle,
            // decode the artwork off the main thread, then swap everything in one animation.
            pendingTrack?.cancel()
            let work = DispatchWorkItem { [weak self] in
                Self.decodeQueue.async {
                    let img = path.isEmpty ? nil : Self.loadArtwork(path)
                    let accent = img.map(Self.accentColor) ?? .white
                    DispatchQueue.main.async {
                        guard let self else { return }
                        withAnimation(.smooth(duration: 0.5)) {
                            self.title = newTitle; self.artist = newArtist; self.album = newAlbum
                            self.duration = u["duration"] as? Double ?? 0
                            self.elapsed = e; self.elapsedAt = at; self.isPlaying = playing
                            self.artPath = path; self.artwork = img; self.accent = accent
                            self.trackID &+= 1
                        }
                        self.pendingTrack = nil
                        if !newTitle.isEmpty { self.refreshFavorite() }
                    }
                }
            }
            pendingTrack = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: work)
            return
        }
        if pendingTrack?.isCancelled == false, pendingTrack != nil { return } // a swap is in flight

        duration = u["duration"] as? Double ?? duration
        // Avoid tiny jitter from repeated polls.
        if abs((e + (playing ? Date().timeIntervalSince(at) : 0)) - currentElapsed()) > 1.0 || playing != isPlaying {
            withAnimation(.smooth(duration: 0.35)) { elapsed = e; elapsedAt = at }
        }
        if playing != isPlaying { withAnimation(.smooth(duration: 0.3)) { isPlaying = playing } }
        if path != artPath {
            artPath = path
            Self.decodeQueue.async {
                let img = path.isEmpty ? nil : Self.loadArtwork(path)
                let accent = img.map(Self.accentColor) ?? .white
                DispatchQueue.main.async {
                    guard path == self.artPath else { return }
                    withAnimation(.smooth(duration: 0.45)) { self.artwork = img; self.accent = accent }
                }
            }
        }
    }

    /// Decodes and downsamples artwork (max 400 px) so drawing it never stalls the UI.
    static func loadArtwork(_ path: String, maxPixels: Int = 400) -> NSImage? {
        let url = URL(fileURLWithPath: path) as CFURL
        guard let src = CGImageSourceCreateWithURL(url, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixels,
                kCGImageSourceShouldCacheImmediately: true,
              ] as CFDictionary) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }

    func send(_ cmd: String, value: Double? = nil) {
        mediaLog.log("press: \(cmd, privacy: .public)")
        if isLastPlayed {
            // Live track present: control it. Otherwise Music is closed or empty: wake it up
            // with the command (AppleScript launches Music and resumes the last track).
            if MediaModel.shared.hasMedia { MediaModel.shared.send(cmd, value: value); return }
            musicScript(cmd == "toggle" ? "play" : cmd, value: value)
            if cmd == "toggle" { promise(!isPlaying) }
            return
        }
        // The command goes out first: it must never wait on anything, the UI included.
        if viaScript {
            musicScript(cmd, value: value)
        } else {
            var info: [String: Any] = ["cmd": cmd]
            if let value { info["value"] = value }
            dnc.postNotificationName(.init("com.notchplayer.command"), object: nil, userInfo: info, deliverImmediately: true)
        }
        switch cmd {
        case "toggle": promise(!isPlaying)
        case "play": promise(true)
        case "pause": promise(false)
        case "seek": if let value { elapsed = value; elapsedAt = Date() }
        default: break
        }
    }

    // MARK: Play/pause promise
    //
    // The button flips the moment it's pressed, and then holds. Music takes a beat to act on a
    // command, and the reports that arrive in that beat still carry the old state: taken at face
    // value they flipped the button back and then forward again, which felt like lag
    // (user, 2026-12-11). Reports that contradict the press are ignored for a short window; one
    // that agrees ends it early. If Music never follows (a track that won't load), the window
    // runs out and the button shows what Music is really doing.

    private var promised: (playing: Bool, until: Date)?
    private static let promiseWindow: TimeInterval = 2.5

    private func promise(_ playing: Bool) {
        promised = (playing, Date().addingTimeInterval(Self.promiseWindow))
        guard playing != isPlaying else { return }
        elapsed = currentElapsed(); elapsedAt = Date()
        isPlaying = playing
    }

    private var holdingPromise: Bool { promised.map { Date() < $0.until } ?? false }

    // MARK: Last played (lock screen)

    private static var lastDir: URL {
        let d = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("NotchPlayer")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }
    private var savedTrackID = -1
    private var savedPlaying: Bool?

    /// Copies the live model in whenever it has a track; keeps the old one when it doesn't.
    private func copyFromShared() {
        let s = MediaModel.shared
        guard s.hasMedia else {
            // While a press is still waking Music up, keep showing what was pressed.
            if isPlaying, !holdingPromise { isPlaying = false; elapsed = currentElapsed(); elapsedAt = Date(); saveLast() }
            return
        }
        promised = nil   // the live model has the track now, and its own promise
        if title != s.title { title = s.title }
        if artist != s.artist { artist = s.artist }
        if album != s.album { album = s.album }
        if duration != s.duration { duration = s.duration }
        if elapsed != s.elapsed { elapsed = s.elapsed }
        if elapsedAt != s.elapsedAt { elapsedAt = s.elapsedAt }
        if isPlaying != s.isPlaying { isPlaying = s.isPlaying }
        artPath = s.artPath
        if artwork !== s.artwork { artwork = s.artwork; accent = s.accent }
        if trackID != s.trackID { trackID = s.trackID }
        if savedTrackID != trackID || savedPlaying != isPlaying { saveLast() }
    }

    private func saveLast() {
        savedTrackID = trackID; savedPlaying = isPlaying
        UserDefaults.standard.set([
            "title": title, "artist": artist, "album": album, "duration": duration,
            "elapsed": currentElapsed(), "art": artPath,
        ] as [String: Any], forKey: "lastPlayed")
        let url = Self.lastDir.appendingPathComponent("last-artwork.png")
        if let tiff = artwork?.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
           let png = rep.representation(using: .png, properties: [:]) {
            try? png.write(to: url)
        }
    }

    private func restoreLast() {
        guard let d = UserDefaults.standard.dictionary(forKey: "lastPlayed"),
              let t = d["title"] as? String, !t.isEmpty else { return }
        title = t
        artist = d["artist"] as? String ?? ""
        album = d["album"] as? String ?? ""
        duration = d["duration"] as? Double ?? 0
        elapsed = d["elapsed"] as? Double ?? 0
        elapsedAt = Date()
        isPlaying = false
        artPath = d["art"] as? String ?? ""
        let path = Self.lastDir.appendingPathComponent("last-artwork.png").path
        if let img = Self.loadArtwork(path) { artwork = img; accent = Self.accentColor(img) }
    }

    /// Average artwork colour, softened for the waveform (muted, mid-bright: a dark
    /// green/pink cover gives #969A85).
    static func accentColor(_ img: NSImage) -> Color {
        guard let tiff = img.tiffRepresentation, let ci = CIImage(data: tiff),
              let f = CIFilter(name: "CIAreaAverage", parameters: [kCIInputImageKey: ci, kCIInputExtentKey: CIVector(cgRect: ci.extent)]),
              let out = f.outputImage else { return .white }
        var px = [UInt8](repeating: 0, count: 4)
        CIContext().render(out, toBitmap: &px, rowBytes: 4, bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
        let c = NSColor(red: CGFloat(px[0]) / 255, green: CGFloat(px[1]) / 255, blue: CGFloat(px[2]) / 255, alpha: 1)
        var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        c.usingColorSpace(.deviceRGB)?.getHue(&h, saturation: &s, brightness: &b, alpha: &a)
        return Color(hue: h, saturation: min(s * 0.75, 0.6), brightness: min(max(b, 0.6), 0.9))
    }
}

func formatTime(_ t: Double) -> String {
    guard t.isFinite, t >= 0 else { return "0:00" }
    let s = Int(t.rounded(.down))
    return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
}

// MARK: - Apple Music favourite (star) via AppleScript

extension MediaModel {
    private static func runScript(_ src: String) -> NSAppleEventDescriptor? {
        var err: NSDictionary?
        let r = NSAppleScript(source: src)?.executeAndReturnError(&err)
        return err == nil ? r : nil
    }
    /// Reads the current track's favourite state (`favorited`, falling back to the older `loved`).
    func refreshFavorite() {
        DispatchQueue.global(qos: .userInitiated).async {
            let r = Self.runScript("tell application \"Music\" to get favorited of current track")
                ?? Self.runScript("tell application \"Music\" to get loved of current track")
            let v = r?.booleanValue ?? false
            DispatchQueue.main.async { self.isFavorite = v }
        }
    }
    func toggleFavorite() {
        let target = !isFavorite
        isFavorite = target
        DispatchQueue.global(qos: .userInitiated).async {
            if Self.runScript("tell application \"Music\" to set favorited of current track to \(target)") == nil {
                _ = Self.runScript("tell application \"Music\" to set loved of current track to \(target)")
            }
        }
    }
}

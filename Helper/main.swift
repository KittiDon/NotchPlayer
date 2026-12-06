// NotchMRHelper — background helper that reads now-playing info via MediaRemote.
// Its bundle ID starts with com.apple. because mediaremoted only answers such clients
// on macOS 15.4+. It talks to NotchPlayer over distributed notifications.
import AppKit
import Foundation

let mr = dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote", RTLD_NOW)
guard mr != nil else { FileHandle.standardError.write("MediaRemote missing\n".data(using: .utf8)!); exit(1) }
func sym<T>(_ name: String, _: T.Type) -> T? {
    guard let p = dlsym(mr, name) else { return nil }
    return unsafeBitCast(p, to: T.self)
}

typealias GetInfoF = @convention(c) (DispatchQueue, @escaping @convention(block) (NSDictionary?) -> Void) -> Void
typealias IsPlayingF = @convention(c) (DispatchQueue, @escaping @convention(block) (Bool) -> Void) -> Void
typealias RegisterF = @convention(c) (DispatchQueue) -> Void
typealias SendCmdF = @convention(c) (Int32, NSDictionary?) -> Bool
typealias SetElapsedF = @convention(c) (Double) -> Void
typealias GetClientF = @convention(c) (DispatchQueue, @escaping @convention(block) (AnyObject?) -> Void) -> Void
typealias ClientBundleF = @convention(c) (AnyObject?) -> NSString?

let getInfo = sym("MRMediaRemoteGetNowPlayingInfo", GetInfoF.self)!
let isPlayingF = sym("MRMediaRemoteGetNowPlayingApplicationIsPlaying", IsPlayingF.self)
let register = sym("MRMediaRemoteRegisterForNowPlayingNotifications", RegisterF.self)
let sendCmd = sym("MRMediaRemoteSendCommand", SendCmdF.self)
let setElapsed = sym("MRMediaRemoteSetElapsedTime", SetElapsedF.self)
let getClient = sym("MRMediaRemoteGetNowPlayingClient", GetClientF.self)
let clientBundle = sym("MRNowPlayingClientGetBundleIdentifier", ClientBundleF.self)
let clientParentBundle = sym("MRNowPlayingClientGetParentAppBundleIdentifier", ClientBundleF.self)

let dnc = DistributedNotificationCenter.default()
let cacheDir: URL = {
    let u = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("NotchPlayer", isDirectory: true)
    try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
    return u
}()

@Sendable func djb2(_ s: String) -> UInt64 { s.utf8.reduce(5381) { ($0 &<< 5) &+ $0 &+ UInt64($1) } }

var lastSignature = ""
var lastArtPath = ""
var lastBundle = ""

func publish(force: Bool = false) {
    getInfo(.main) { infoNS in
        let info = (infoNS as? [String: Any]) ?? [:]
        let k = { (s: String) in info["kMRMediaRemoteNowPlayingInfo" + s] }
        let title = k("Title") as? String ?? ""
        let artist = k("Artist") as? String ?? ""
        let album = k("Album") as? String ?? ""
        let duration = k("Duration") as? Double ?? 0
        var elapsed = k("ElapsedTime") as? Double ?? 0
        let rate = k("PlaybackRate") as? Double ?? 0
        if let ts = k("Timestamp") as? Date, rate > 0 { elapsed += Date().timeIntervalSince(ts) * rate }

        var artPath = ""
        if let data = k("ArtworkData") as? Data, !data.isEmpty {
            let key = (k("ArtworkIdentifier") as? String) ?? "\(title)|\(album)|\(artist)|\(data.count)"
            let url = cacheDir.appendingPathComponent("art-\(djb2(key)).img")
            if !FileManager.default.fileExists(atPath: url.path) { try? data.write(to: url) }
            artPath = url.path
        } else if !title.isEmpty, title + album == lastSignature {
            artPath = lastArtPath // artwork sometimes arrives late; keep previous
        }
        lastSignature = title + album
        lastArtPath = artPath

        let finish: (Bool, String) -> Void = { playing, bundle in
            // Apple Music only: anything else playing is reported as "nothing".
            let isMusic = bundle == "com.apple.Music"
            let payload: [String: Any] = isMusic ? [
                "title": title, "artist": artist, "album": album,
                "duration": duration, "elapsed": elapsed, "at": Date().timeIntervalSince1970,
                "playing": playing, "art": artPath, "bundle": bundle,
            ] : ["title": "", "playing": false, "bundle": bundle,
                 // Music open but not the now-playing app (e.g. paused while a video plays):
                 // the app then reads Music's own track so the pill stays up.
                 "musicRunning": !NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Music").isEmpty]
            dnc.postNotificationName(.init("com.notchplayer.nowPlaying"), object: nil, userInfo: payload, deliverImmediately: true)
        }
        let withPlaying: (String) -> Void = { bundle in
            if let isPlayingF { isPlayingF(.main) { finish($0, bundle) } } else { finish(rate > 0, bundle) }
        }
        if let getClient, let clientBundle {
            getClient(.main) { c in
                let b = (clientParentBundle?(c) as String?) ?? (clientBundle(c) as String?) ?? ""
                lastBundle = b
                withPlaying(b)
            }
        } else { withPlaying("") }
    }
}

// Commands from the app: toggle / play / pause / next / prev / seek
dnc.addObserver(forName: .init("com.notchplayer.command"), object: nil, queue: .main) { n in
    guard let cmd = n.userInfo?["cmd"] as? String, lastBundle == "com.apple.Music" else { return }
    switch cmd {
    case "play": _ = sendCmd?(0, nil)
    case "pause": _ = sendCmd?(1, nil)
    case "toggle": _ = sendCmd?(2, nil)
    case "next": _ = sendCmd?(4, nil)
    case "prev": _ = sendCmd?(5, nil)
    case "seek": if let t = n.userInfo?["value"] as? Double { setElapsed?(t) }
    default: break
    }
    for d in [0.15, 0.5, 1.2] { DispatchQueue.main.asyncAfter(deadline: .now() + d) { publish() } }
}
dnc.addObserver(forName: .init("com.notchplayer.request"), object: nil, queue: .main) { _ in publish() }

register?(.main)
for name in ["kMRMediaRemoteNowPlayingInfoDidChangeNotification",
             "kMRMediaRemoteNowPlayingApplicationIsPlayingDidChangeNotification",
             "kMRMediaRemoteNowPlayingApplicationDidChangeNotification"] {
    NotificationCenter.default.addObserver(forName: .init(name), object: nil, queue: .main) { _ in publish() }
}

// Quit when the parent app goes away.
let parentPID = CommandLine.arguments.count > 1 ? pid_t(CommandLine.arguments[1]) ?? 0 : 0
Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { _ in
    if parentPID > 0, kill(parentPID, 0) != 0 { exit(0) }
    publish()
}
publish()
NSApplication.shared.setActivationPolicy(.prohibited)
RunLoop.main.run()

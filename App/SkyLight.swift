import AppKit

/// Moves windows into a private SkyLight space that sits above the lock screen.
final class SkyLightOperator {
    static let shared = SkyLightOperator()

    private typealias MainConnF = @convention(c) () -> Int32
    private typealias LoginConnF = @convention(c) (Int32) -> Int32
    private typealias SpaceCreateF = @convention(c) (Int32, Int32, Int32) -> UInt64
    private typealias SetLevelF = @convention(c) (Int32, UInt64, Int32) -> Int32
    private typealias ShowSpacesF = @convention(c) (Int32, CFArray) -> Int32
    private typealias AddWindowsF = @convention(c) (Int32, UInt64, CFArray, Int32) -> Int32

    private let cid: Int32
    private let space: UInt64
    private let addWindows: AddWindowsF?

    private init() {
        let h = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/Versions/A/SkyLight", RTLD_NOW)
        func f<T>(_ n: String, _: T.Type) -> T? { dlsym(h, n).map { unsafeBitCast($0, to: T.self) } }
        guard let main = f("SLSMainConnectionID", MainConnF.self),
              let create = f("SLSSpaceCreate", SpaceCreateF.self),
              let level = f("SLSSpaceSetAbsoluteLevel", SetLevelF.self),
              let show = f("SLSShowSpaces", ShowSpacesF.self) else {
            cid = 0; space = 0; addWindows = nil
            NSLog("NotchPlayer: SkyLight symbols unavailable")
            return
        }
        cid = main()
        // Mark this connection as a login-window
        // connection, which lets its windows draw over the lock screen, then make a space at
        // absolute level 200. Level 100 alone sits under the macOS 27 lock screen.
        if let login = f("SLSSetLoginwindowConnection", LoginConnF.self) {
            let err = login(cid)
            NSLog("NotchPlayer: SLSSetLoginwindowConnection → %d", err)
        }
        space = create(cid, 1, 0)
        // Space levels (CGSSpaceAbsoluteLevel): 100 setup assistant, 200 security agent,
        // 300 screen lock, 400 notification centre at screen lock, 500 boot progress.
        // Diagnostics on macOS 27 showed our card on screen but occluded at 200, so the lock
        // screen sits above that: 400 is the level Notification Centre uses over the lock screen.
        // Override with `defaults write dev.notchplayer.app lockSpaceLevel -int N`.
        let d = UserDefaults.standard
        let lvl = d.object(forKey: "lockSpaceLevel") != nil ? Int32(d.integer(forKey: "lockSpaceLevel")) : 400
        let lv = level(cid, space, lvl)
        let sh = show(cid, [NSNumber(value: space)] as CFArray)
        NSLog("NotchPlayer: lock space %llu at level %d → %d show → %d", space, lvl, lv, sh)
        addWindows = f("SLSSpaceAddWindowsAndRemoveFromSpaces", AddWindowsF.self)
    }

    func delegate(_ window: NSWindow) {
        guard let addWindows, space != 0 else { return }
        let err = addWindows(cid, space, [NSNumber(value: window.windowNumber)] as CFArray, 7)
        NSLog("NotchPlayer: lock window %d → space %llu (%d)", window.windowNumber, space, err)
    }
}

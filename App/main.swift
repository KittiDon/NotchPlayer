import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    let notch = NotchController()
    lazy var lock = LockScreenController(preview: CommandLine.arguments.contains { $0.hasPrefix("--preview-lock") })
    func applicationDidFinishLaunching(_ n: Notification) {
        MediaModel.shared.start()
        ClaudeActivity.shared.start()
        notch.start()
        lock.start()
        Snapshotter.listen { [notch] in notch.ui.metrics }
        if CommandLine.arguments.contains("--glass-lab") { GlassLab.open() }
    }
    func applicationWillTerminate(_ n: Notification) { MediaModel.shared.stop() }
}

let app = NSApplication.shared
// Before any window exists: register the lock-screen space (and the login-window
// connection that lets it draw over the lock screen).
_ = SkyLightOperator.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()

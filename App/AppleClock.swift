import AppKit
import SwiftUI

/// The lock screen's own date and clock. They come from LoginUIKit, the private system framework
/// that draws the lock screen, so they have the font, weight and numerals chosen in System Settings
/// and the same Liquid Glass. They stand exactly where the lock screen has them, so opening the
/// album view changes what's behind the clock and never the clock itself.
struct AppleClock: NSViewRepresentable {
    static let available: Bool = {
        guard dlopen("/System/Library/PrivateFrameworks/LoginUIKit.framework/LoginUIKit", RTLD_NOW) != nil else { return false }
        return ["LUI2DateViewController", "LUI2BigTimeViewController"].allSatisfy { NSClassFromString($0) is NSViewController.Type }
    }()

    func makeNSView(context: Context) -> ClockView { ClockView() }
    func updateNSView(_ v: ClockView, context: Context) {}

    final class ClockView: NSView {
        private var parts: [NSViewController] = []
        private var top: NSLayoutConstraint?

        override init(frame: NSRect) {
            super.init(frame: frame)
            guard AppleClock.available,
                  let date = Self.part("LUI2DateViewController"), let time = Self.part("LUI2BigTimeViewController") else { return }
            parts = [date, time]
            for v in [date.view, time.view] {
                v.translatesAutoresizingMaskIntoConstraints = false
                addSubview(v)
                v.centerXAnchor.constraint(equalTo: centerXAnchor).isActive = true
            }
            // The lock screen's own rule, on the same views it uses: the date starts 9% down the
            // screen, and the time's baseline is 4.3 times the date's font size under the date's.
            top = date.view.firstBaselineAnchor.constraint(equalTo: topAnchor)
            top?.isActive = true
            let dateView = Self.view(date, "dateView") ?? date.view, timeView = Self.view(time, "timeView") ?? time.view
            let size = (Self.view(date, "dateTextField") as? NSTextField)?.font?.pointSize ?? 26.8
            timeView.firstBaselineAnchor.constraint(equalTo: dateView.firstBaselineAnchor, constant: size * 4.3).isActive = true
        }
        required init?(coder: NSCoder) { fatalError() }

        override func updateConstraints() { top?.constant = bounds.height * 0.09; super.updateConstraints() }
        override func setFrameSize(_ s: NSSize) { super.setFrameSize(s); needsUpdateConstraints = true }
        override func hitTest(_ p: NSPoint) -> NSView? { nil }

        private static func part(_ name: String) -> NSViewController? {
            guard let c = NSClassFromString(name) as? NSViewController.Type else { return nil }
            let vc = c.init()
            if let s = settings(), vc.responds(to: Selector(("setClockSettings:"))) { vc.setValue(s, forKey: "clockSettings") }
            return vc
        }

        private static func view(_ vc: NSViewController, _ key: String) -> NSView? {
            _ = vc.view   // the parts exist once the view has loaded
            return vc.responds(to: Selector((key))) ? vc.value(forKey: key) as? NSView : nil
        }

        /// This user's clock style, kept by macOS per account ID.
        private static func settings() -> NSObject? {
            typealias ToUUID = @convention(c) (uid_t, UnsafeMutablePointer<UInt8>) -> Int32
            guard let f = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "mbr_uid_to_uuid") else { return nil }
            var id = [UInt8](repeating: 0, count: 16)
            guard unsafeBitCast(f, to: ToUUID.self)(getuid(), &id) == 0 else { return nil }
            let guid = NSUUID(uuidBytes: id).uuidString
            let shared = Selector(("sharedClockSettingsManager")), forUser = Selector(("clockSettingsForUserWithGUID:"))
            guard let c = NSClassFromString("LUIClockSettingsManager") as? NSObject.Type, c.responds(to: shared),
                  let m = c.perform(shared)?.takeUnretainedValue() as? NSObject, m.responds(to: forUser) else { return nil }
            return m.perform(forUser, with: guid)?.takeUnretainedValue() as? NSObject
        }
    }
}

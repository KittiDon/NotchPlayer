import AppKit
import MediaCoreUI
import SwiftUI

/// The moving background of Apple Music's own full-screen player, made from the album cover. It comes
/// from MediaCoreUI, the private system framework Music uses, with the same settings: the colours fold
/// and drift slowly, bright covers are toned down, and a new cover fades in over the old one.
/// The framework is linked weakly, so on a macOS without this view the app still runs and
/// `FlowingArt` stands in.
struct AppleBackdrop: View {
    static let available: Bool = {
        guard #available(macOS 26, *),
              let h = dlopen("/System/Library/PrivateFrameworks/MediaCoreUI.framework/MediaCoreUI", RTLD_NOW) else { return false }
        // Everything the calls below need, by its full Swift name.
        let needed: [String] = ["$s11MediaCoreUI12BackdropViewV5imageACSo7NSImageCSg_tcfC", "$s11MediaCoreUI12BackdropViewVMa",
                                "$s11MediaCoreUI12BackdropViewV05SwiftC00E0AAMc", "$s7SwiftUI4ViewP09MediaCoreB0E16backdropIsPausedyQrSbF",
                                "$s7SwiftUI4ViewP09MediaCoreB0E16backdropIsPausedyQrSbFQOMQ"]
        return needed.allSatisfy { dlsym(h, $0) != nil }
    }()

    let cover: NSImage?
    /// With Reduce Motion on it holds still, but only once it has drawn the cover: paused from the
    /// start, it never draws anything.
    @StateObject private var hold = Box(false)

    var body: some View {
        if #available(macOS 26, *), Self.available {
            BackdropView(image: cover)
                .backdropIsPaused(hold.value)
                .task(id: cover.map(ObjectIdentifier.init)) {
                    hold.value = false
                    guard NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
                    try? await Task.sleep(for: .seconds(1.5))
                    if !Task.isCancelled { hold.value = true }
                }
        }
    }
}

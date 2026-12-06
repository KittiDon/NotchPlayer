import SwiftUI
import AppKit
import ObjectiveC

/// How the native glass is tuned. `variant` follows Apple's private
/// DesignLibrary.GlassMaterialProvider.Variant order (read from this Mac's DesignLibrary):
/// 0 regular, 1 clear, 2 dock, 3 appIcons, 4 widgets, 5 text, 6 avplayer, 7 facetime,
/// 8 controlCenter, 9 notificationCenter, 10 monogram, 11 bubbles, 12 identity …
/// Tuning these NSGlassEffectView knobs (`_variant`, `_contentLensing`, `_scrimState`,
/// `_subduedState`, `_adaptiveAppearance`) is where the glass gets its depth.
struct GlassConfig: Equatable {
    // Defaults are the user's pick from the glass lab (2026-12-05): Dock glass, edge lensing
    // on, adaptive tone 1 (dims over bright content).
    var variant = 2
    var lensing = 1
    var scrim = 0
    var subdued = 0
    var adaptive = 1
    var clearStyle = true

    static let variantNames: [(Int, String)] = [
        (2, "Dock"), (8, "Control Center"), (9, "Notification Center"), (1, "Clear"),
        (0, "Regular"), (6, "Video player"),
    ]

    static var saved: GlassConfig {
        var c = GlassConfig()
        let d = UserDefaults.standard
        if d.object(forKey: "glassVariant") != nil { c.variant = d.integer(forKey: "glassVariant") }
        if d.object(forKey: "glassLensing") != nil { c.lensing = d.integer(forKey: "glassLensing") }
        if d.object(forKey: "glassTone") != nil { c.adaptive = d.integer(forKey: "glassTone") }
        return c
    }
    func save() {
        UserDefaults.standard.set(variant, forKey: "glassVariant")
        UserDefaults.standard.set(lensing, forKey: "glassLensing")
        UserDefaults.standard.set(adaptive, forKey: "glassTone")
    }
}

/// Sets Apple's private NSGlassEffectView properties when this macOS has them;
/// on a system without one, that knob is skipped and the public glass is used as is.
enum GlassKnob {
    static func set(_ v: NSView, _ key: String, _ value: Int) {
        let setter = NSSelectorFromString("set\(key):")
        guard v.responds(to: setter), v.responds(to: NSSelectorFromString(key)) else { return }
        if (v.value(forKey: key) as? Int) != value { v.setValue(value, forKey: key) }
    }
    /// `-_setPath:` gives the glass an arbitrary outline (the notch, flares included).
    static func setPath(_ v: NSView, _ path: CGPath) -> Bool {
        let sel = NSSelectorFromString("_setPath:")
        guard let m = class_getInstanceMethod(type(of: v), sel) else { return false }
        typealias F = @convention(c) (AnyObject, Selector, CGPath) -> Void
        unsafeBitCast(method_getImplementation(m), to: F.self)(v, sel, path)
        return true
    }
}

/// AppKit Liquid Glass (NSGlassEffectView) in any SwiftUI shape, with the private tuning applied.
@available(macOS 26.0, *)
struct NativeGlass<S: Shape>: NSViewRepresentable {
    let shape: S
    let size: CGSize
    var config: GlassConfig

    func makeNSView(context: Context) -> NSGlassEffectView {
        let v = NSGlassEffectView(frame: CGRect(origin: .zero, size: size))
        v.cornerRadius = 0
        return v
    }

    func updateNSView(_ v: NSGlassEffectView, context: Context) {
        let style: NSGlassEffectView.Style = config.clearStyle ? .clear : .regular
        if v.style != style { v.style = style }
        GlassKnob.set(v, "_variant", config.variant)
        GlassKnob.set(v, "_contentLensing", config.lensing)
        GlassKnob.set(v, "_scrimState", config.scrim)
        GlassKnob.set(v, "_subduedState", config.subdued)
        GlassKnob.set(v, "_adaptiveAppearance", config.adaptive)
        var path = shape.path(in: CGRect(origin: .zero, size: size)).cgPath
        if !v.isFlipped {
            var t = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: size.height)
            path = path.copy(using: &t) ?? path
        }
        if !GlassKnob.setPath(v, path) {
            v.cornerRadius = min(size.width, size.height) / 2
        }
    }
}

/// Apple Liquid Glass (macOS 26+) in any shape, falling back to a behind-window blur.
/// In snapshot renders (ImageRenderer can't draw glass) a flat stand-in colour is used.
struct GlassLayer<S: Shape>: View {
    let shape: S
    var clear = false
    var tint: Color? = nil
    var snapshot = false
    var standIn: Color = Color(red: 0.36, green: 0.36, blue: 0.46)
    /// When set, the native AppKit glass with Apple's private tuning is used.
    var native: GlassConfig? = nil

    var body: some View {
        if snapshot {
            shape.fill(standIn)
        } else if #available(macOS 26.0, *) {
            if let native {
                GeometryReader { geo in
                    NativeGlass(shape: shape, size: geo.size, config: native)
                }
            } else {
                Color.clear.glassEffect((clear ? Glass.clear : Glass.regular).tint(tint), in: shape)
            }
        } else {
            BackdropBlur().clipShape(shape)
        }
    }
}

// MARK: - Glass lab (debug): `NotchPlayer --glass-lab`

/// Opens a window of glass tiles (one per variant and lensing setting), each with the
/// notch's black-to-glass gradient, so they can be compared by eye.
enum GlassLab {
    static var window: NSWindow?

    static func open() {
        guard #available(macOS 26.0, *) else { return }
        // Columns: (scrim, subdued, adaptive). Rows: Control Center and Dock glass, lensing on.
        let combos = [(0, 0, 0), (1, 0, 0), (0, 1, 0), (1, 1, 0), (0, 0, 1), (0, 0, 2)]
        let rows = [8, 2]
        let tileW: CGFloat = 220, tileH: CGFloat = 150, gap: CGFloat = 14
        let size = CGSize(width: CGFloat(combos.count) * (tileW + gap) + gap,
                          height: CGFloat(rows.count) * (tileH + gap) + gap)
        let root = VStack(spacing: gap) {
            ForEach(rows, id: \.self) { v in
                HStack(spacing: gap) {
                    ForEach(0..<combos.count, id: \.self) { i in
                        let c = combos[i]
                        LabTile(config: GlassConfig(variant: v, lensing: 1, scrim: c.0, subdued: c.1, adaptive: c.2),
                                w: tileW, h: tileH)
                    }
                }
            }
        }
        .padding(gap)
        .background(CommandLine.arguments.contains("--lab-flat") ? Color(red: 95/255, green: 123/255, blue: 128/255) : .clear)
        .preferredColorScheme(.dark)

        let w = NotchPanel(contentRect: CGRect(origin: .zero, size: size),
                           styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        w.isOpaque = false
        w.backgroundColor = .clear
        w.hasShadow = false
        w.level = .floating
        w.contentView = NSHostingView(rootView: root)
        if let s = NSScreen.main {
            w.setFrameOrigin(CGPoint(x: s.frame.midX - size.width / 2, y: s.frame.maxY - 60 - size.height))
        }
        w.orderFrontRegardless()
        window = w
    }
}

@available(macOS 26.0, *)
private struct LabTile: View {
    let config: GlassConfig
    let w: CGFloat, h: CGFloat
    var body: some View {
        let shape = UnevenRoundedRectangle(bottomLeadingRadius: 25, bottomTrailingRadius: 25)
        ZStack(alignment: .top) {
            GlassLayer(shape: shape, native: config)
            if !CommandLine.arguments.contains("--lab-flat") { LinearGradient(stops: [
                .init(color: .black, location: 0), .init(color: .black, location: 0.3),
                .init(color: .black.opacity(0.6), location: 0.55),
                .init(color: .black.opacity(0.22), location: 0.8),
                .init(color: .black.opacity(0.06), location: 1),
            ], startPoint: .top, endPoint: .bottom)
            .clipShape(shape) }
            Text("v\(config.variant) scrim \(config.scrim) sub \(config.subdued) ad \(config.adaptive)")
                .font(.system(size: 13, weight: .bold)).foregroundStyle(.white).padding(.top, 12)
        }
        .frame(width: w, height: h)
    }
}

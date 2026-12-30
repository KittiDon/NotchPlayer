import SwiftUI

/// The pill's contents while Claude Code works: its mascot and a flickering star on the left,
/// tokens (then a tick and the time taken) on the right. Hovering swaps the mascot for a word.
struct ClaudePill: View {
    static let orange = Color(red: 0.85, green: 0.45, blue: 0.32)
    static let green = Color(red: 0.42, green: 0.84, blue: 0.50)
    static let amber = Color(red: 0.98, green: 0.76, blue: 0.32)

    let status: ClaudeActivity.Status
    let hover: Bool
    /// The pointer is over the word: a click opens Claude instead of the player.
    let overLabel: Bool
    var still = false

    var body: some View {
        HStack(spacing: 0) {
            ZStack(alignment: .leading) {
                if hover {
                    HStack(spacing: 4) {
                        Text(overLabel ? "Open" : word)
                        if overLabel { Image(systemName: "arrow.up.right").font(.system(size: 9, weight: .bold)) }
                    }
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(status.phase == .waiting && !overLabel ? Self.amber : .white)
                    .id(overLabel)
                    .transition(.morph)
                } else {
                    HStack(spacing: 3) {
                        Mascot()
                        Star(on: status.phase == .working && !still, color: status.phase == .waiting ? Self.amber : Self.orange,
                             dim: status.phase == .done)
                    }
                    .transition(.morph)
                }
            }
            Spacer(minLength: 0)
            right
        }
        .padding(.leading, hover ? 12 : 9.5)
        .padding(.trailing, hover ? 13 : 11.5)
        .lineLimit(1)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var word: String {
        switch status.phase {
        case .waiting: return "Needs you"
        case .done: return "Done"
        default: return status.working > 1 ? "\(status.working) working" : "Working"
        }
    }

    @ViewBuilder private var right: some View {
        let font = Font.system(size: hover ? 13 : 12.5, weight: .medium, design: .monospaced)
        ZStack(alignment: .trailing) {
            switch status.phase {
            case .done:
                HStack(spacing: hover ? 5 : 4.5) {
                    Image(systemName: "checkmark").font(.system(size: 10.5, weight: .bold))
                    Text(Self.time(status.took, full: hover)).font(font)
                }
                .foregroundStyle(Self.green)
                .transition(.morph)
            case .waiting:
                Image(systemName: "ellipsis.bubble.fill").font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Self.amber).transition(.morph)
            default:
                TokenCount(count: ClaudeActivity.shared.count, size: hover ? 13 : 12.5, fixed: still ? status.tokens : nil)
            }
        }
    }

    /// 23s · 4m · 1h, or with the smaller unit too when there's room.
    static func time(_ t: TimeInterval, full: Bool) -> String {
        let s = max(1, Int(t.rounded()))
        if s < 60 { return "\(s)s" }
        if s < 3600 { return full && s % 60 > 0 ? "\(s / 60)m \(s % 60)s" : "\(s / 60)m" }
        return full && s / 60 % 60 > 0 ? "\(s / 3600)h \(s / 60 % 60)m" : "\(s / 3600)h"
    }
}

// The count and the star change many times a second for as long as Claude works. Inside SwiftUI each
// change would lay out the whole notch again, so both are drawn by Core Animation on their own.

/// The tokens Claude has written this turn, counting up while it writes.
private struct TokenCount: View {
    @ObservedObject var count: LiveCount
    let size: CGFloat
    let fixed: Int?

    var body: some View {
        if let fixed {
            Text(AttributedString(Self.text(fixed, size: size)))
        } else if count.any {
            Digits(count: count, running: count.running, size: size).frame(width: 66, height: 16).transition(.morph)
        }
    }

    /// 842 · 12,431 · 1.243M. Every digit shows, so it visibly moves; the comma is pulled in because a
    /// monospaced one takes a whole digit's room.
    static func text(_ n: Int, size: CGFloat) -> NSAttributedString {
        let look: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedSystemFont(ofSize: size, weight: .medium),
                                                   .foregroundColor: NSColor(white: 1, alpha: 0.62)]
        if n >= 1_000_000 { return NSAttributedString(string: String(format: "%.3fM", Double(n) / 1_000_000), attributes: look) }
        guard n >= 1000 else { return NSAttributedString(string: "\(n)", attributes: look) }
        let head = "\(n / 1000)"
        let s = NSMutableAttributedString(string: head + "," + String(format: "%03d", n % 1000), attributes: look)
        s.addAttribute(.kern, value: -1, range: NSRange(location: head.count - 1, length: 1))
        s.addAttribute(.kern, value: -2.5, range: NSRange(location: head.count, length: 1))
        return s
    }

    private struct Digits: NSViewRepresentable {
        let count: LiveCount
        let running: Bool
        let size: CGFloat
        func makeNSView(context: Context) -> DigitsView { DigitsView(count) }
        func updateNSView(_ v: DigitsView, context: Context) { v.size = size; v.running = running }
        func sizeThatFits(_ p: ProposedViewSize, nsView: DigitsView, context: Context) -> CGSize? { p.replacingUnspecifiedDimensions() }
    }

    private final class DigitsView: NSView {
        private let count: LiveCount
        private var timer: Timer?
        private var shown = -1
        var size: CGFloat = 12.5 { didSet { if size != oldValue { needsDisplay = true } } }
        var running = false { didSet { if running != oldValue { run() } } }

        init(_ count: LiveCount) {
            self.count = count
            super.init(frame: .zero)
            wantsLayer = true
            layerContentsRedrawPolicy = .onSetNeedsDisplay
        }
        required init?(coder: NSCoder) { fatalError() }
        override func hitTest(_ p: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); run() }

        private func run() {
            timer?.invalidate()
            timer = nil
            update()
            guard running, window != nil else { return }
            let t = Timer(timeInterval: 1 / 20, repeats: true) { [weak self] _ in self?.update() }
            t.tolerance = 0.01
            RunLoop.main.add(t, forMode: .common)
            timer = t
        }

        private func update() {
            let n = count.value()
            if n != shown { shown = n; needsDisplay = true }
        }

        override func draw(_ dirty: NSRect) {
            let s = TokenCount.text(max(0, shown), size: size), b = s.size()
            s.draw(at: CGPoint(x: bounds.width - b.width, y: (bounds.height - b.height) / 2))
        }
    }
}

/// The star beside the mascot, flickering through sizes while Claude works.
private struct Star: View {
    let on: Bool
    let color: Color
    let dim: Bool
    private static let size = CGSize(width: 11, height: 14)
    // The text variant: some of these are drawn as emoji otherwise.
    private static let glyphs = ["·", "✢", "✳", "✶", "✻", "✽", "✻", "✶", "✳", "✢"].map { $0 + "\u{FE0E}" }

    var body: some View {
        Group {
            if on { Flicker(color: NSColor(color)) } else {
                Text(Self.glyphs[4]).font(.system(size: 12, weight: .medium)).foregroundStyle(color.opacity(dim ? 0.55 : 1))
            }
        }
        .frame(width: Self.size.width, height: Self.size.height)
    }

    /// One endless animation through pictures of the glyphs. macOS plays it; the app does nothing.
    private struct Flicker: NSViewRepresentable {
        let color: NSColor
        func makeNSView(context: Context) -> FlickerView { FlickerView(color) }
        func updateNSView(_ v: FlickerView, context: Context) {}
        func sizeThatFits(_ p: ProposedViewSize, nsView: FlickerView, context: Context) -> CGSize? { Star.size }
    }

    private final class FlickerView: NSView {
        private let color: NSColor
        init(_ color: NSColor) {
            self.color = color
            super.init(frame: CGRect(origin: .zero, size: Star.size))
            wantsLayer = true
        }
        required init?(coder: NSCoder) { fatalError() }
        override func hitTest(_ p: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window, let layer else { return }
            let frames = Star.glyphs.compactMap { picture($0, scale: window.backingScaleFactor) }
            layer.contentsScale = window.backingScaleFactor
            layer.contentsGravity = .center
            layer.contents = frames.first
            let a = CAKeyframeAnimation(keyPath: "contents")
            a.values = frames
            a.calculationMode = .discrete
            a.duration = 0.13 * Double(frames.count)
            a.repeatCount = .infinity
            a.isRemovedOnCompletion = false
            layer.add(a, forKey: "flicker")
        }

        private func picture(_ glyph: String, scale: CGFloat) -> CGImage? {
            let s = NSAttributedString(string: glyph, attributes: [.font: NSFont.systemFont(ofSize: 12, weight: .medium), .foregroundColor: color])
            guard let c = CGContext(data: nil, width: Int(Star.size.width * scale), height: Int(Star.size.height * scale), bitsPerComponent: 8,
                                    bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
            c.scaleBy(x: scale, y: scale)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: c, flipped: false)
            let b = s.size()
            s.draw(at: CGPoint(x: (Star.size.width - b.width) / 2, y: (Star.size.height - b.height) / 2))
            NSGraphicsContext.restoreGraphicsState()
            return c.makeImage()
        }
    }
}

/// Claude Code's mascot, in the proportions its terminal draws it with. It stands still while the
/// star flickers. Everything lands on whole pixels of a Retina display, so the edges stay sharp.
struct Mascot: View {
    /// In half points, on a 40 × 25 grid.
    private static let body = [CGRect(x: 5, y: 0, width: 30, height: 20), CGRect(x: 0, y: 10, width: 40, height: 5)]
        + [7, 12, 25, 30].map { CGRect(x: $0, y: 20, width: 3, height: 5) }
    private static let eyes = [10, 27].map { CGRect(x: $0, y: 5, width: 3, height: 5) }

    var body: some View {
        Canvas { g, _ in
            var shape = Path()
            for r in Self.body { shape.addRect(r) }
            var holes = Path()
            for r in Self.eyes { holes.addRect(r) }
            g.scaleBy(x: 0.5, y: 0.5)
            g.fill(shape, with: .color(ClaudePill.orange), style: FillStyle(antialiased: false))
            g.fill(holes, with: .color(.black), style: FillStyle(antialiased: false))
        }
        .frame(width: 20, height: 12.5)
    }
}

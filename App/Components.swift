import AppKit
import SwiftUI

// Shared building blocks used by the notch and the lock-screen player.

/// Tiny observable box (stands in for @State, whose macro plugin needs full Xcode).
final class Box<T>: ObservableObject {
    @Published var value: T
    init(_ v: T) { value = v }
}

@inline(__always) func lerp(_ a: CGFloat, _ b: CGFloat, _ t: CGFloat) -> CGFloat { a + (b - a) * t }
@inline(__always) func clamp01(_ x: CGFloat) -> CGFloat { min(max(x, 0), 1) }
func lerpRect(_ a: CGRect, _ b: CGRect, _ t: CGFloat) -> CGRect {
    CGRect(x: lerp(a.minX, b.minX, t), y: lerp(a.minY, b.minY, t), width: lerp(a.width, b.width, t), height: lerp(a.height, b.height, t))
}

/// Behind-window blur (fallback for Liquid Glass on macOS < 26).
struct BackdropBlur: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = .hudWindow
        v.blendingMode = .behindWindow
        v.state = .active
        v.appearance = NSAppearance(named: .darkAqua)
        return v
    }
    func updateNSView(_ v: NSVisualEffectView, context: Context) {}
}

/// Blur + scale + fade, used whenever content is swapped (track changes, panels).
struct MorphFx: ViewModifier {
    var amount: CGFloat
    func body(content: Content) -> some View {
        content.blur(radius: 8 * amount).scaleEffect(1 - 0.08 * amount).opacity(1 - amount)
    }
}
extension AnyTransition {
    static var morph: AnyTransition { .modifier(active: MorphFx(amount: 1), identity: MorphFx(amount: 0)) }
}

/// Cross-morphs old → new content whenever `key` changes (old and new overlap in place).
struct MorphSwap<Content: View>: View {
    let key: Int
    var alignment: Alignment = .leading
    @ViewBuilder let content: () -> Content
    var body: some View {
        ZStack(alignment: alignment) { content().id(key).transition(.morph) }
    }
}

struct ArtworkView: View {
    let image: NSImage?
    let corner: CGFloat
    var body: some View {
        Color.white.opacity(0.12)
            .overlay {
                if let image {
                    Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
                } else {
                    Image(systemName: "music.note").foregroundStyle(.white.opacity(0.6))
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
    }
}

/// Waveform bars. Driven by the live spectrum of Apple Music's audio when available
/// (bass in the middle, highs toward the edges); otherwise a gentle synthetic motion.
/// Bar width and gap scale with the frame (6 bars, 1.7 pt wide, 3 pt pitch in 17 pt);
/// a silent bar is a dot.
struct Waveform: View {
    var playing: Bool
    var color: Color
    var bars = 6
    var idleMotion = false

    /// Band for each bar: the two centre bars get the lows, then alternating outwards to the highs.
    private func band(_ i: Int) -> Int {
        let centre = Double(bars - 1) / 2
        let order = (0..<bars).sorted { (abs(Double($0) - centre), $0) < (abs(Double($1) - centre), $1) }
        let rank = order.firstIndex(of: i) ?? 0
        return Int((Double(rank) / Double(max(1, bars - 1)) * Double(AudioLevels.bandCount - 1)).rounded())
    }

    var body: some View {
        GeometryReader { g in
            let n = CGFloat(bars)
            let bw = g.size.width / (n + (n - 1) * 0.76)
            TimelineView(.animation(minimumInterval: playing ? 1 / 60 : 1 / 30, paused: !playing && !idleMotion)) { ctx in
                let t = ctx.date.timeIntervalSinceReferenceDate
                let levels = AudioLevels.shared
                HStack(alignment: .center, spacing: bw * 0.76) {
                    ForEach(0..<bars, id: \.self) { i in
                        let h: Double = {
                            guard playing else {
                                // Paused: a slow, low ripple so the pill still feels alive.
                                guard idleMotion else { return 0 }
                                return 0.16 + 0.14 * (0.5 + 0.5 * sin(t * 3.2 - Double(i) * 0.9))
                            }
                            if levels.isLive { return Double(levels.bands[band(i)]) }
                            let center = 1 - abs(Double(i) - Double(bars - 1) / 2) / (Double(bars) / 2)
                            let wobble = abs(sin(t * (4.1 + Double(i % 4) * 1.3) + Double(i) * 0.9))
                            return 0.1 + 0.9 * (0.35 * center + 0.65 * wobble * (0.4 + 0.6 * center))
                        }()
                        Capsule().fill(color)
                            .frame(width: bw, height: max(bw, g.size.height * CGFloat(h)))
                    }
                }
                .frame(width: g.size.width, height: g.size.height)
            }
        }
    }
}

struct ProgressBar: View {
    @EnvironmentObject var media: MediaModel
    var fill: Color = .white.opacity(0.72)
    var track: Color = .white.opacity(0.2)
    var showRemaining = true
    var fontSize: CGFloat = 11
    var barHeight: CGFloat = 5.5
    var spacing: CGFloat = 9
    /// Fixed label columns (leading label + gap, gap + trailing label); nil = sized to fit.
    var labelWidths: (CGFloat, CGFloat)? = nil
    var labelColor: Color = .white.opacity(0.7)
    var labelWeight: Font.Weight = .regular
    @StateObject private var drag = Box<Double?>(nil)
    private var dragValue: Double? { get { drag.value } nonmutating set { drag.value = newValue } }
    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30, paused: !media.isPlaying)) { ctx in
            let e = dragValue ?? media.currentElapsed(at: ctx.date)
            let frac = media.duration > 0 ? min(1, e / media.duration) : 0
            let right = showRemaining ? "-" + formatTime(max(0, media.duration - e)) : formatTime(media.duration)
            HStack(spacing: labelWidths == nil ? spacing : 0) {
                Text(formatTime(e))
                    .frame(width: labelWidths?.0, alignment: .leading)
                    .frame(minWidth: labelWidths == nil ? 22 : nil, alignment: .leading)
                GeometryReader { g in
                    ZStack(alignment: .leading) {
                        Capsule().fill(track)
                        Capsule().fill(dragValue == nil ? fill : .white).frame(width: max(0, g.size.width * frac))
                    }
                    .frame(height: dragValue == nil ? barHeight : barHeight + 2)
                    .frame(maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 0)
                        .onChanged { v in dragValue = max(0, min(1, v.location.x / g.size.width)) * media.duration }
                        .onEnded { _ in if let d = dragValue { media.send("seek", value: d) }; dragValue = nil })
                }
                .frame(height: 14)
                Text(right)
                    .frame(width: labelWidths?.1, alignment: .trailing)
                    .frame(minWidth: labelWidths == nil ? 22 : nil, alignment: .trailing)
            }
            .font(.system(size: fontSize, weight: labelWeight).monospacedDigit())
            .foregroundStyle(labelColor)
            .lineLimit(1)
        }
        .animation(.easeOut(duration: 0.15), value: dragValue == nil)
    }
}

/// Icon button; a soft circle appears behind it on hover.
struct ControlButton: View {
    let symbol: String
    var size: CGFloat = 18
    var color: Color = .white
    var hoverCircle: CGFloat? = nil
    var weight: Font.Weight = .semibold
    let action: () -> Void
    @StateObject private var hoverBox = Box(false)
    private var hover: Bool { get { hoverBox.value } nonmutating set { hoverBox.value = newValue } }
    var body: some View {
        let d = hoverCircle ?? size * 1.9
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size, weight: weight))
                .contentTransition(.symbolEffect(.replace))
                .foregroundStyle(color)
                .frame(width: d, height: d)
                .background(Circle().fill(Color.white.opacity(hover ? 0.12 : 0)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .animation(.easeOut(duration: 0.15), value: hover)
    }
}

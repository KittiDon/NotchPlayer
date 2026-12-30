import AppKit
import SwiftUI

// The lyrics' motion. Every line is its own layer: when the song moves on, the lines glide up one after
// another on springs, the current one sharp and full size, the rest smaller, dimmer and softer with
// distance. Words fill from left to right as they're sung and rise a little; long held words swell and
// glow letter by letter. All of it is handed to Core Animation ahead of time, so the app itself
// does next to nothing while it plays.

struct LyricsStage: NSViewRepresentable {
    let lines: [LyricLine]
    let s: CGFloat
    /// Room around the text for the hover highlight and the glow.
    static func inset(_ s: CGFloat) -> CGFloat { (18 * s).rounded() }
    @EnvironmentObject var media: MediaModel

    func makeNSView(context: Context) -> LyricsStageView { LyricsStageView() }
    func updateNSView(_ v: LyricsStageView, context: Context) {
        let m = media
        v.clock = { m.currentElapsed() }
        v.seek = { m.send("seek", value: $0) }
        v.playing = m.isPlaying
        v.show(lines, s: s)
    }
    static func dismantleNSView(_ v: LyricsStageView, coordinator: ()) { v.stop() }
}

/// A piece of a line that lights up on its own: a word, one letter of a held word, or a whole row of
/// a line without word times.
private final class Piece {
    let glyphs: NSRange, rect: CGRect
    let start: Double, end: Double
    let held: Bool, rtl: Bool
    let box = CALayer()
    private let dim = CALayer()
    private var lit: CALayer?
    private var wipe: CAGradientLayer?
    /// The line's picture and this piece's part of it.
    private var picture: IOSurface?, part = CGRect.zero

    init(glyphs: NSRange, rect: CGRect, start: Double, end: Double, held: Bool, rtl: Bool) {
        self.glyphs = glyphs; self.rect = rect; self.start = start; self.end = end; self.held = held; self.rtl = rtl
        box.frame = rect
        box.addSublayer(dim)
        dim.frame = box.bounds
    }

    func load(_ image: IOSurface?, part: CGRect, scale: CGFloat) {
        picture = image; self.part = part
        dim.contents = image; dim.contentsRect = part; dim.contentsScale = scale
    }
    func unload() { unlight(animated: false); picture = nil; dim.contents = nil }

    func setBase(_ alpha: Float, over seconds: Double) {
        guard dim.opacity != alpha else { return }
        if seconds > 0 {
            let a = CABasicAnimation(keyPath: "opacity")
            a.fromValue = dim.presentation()?.opacity ?? dim.opacity
            a.duration = seconds
            dim.add(a, forKey: "base")
        }
        dim.opacity = alpha
    }

    /// Lays the bright copy over the dim one, uncovered from the word's start to its end. `t` is where
    /// the song is; while it plays the rest is scheduled, while it's paused it stays as far as it got.
    func light(at t: Double, playing: Bool, s: CGFloat, still: Bool) {
        let w = rect.width, soft = min(26 * s, w), off = w + soft
        if lit == nil {
            let l = CALayer(), g = CAGradientLayer()
            l.frame = box.bounds
            l.contents = picture; l.contentsRect = part; l.contentsScale = dim.contentsScale
            g.frame = CGRect(x: 0, y: -20 * s, width: 2 * w + soft, height: rect.height + 40 * s)
            g.startPoint = CGPoint(x: rtl ? 1 : 0, y: 0.5); g.endPoint = CGPoint(x: rtl ? 0 : 1, y: 0.5)
            g.colors = [CGColor.white, CGColor.white, CGColor.clear]
            g.locations = [0, NSNumber(value: w / (2 * w + soft)), NSNumber(value: off / (2 * w + soft))]
            g.anchorPoint = CGPoint(x: 0, y: 0.5)
            l.mask = g
            box.addSublayer(l)
            lit = l; wipe = g
        }
        guard let lit, let wipe else { return }
        for l in [lit, wipe, box] { l.removeAllAnimations() }
        lit.opacity = 1
        let long = max(0.14, end - start), lift = -1.8 * s
        let covered = rtl ? 0 : -off, open = rtl ? -off : 0
        let f = CGFloat(max(0, min(1, (t - start) / long)))
        guard playing else {
            wipe.position.x = covered + (open - covered) * f
            box.setValue(still ? 0 : lift * f, forKeyPath: "transform.translation.y")
            return
        }
        let begin = CACurrentMediaTime() + (start - t)
        wipe.position.x = open
        let a = CABasicAnimation(keyPath: "position.x")
        a.fromValue = covered; a.toValue = open
        a.beginTime = begin; a.duration = long; a.fillMode = .backwards
        wipe.add(a, forKey: "wipe")
        guard !still else { return }
        let up = CABasicAnimation(keyPath: "transform.translation.y")
        up.fromValue = 0; up.toValue = lift
        up.beginTime = begin; up.duration = max(0.45, min(1.1, long * 1.3)); up.fillMode = .backwards
        up.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.7, 0.2, 1)
        box.setValue(lift, forKeyPath: "transform.translation.y")
        box.add(up, forKey: "lift")
        guard held else { return }
        // A held note: the letter swells and glows as it's reached, then settles.
        let swell = CAKeyframeAnimation(keyPath: "transform.scale")
        swell.values = [1, 1.1, 1.03, 1]; swell.keyTimes = [0, 0.32, 0.72, 1]
        swell.timingFunctions = [.init(name: .easeOut), .init(name: .easeInEaseOut), .init(name: .easeInEaseOut)]
        swell.beginTime = begin - 0.05; swell.duration = max(0.9, min(1.8, long * 5)); swell.fillMode = .backwards
        box.add(swell, forKey: "swell")
        lit.shadowColor = .white; lit.shadowOffset = .zero; lit.shadowRadius = 7 * s
        let glow = CAKeyframeAnimation(keyPath: "shadowOpacity")
        glow.values = [0, 0.55, 0.3, 0]; glow.keyTimes = [0, 0.3, 0.7, 1]
        glow.beginTime = swell.beginTime; glow.duration = swell.duration * 1.15; glow.fillMode = .backwards
        lit.add(glow, forKey: "glow")
    }

    func unlight(animated: Bool) {
        guard let l = lit else { return }
        let y = (box.presentation() ?? box).value(forKeyPath: "transform.translation.y") as? CGFloat ?? 0
        box.removeAllAnimations()
        box.setValue(0, forKeyPath: "transform.translation.y")
        lit = nil; wipe = nil
        guard animated else { l.removeFromSuperlayer(); return }
        let down = CABasicAnimation(keyPath: "transform.translation.y")
        down.fromValue = y; down.duration = 0.55; down.timingFunction = .init(name: .easeInEaseOut)
        box.add(down, forKey: "lift")
        let a = CABasicAnimation(keyPath: "opacity")
        a.fromValue = l.presentation()?.opacity ?? 1; a.duration = 0.45
        l.opacity = 0
        l.add(a, forKey: "out")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { l.removeFromSuperlayer() }
    }
}

/// One line of the song, or the three dots of a break.
private final class Row {
    let line: LyricLine
    let layer = CALayer()
    let height: CGFloat
    private(set) var pieces: [Piece] = []
    /// Whether single words are timed, or only the line.
    let timed: Bool
    var loaded = false
    var y: CGFloat = 0
    private let layout = NSLayoutManager(), text = NSTextStorage()
    private var dots: [CALayer] = []
    private let dotsBox = CALayer()
    private let s: CGFloat

    init(_ line: LyricLine, width: CGFloat, s: CGFloat) {
        self.line = line; self.s = s
        timed = !line.words.isEmpty
        if line.isBreak {
            height = 26 * s
            layer.bounds = CGRect(x: 0, y: 0, width: width, height: height)
            dotsBox.frame = CGRect(x: 0, y: 0, width: 62 * s, height: height)
            layer.addSublayer(dotsBox)
            for i in 0..<3 {
                let d = CALayer()
                d.bounds = CGRect(x: 0, y: 0, width: 11 * s, height: 11 * s)
                d.position = CGPoint(x: (9 + 22 * CGFloat(i)) * s, y: height / 2)
                d.cornerRadius = 5.5 * s; d.backgroundColor = .white; d.opacity = 0.3
                dotsBox.addSublayer(d); dots.append(d)
            }
            dotsBox.opacity = 0
            layer.anchorPoint = CGPoint(x: 0, y: 0.5)
            return
        }
        let words = line.words.map(\.text)
        let string = timed ? words.joined() : line.text
        let rtl = string.unicodeScalars.contains { (0x590...0x8FF).contains($0.value) || (0xFB1D...0xFEFC).contains($0.value) }
        let para = NSMutableParagraphStyle()
        if rtl { para.baseWritingDirection = .rightToLeft; para.alignment = .right }
        text.setAttributedString(NSAttributedString(string: string, attributes: [
            .font: NSFont.systemFont(ofSize: 28.5 * s, weight: .bold), .foregroundColor: NSColor.white, .ligature: 0, .paragraphStyle: para]))
        let box = NSTextContainer(size: CGSize(width: width, height: .greatestFiniteMagnitude))
        box.lineFragmentPadding = 0
        layout.addTextContainer(box); text.addLayoutManager(layout)
        layout.ensureLayout(for: box)
        height = ceil(layout.usedRect(for: box).height)
        layer.bounds = CGRect(x: 0, y: 0, width: width, height: height)
        layer.anchorPoint = CGPoint(x: rtl ? 1 : 0, y: 0.5)

        func add(_ chars: NSRange, _ start: Double, _ end: Double, held: Bool = false) {
            let g = layout.glyphRange(forCharacterRange: chars, actualCharacterRange: nil)
            guard g.length > 0 else { return }
            let r = layout.boundingRect(forGlyphRange: g, in: box)
            guard r.width > 0.5 else { return }
            // Letters can reach outside their box, and the picture must land on whole pixels.
            let p = Piece(glyphs: g, rect: r.insetBy(dx: -3 * s, dy: -3 * s).integral, start: start, end: end, held: held, rtl: rtl)
            pieces.append(p); layer.addSublayer(p.box)
        }
        guard timed else {
            layout.enumerateLineFragments(forGlyphRange: layout.glyphRange(for: box)) { _, _, _, g, _ in
                add(self.layout.characterRange(forGlyphRange: g, actualGlyphRange: nil), line.start, line.end)
            }
            return
        }
        var at = 0
        for (i, w) in line.words.enumerated() {
            let n = (w.text as NSString).length
            let next = i + 1 < line.words.count ? line.words[i + 1].start : line.end
            let end = min(max(next, w.start + 0.1), w.start + 3.5)
            let core = w.text.trimmingCharacters(in: .whitespacesAndNewlines)
            // Only scripts whose letters stand alone can be taken apart.
            let plain = core.unicodeScalars.allSatisfy { $0.value < 0x530 || (0x3040...0x9FFF).contains($0.value) || (0xAC00...0xD7A3).contains($0.value) }
            if end - w.start >= 1, (2...12).contains(core.count), plain, !rtl {
                let lead = (w.text as NSString).range(of: core).location
                let each = (end - w.start) / Double(core.count)
                var c = at + max(0, lead), k = 0.0
                for ch in core {
                    let m = (String(ch) as NSString).length
                    add(NSRange(location: c, length: m), w.start + each * k, w.start + each * (k + 1), held: true)
                    c += m; k += 1
                }
            } else { add(NSRange(location: at, length: n), w.start, end) }
            at += n
        }
    }

    func load(scale: CGFloat) {
        guard !loaded else { return }
        loaded = true
        guard !pieces.isEmpty else { return }
        // All pieces go into one picture, side by side with a little air between, in memory the
        // graphics system reads directly: as separate images, copying them over took a whole frame.
        let air: CGFloat = 2, wide: CGFloat = 4096
        var at = CGPoint.zero, row: CGFloat = 0, full = CGSize.zero, spots: [CGRect] = []
        for p in pieces {
            let size = CGSize(width: p.rect.width * scale, height: p.rect.height * scale)
            if at.x > 0, at.x + size.width > wide { at = CGPoint(x: 0, y: at.y + row + air); row = 0 }
            spots.append(CGRect(origin: at, size: size))
            full = CGSize(width: max(full.width, at.x + size.width), height: max(full.height, at.y + size.height))
            at.x += size.width + air; row = max(row, size.height)
        }
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let picture = IOSurface(properties: [.width: Int(full.width.rounded(.up)), .height: Int(full.height.rounded(.up)),
                                                   .bytesPerElement: 4, .pixelFormat: 0x4247_5241 as UInt32]) else { return }   // BGRA
        if let tag = space.copyPropertyList() { IOSurfaceSetValue(picture, kIOSurfaceColorSpace, tag) }
        picture.lock(options: [], seed: nil)
        if let c = CGContext(data: picture.baseAddress, width: picture.width, height: picture.height, bitsPerComponent: 8,
                             bytesPerRow: picture.bytesPerRow, space: space,
                             bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) {
            let all = CGRect(x: 0, y: 0, width: picture.width, height: picture.height)
            c.clear(all)
            c.translateBy(x: 0, y: all.height); c.scaleBy(x: scale, y: -scale)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: c, flipped: true)
            for (p, r) in zip(pieces, spots) {
                c.saveGState()
                c.clip(to: CGRect(x: r.minX / scale, y: r.minY / scale, width: r.width / scale, height: r.height / scale))
                layout.drawGlyphs(forGlyphRange: p.glyphs, at: CGPoint(x: r.minX / scale - p.rect.minX, y: r.minY / scale - p.rect.minY))
                c.restoreGState()
            }
            NSGraphicsContext.restoreGraphicsState()
        }
        picture.unlock(options: [], seed: nil)
        let w = CGFloat(picture.width), h = CGFloat(picture.height)
        for (p, r) in zip(pieces, spots) {
            p.load(picture, part: CGRect(x: r.minX / w, y: r.minY / h, width: r.width / w, height: r.height / h), scale: scale)
        }
    }
    func unload() {
        guard loaded else { return }
        loaded = false
        pieces.forEach { $0.unload() }
    }

    // MARK: Dots

    func startDots(at t: Double, playing: Bool, still: Bool) {
        let now = CACurrentMediaTime(), third = max(0.1, (line.end - line.start - 0.4) / 3)
        for (i, d) in dots.enumerated() {
            d.removeAllAnimations()
            let from = line.start + third * Double(i)
            let f = Float(max(0, min(1, (t - from) / third)))
            d.opacity = playing ? 1 : 0.3 + 0.7 * f
            guard playing else { continue }
            let a = CABasicAnimation(keyPath: "opacity")
            a.fromValue = 0.3; a.toValue = 1; a.beginTime = now + from - t; a.duration = third; a.fillMode = .backwards
            d.add(a, forKey: "fill")
        }
        let wasHidden = dotsBox.opacity == 0
        dotsBox.removeAllAnimations()
        dotsBox.opacity = 1
        guard !still else { return }
        if wasHidden {
            let pop = CASpringAnimation(perceptualDuration: 0.5, bounce: 0.3)
            pop.keyPath = "transform.scale"; pop.fromValue = 0.2; pop.toValue = 1; pop.duration = pop.settlingDuration
            dotsBox.add(pop, forKey: "pop")
            let a = CABasicAnimation(keyPath: "opacity"); a.fromValue = 0; a.duration = 0.3
            dotsBox.add(a, forKey: "in")
        }
        guard playing else { return }
        // Breathing, on the layer around them so it adds to the pop.
        let breath = CABasicAnimation(keyPath: "sublayerTransform.scale")
        breath.fromValue = 0.94; breath.toValue = 1.1; breath.duration = 1.7
        breath.autoreverses = true; breath.repeatCount = .infinity
        breath.timingFunction = .init(name: .easeInEaseOut)
        dotsBox.add(breath, forKey: "breath")
        // Just before the singing starts they swell and vanish.
        let out = CAKeyframeAnimation(keyPath: "transform.scale")
        out.values = [1, 1.28, 0.1]; out.keyTimes = [0, 0.5, 1]
        out.timingFunctions = [.init(name: .easeOut), .init(name: .easeIn)]
        let gone = CAKeyframeAnimation(keyPath: "opacity")
        gone.values = [1, 1, 0]; gone.keyTimes = [0, 0.6, 1]
        for (a, k) in [(out, "leave"), (gone, "leave2")] {
            a.beginTime = now + line.end - 0.95 - t; a.duration = 0.65
            a.fillMode = .forwards; a.isRemovedOnCompletion = false
            dotsBox.add(a, forKey: k)
        }
    }

    func stopDots() {
        guard dotsBox.opacity != 0 else { return }
        let o = dotsBox.presentation()?.opacity ?? 0
        dotsBox.removeAllAnimations(); dots.forEach { $0.removeAllAnimations() }
        dotsBox.opacity = 0
        let a = CABasicAnimation(keyPath: "opacity"); a.fromValue = o; a.duration = 0.25
        dotsBox.add(a, forKey: "out")
    }
}

final class LyricsStageView: NSView {
    var clock: () -> Double = { 0 }
    var seek: (Double) -> Void = { _ in }
    var playing = false { didSet { if playing != oldValue { sync() } } }

    /// What's on screen, and what was asked for: the lines are made in the background, so for a
    /// moment these differ.
    private var lines: [LyricLine] = [], s: CGFloat = 1
    private var wanted: [LyricLine] = [], wantedS: CGFloat = 1
    private var built = CGSize.zero, order = 0
    private var rows: [Row] = []
    private static let maker = DispatchQueue(label: "notchplayer.lyrics", qos: .userInteractive)
    private let stage = CALayer(), edge = CAGradientLayer(), highlight = CALayer()
    private var active: Int?
    /// The line the others are arranged around: the active one, except while you scroll.
    private var centre = 0
    private var offset = 0.0
    private var timer: Timer?
    private var scrolling = false, back: DispatchWorkItem?
    private var still: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        // Measured from the top, like the text.
        stage.isGeometryFlipped = true
        stage.anchorPoint = .zero
        layer?.addSublayer(stage)
        highlight.backgroundColor = CGColor(gray: 1, alpha: 0.12); highlight.opacity = 0
        edge.colors = [CGColor.clear, CGColor.white, CGColor.white, CGColor.clear]
        edge.locations = [0, 0.12, 0.76, 1]
        edge.startPoint = CGPoint(x: 0.5, y: 1); edge.endPoint = CGPoint(x: 0.5, y: 0)
        layer?.mask = edge
        setAccessibilityElement(true); setAccessibilityRole(.staticText); setAccessibilityLabel("Lyrics")
    }
    required init?(coder: NSCoder) { fatalError() }

    func show(_ l: [LyricLine], s: CGFloat) {
        guard l != wanted || s != wantedS else { return }
        wanted = l; wantedS = s; built = .zero
        needsLayout = true
    }

    func stop() { timer?.invalidate(); timer = nil; back?.cancel(); order += 1 }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        timer?.invalidate(); timer = nil
        guard window != nil else { return }
        let t = Timer(timeInterval: 1 / 30, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    override func layout() {
        super.layout()
        guard bounds.width > 0, !wanted.isEmpty,
              abs(built.width - bounds.width) > 1 || abs(built.height - bounds.height) > 1 else { return }
        make()
    }

    private var inset: CGFloat { LyricsStage.inset(s) }

    /// Lays the song out and draws the lines about to be seen. That takes longer than one frame, so
    /// it happens in the background and the artwork's move never waits for it.
    private func make() {
        built = bounds.size
        order += 1
        let id = order, size = bounds.size, lines = wanted, s = wantedS, scale = scale
        let width = size.width - 2 * LyricsStage.inset(s), at = Self.index(in: lines, at: clock()) ?? 0
        Self.maker.async { [weak self] in
            CATransaction.begin(); CATransaction.setDisableActions(true)
            let rows = lines.map { Row($0, width: width, s: s) }
            for way in [Array(at..<rows.count), Array((0..<at).reversed())] {
                var far: CGFloat = 0
                for i in way {
                    rows[i].load(scale: scale)
                    // Breaks take no room while they're not on.
                    if !rows[i].line.isBreak { far += rows[i].height + Self.gap(s) }
                    if far > size.height { break }
                }
            }
            for r in rows { if let f = Self.blur() { r.layer.filters = [f] } }
            CATransaction.commit()
            DispatchQueue.main.async { if let self, self.order == id { self.put(rows, lines, s) } }
        }
    }

    private func put(_ new: [Row], _ l: [LyricLine], _ s: CGFloat) {
        let first = l != lines
        rows = new; lines = l; self.s = s
        quietly {
            stage.sublayers?.forEach { $0.removeFromSuperlayer() }
            stage.frame = bounds; edge.frame = bounds
            stage.bounds.origin = .zero
            stage.addSublayer(highlight)
            highlight.cornerRadius = 12 * s; highlight.cornerCurve = .continuous
            for r in rows {
                r.layer.position.x = inset + r.layer.anchorPoint.x * (bounds.width - 2 * inset)
            }
        }
        scrolling = false; back?.cancel()
        let t = clock()
        active = index(at: t); centre = active ?? 0
        arrange(animated: false)
        style(animated: false)
        light(at: t)
        if first, !still { enter() }
    }

    /// Lines rise into place one after another when the lyrics open.
    private func enter() {
        for (i, r) in rows.enumerated() where abs(i - centre) < 9 {
            let wait = Double(max(0, i - centre + 2)) * 0.05
            let up = spring("position.y", from: 70 * s, wait: wait); up.isAdditive = true; up.toValue = 0
            let a = CABasicAnimation(keyPath: "opacity")
            a.fromValue = 0; a.duration = 0.4; a.beginTime = CACurrentMediaTime() + wait; a.fillMode = .backwards
            r.layer.add(up, forKey: "enter"); r.layer.add(a, forKey: "enterFade")
        }
    }

    private static func blur() -> NSObject? {
        guard let c = NSClassFromString("CAFilter") as? NSObject.Type,
              let f = c.perform(Selector(("filterWithType:")), with: "gaussianBlur")?.takeUnretainedValue() as? NSObject else { return nil }
        f.setValue("soft", forKey: "name")
        f.setValue(0, forKey: "inputRadius")
        return f
    }

    // MARK: Time

    /// The line to show at `t`. The lines move a moment before the singing, so they've arrived by the
    /// first word, but never while the line before is still being sung.
    private func index(at t: Double) -> Int? { Self.index(in: lines, at: t) }
    private static func index(in lines: [LyricLine], at t: Double) -> Int? {
        var found: Int?
        for (i, l) in lines.enumerated() {
            let free = i == 0 ? 0.3 : lines[i - 1].isBreak ? 0.3 : l.start - lines[i - 1].end
            if l.start - min(0.3, max(0.08, free)) <= t { found = i } else { break }
        }
        return found
    }

    private func tick() {
        guard !rows.isEmpty, window?.isVisible == true else { return }
        let t = clock(), i = index(at: t)
        if i != active { move(to: i, at: t) }
        // The song was moved, or its clock corrected: line the words up again.
        else if playing, abs(t - CACurrentMediaTime() - offset) > 0.08 { light(at: t) }
    }

    private func sync() {
        guard !rows.isEmpty else { return }
        let t = clock(), i = index(at: t)
        if i != active { move(to: i, at: t) } else { light(at: t) }
    }

    private func move(to i: Int?, at t: Double) {
        if let a = active { rows[a].line.isBreak ? rows[a].stopDots() : rows[a].pieces.forEach { p in quietly { p.unlight(animated: true) } } }
        active = i
        if !scrolling { centre = i ?? 0; arrange(animated: true) }
        style(animated: true)
        light(at: t)
        setAccessibilityValue(i.map { lines[$0].text } ?? "")
    }

    private func light(at t: Double) {
        offset = t - CACurrentMediaTime()
        guard let a = active else { return }
        let r = rows[a]
        quietly {
            bring(r)
            if r.line.isBreak { r.startDots(at: t, playing: playing, still: still) }
            else if r.timed { r.pieces.forEach { $0.light(at: t, playing: playing, s: s, still: still) } }
        }
    }

    // MARK: Arranging

    private var gap: CGFloat { Self.gap(s) }
    private static func gap(_ s: CGFloat) -> CGFloat { 44 * s }
    /// Where the top of the current line sits.
    private var top: CGFloat { bounds.height * 0.36 }
    private var scale: CGFloat { window?.backingScaleFactor ?? 2 }
    private func quietly(_ f: () -> Void) { CATransaction.begin(); CATransaction.setDisableActions(true); f(); CATransaction.commit() }

    private func spring(_ key: String, from: CGFloat, wait: Double) -> CASpringAnimation {
        let a = CASpringAnimation(perceptualDuration: 0.62, bounce: 0.14)
        a.keyPath = key; a.fromValue = from
        a.duration = a.settlingDuration
        a.beginTime = CACurrentMediaTime() + wait; a.fillMode = .backwards
        return a
    }

    /// Only lines near the view are drawn and in the layer tree.
    private func bring(_ r: Row) {
        r.load(scale: scale)
        if r.layer.superlayer == nil { stage.addSublayer(r.layer) }
    }

    /// A break only takes up room while it lasts.
    private func shown(_ i: Int) -> Bool { !rows[i].line.isBreak || i == active || (active == nil && i == 0) }

    private func arrange(animated: Bool) {
        guard rows.indices.contains(centre) else { return }
        var y = top
        var place = [CGFloat](repeating: 0, count: rows.count)
        for i in centre..<rows.count { place[i] = y + rows[i].height / 2; if shown(i) { y += rows[i].height + gap } }
        y = top
        for i in stride(from: centre - 1, through: 0, by: -1) { if shown(i) { y -= rows[i].height + gap }; place[i] = y + rows[i].height / 2 }
        quietly {
            for (i, r) in rows.enumerated() {
                let old = r.y, new = place[i]
                r.y = new; r.layer.position.y = new
                // New lines weren't anywhere before.
                let near = min(abs(new - top), animated ? abs(old - top) : .infinity) < bounds.height
                if near { bring(r) } else { r.unload(); r.layer.removeFromSuperlayer() }
                guard animated, near, !still, abs(old - new) > 0.5 else { continue }
                // Each line follows the one above it. The motion is added to whatever is still
                // running, so a line that changes its mind midway bends instead of jumping.
                // After a jump in the song, new lines come from just out of sight, not from far away.
                let far = bounds.height * 0.8, d = abs(new - top) < bounds.height ? max(-far, min(far, old - new)) : old - new
                let a = spring("position.y", from: d, wait: Double(min(7, max(0, i - centre))) * 0.045)
                a.toValue = 0; a.isAdditive = true
                r.layer.add(a, forKey: "move\(count)")
            }
        }
        count += 1
    }
    private var count = 0

    private func style(animated: Bool) {
        let secs = animated ? 0.45 : 0
        quietly {
            var away = 0
            for (i, r) in rows.enumerated() where r.loaded || r.line.isBreak {
                let on = i == active
                away = abs(i - centre)
                let blur: CGFloat = on || scrolling || still ? 0 : min(4, 0.75 * CGFloat(away) + (i < centre ? 0.5 : 0)) * s
                let size: CGFloat = on || still ? 1 : 0.955
                let alpha: Float = on ? (r.timed ? 0.5 : 1) : scrolling ? 0.65 : away <= 1 ? 0.5 : 0.44
                r.pieces.forEach { $0.setBase(alpha, over: secs) }
                let l = r.layer
                if animated {
                    let wait = still ? 0 : Double(min(7, max(0, i - centre))) * 0.045
                    if l.filters != nil {
                        let b = CABasicAnimation(keyPath: "filters.soft.inputRadius")
                        b.fromValue = l.presentation()?.value(forKeyPath: "filters.soft.inputRadius") ?? l.value(forKeyPath: "filters.soft.inputRadius")
                        b.toValue = blur; b.duration = 0.5
                        b.timingFunction = .init(name: .easeInEaseOut)
                        l.add(b, forKey: "soft")
                    }
                    l.add(spring("transform.scale", from: (l.presentation() ?? l).value(forKeyPath: "transform.scale") as? CGFloat ?? 1, wait: wait), forKey: "size")
                }
                l.setValue(blur, forKeyPath: "filters.soft.inputRadius")
                l.setValue(size, forKeyPath: "transform.scale")
            }
        }
    }

    // MARK: Pointer

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    private func row(at e: NSEvent) -> Row? {
        let p = convert(e.locationInWindow, from: nil)
        guard bounds.contains(p) else { return nil }
        let y = bounds.height - p.y + stage.bounds.origin.y
        // Up to halfway to the next line, so there are no dead strips between them.
        return rows.first { !$0.line.isBreak && abs($0.y - y) <= $0.height / 2 + gap / 2 }
    }

    private func setHighlight(_ r: Row?) {
        if let r {
            let w = (r.pieces.map(\.rect.maxX).max() ?? 0) - (r.pieces.map(\.rect.minX).min() ?? 0)
            let left = r.layer.position.x - r.layer.anchorPoint.x * w
            quietly { highlight.frame = CGRect(x: left - 12 * s, y: r.y - r.height / 2 - 7 * s, width: w + 24 * s, height: r.height + 14 * s) }
        }
        let to: Float = r == nil ? 0 : 1
        guard highlight.opacity != to else { return }
        let a = CABasicAnimation(keyPath: "opacity"); a.fromValue = highlight.presentation()?.opacity ?? 0; a.duration = 0.16
        highlight.add(a, forKey: "fade")
        quietly { highlight.opacity = to }
    }

    override func mouseMoved(with e: NSEvent) { setHighlight(row(at: e)) }
    override func mouseExited(with e: NSEvent) { setHighlight(nil) }
    override func mouseDown(with e: NSEvent) { setHighlight(row(at: e)) }
    override func mouseUp(with e: NSEvent) {
        guard let r = row(at: e) else { return }
        setHighlight(nil)
        endScroll()
        seek(r.line.start)
        // Go there at once; the player's answer takes a moment.
        if let i = rows.firstIndex(where: { $0 === r }), i != active { move(to: i, at: r.line.start) }
    }

    /// Scroll to read ahead: everything sharpens, and after a few seconds it glides back.
    override func scrollWheel(with e: NSEvent) {
        guard let first = rows.first, let last = rows.last else { return }
        if !scrolling { scrolling = true; setHighlight(nil); style(animated: true) }
        let step = e.hasPreciseScrollingDeltas ? e.scrollingDeltaY : e.scrollingDeltaY * 12
        quietly {
            stage.bounds.origin.y = max(first.y - top, min(last.y - top, stage.bounds.origin.y - step))
            let y = stage.bounds.origin.y
            for (i, r) in rows.enumerated() where !r.loaded && r.y > y - 80 * s && r.y < y + bounds.height + 80 * s {
                bring(r)
                r.pieces.forEach { $0.setBase(i == active ? 1 : 0.65, over: 0) }
                r.layer.setValue(i == active || still ? 1 : 0.955, forKeyPath: "transform.scale")
                r.layer.setValue(0, forKeyPath: "filters.soft.inputRadius")
            }
        }
        back?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.endScroll() }
        back = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: w)
    }

    private func endScroll() {
        guard scrolling else { return }
        back?.cancel()
        scrolling = false
        let from = stage.bounds.origin.y
        // Hand the scrolled distance over to the lines, so they glide home like any other move.
        quietly {
            stage.bounds.origin = .zero
            for r in rows { r.y -= from; r.layer.position.y = r.y }
        }
        centre = active ?? 0
        arrange(animated: true)
        style(animated: true)
    }
}

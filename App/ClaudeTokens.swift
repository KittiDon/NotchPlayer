import Foundation

// The live token count. Claude Code writes a message's token count down only once the whole message is
// finished, so while one is being written its tokens are worked out from Claude's own recent pace, and
// only while its reply is really arriving. The logged number replaces that guess as soon as it's there.

/// The number on the pill, moving smoothly between updates. Main thread only.
final class LiveCount: ObservableObject {
    /// The number is changing, so the pill should keep drawing it.
    @Published private(set) var running = false
    @Published private(set) var any = false

    private var total = 0.0, pace = 0.0, at = 0.0
    private var shown = 0.0, drawn = 0.0

    func set(_ total: Double, pace: Double, restart: Bool) {
        let now = ProcessInfo.processInfo.systemUptime
        if restart { shown = 0 }
        self.total = total; self.pace = pace; at = now
        let run = pace > 0 || abs(shown - total) >= 0.5
        if running != run { running = run }
        if any != (total >= 1) { any = total >= 1 }
    }

    /// Where the count is right now: it keeps the pace between updates and eases onto each new total.
    func value() -> Int {
        let now = ProcessInfo.processInfo.systemUptime
        let goal = total + pace * min(now - at, 0.6)
        let passed = min(now - drawn, 1), left = goal - shown
        // Eases in, but never slower than this, so the last few digits don't creep.
        let step = max(abs(left) * (1 - exp(-passed / 0.16)), 90 * passed)
        shown = abs(left) <= step ? goal : shown + (left < 0 ? -step : step)
        drawn = now
        return Int(shown.rounded())
    }

    var digits: Int { String(max(0, Int(total))).count }
}

/// Counts the tokens written in one turn of a conversation, reading only what's new in its transcript.
final class Transcript {
    let since: Date
    /// Tokens of the turn's finished messages, as logged.
    private(set) var logged = 0
    /// Tokens so far of the message being written, worked out from the pace.
    private(set) var writing = 0.0
    /// Tokens per second over the last few messages, from asking to finished.
    private(set) var pace: Double?
    /// It's Claude's turn to write: nothing it asked for is still running.
    var expecting: Bool { running.isEmpty && !ended }

    private let url: URL
    private let sinceStamp: String
    private var offset: UInt64 = 0
    private var rest = Data()
    private var counts: [String: Int] = [:]
    private var running = Set<String>()     // tools without a result yet
    private var ended = false
    private var latest: (id: String, asked: Date?)?
    private var asked: Date?
    private var paces: [Double] = []

    private static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    init(_ url: URL, since: Date) {
        self.url = url
        self.since = since
        sinceStamp = Self.iso.string(from: since.addingTimeInterval(-1))
        // The turn has only just begun, or (NotchPlayer started during it) began a while back.
        let back: UInt64 = Date().timeIntervalSince(since) < 5 ? 1 << 20 : 16 << 20
        if size > back { offset = size - back }
    }

    private var size: UInt64 {
        ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.uint64Value ?? 0
    }

    /// Claude has been writing for this much longer.
    func wrote(for seconds: TimeInterval, pace: Double) { writing += pace * seconds }

    func read() {
        guard size > offset, let h = try? FileHandle(forReadingFrom: url) else { return }
        defer { try? h.close() }
        try? h.seek(toOffset: offset)
        guard let new = try? h.readToEnd(), !new.isEmpty else { return }
        offset += UInt64(new.count)
        rest.append(new)
        var start = rest.startIndex
        while let nl = rest[start...].firstIndex(of: 0x0A) {
            let line = rest[start..<nl]
            start = rest.index(after: nl)
            autoreleasepool { take(line) }
        }
        rest = Data(rest[start...])
        logged = counts.values.reduce(0, +)
    }

    private static let marks = [#""type":"assistant""#, #""type":"user""#, #""compact_boundary""#].map { Data($0.utf8) }

    private func take(_ line: Data) {
        guard line.count < 16 << 20, Self.marks.contains(where: { line.range(of: $0) != nil }),
              let d = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let stamp = d["timestamp"] as? String else { return }
        let current = stamp >= sinceStamp
        let m = d["message"] as? [String: Any]
        let blocks = m?["content"] as? [[String: Any]] ?? []
        switch d["type"] as? String {
        case "assistant":
            guard let m, let id = m["id"] as? String else { return }
            // One line per block of the message, each with the message's full count.
            let first = latest?.id != id
            if first { latest = (id, asked); running = [] }
            let out = (m["usage"] as? [String: Any])?["output_tokens"] as? Int ?? 0
            if let from = latest?.asked, let to = Self.iso.date(from: stamp), out > 40 {
                let took = to.timeIntervalSince(from)
                if !first, !paces.isEmpty { paces.removeLast() }
                if took > 0.5, took < 600 { paces.append(Double(out) / took) }
                if paces.count > 9 { paces.removeFirst() }
                if paces.count >= 3 { pace = paces.sorted()[paces.count / 2] }
            }
            guard current else { return }
            counts[id] = max(counts[id] ?? 0, out)
            writing = 0
            for b in blocks where b["type"] as? String == "tool_use" { if let t = b["id"] as? String { running.insert(t) } }
            ended = m["stop_reason"] as? String != "tool_use"
        case "user":
            asked = Self.iso.date(from: stamp)
            guard current else { return }
            for b in blocks { if let t = b["tool_use_id"] as? String { running.remove(t) } }
            ended = false
        case "system" where current && d["subtype"] as? String == "compact_boundary":
            // The summary Claude just wrote isn't logged as a message: keep its worked-out count.
            counts["compact " + stamp] = Int(writing)
            writing = 0
        default: break
        }
    }
}

/// Tells when a reply is arriving for one process, from the byte counts macOS keeps for its connections
/// (the ones `nettop` shows). It can't see what is sent, only that something is. While Claude thinks,
/// about 40 bytes come in every second or so; while it writes, about a thousand a second.
final class ReplyMeter {
    let pid: pid_t
    /// False when macOS doesn't give the numbers; the pace alone has to do then.
    var working: Bool { !mine.isEmpty }
    /// Bytes of a reply asked for at `asked` came in within the last few seconds (the longest pause seen
    /// in one was 4.4 s).
    func arriving(since asked: TimeInterval) -> Bool {
        last > asked && ProcessInfo.processInfo.systemUptime - last < Self.gap
    }

    private typealias Ref = UnsafeRawPointer
    private typealias Info = @convention(block) (CFDictionary?) -> Void
    private typealias Done = @convention(block) () -> Void
    private struct API {
        let create: @convention(c) (CFAllocator?, DispatchQueue, @escaping @convention(block) (Ref?, Ref?) -> Void) -> Ref?
        let destroy: @convention(c) (Ref) -> Void
        let addTCP: @convention(c) (Ref, UInt64, Int32) -> Int32
        let queryAll: @convention(c) (Ref, Done?) -> Void
        let describe: @convention(c) (Ref) -> Void
        let remove: @convention(c) (Ref) -> Void
        let onDescription: @convention(c) (Ref, @escaping Info) -> Void
        let onCounts: @convention(c) (Ref, @escaping Info) -> Void
        let onRemoved: @convention(c) (Ref, @escaping Done) -> Void
    }
    /// NetworkStatistics is private, so it's looked up while running and simply not used if it changes.
    private static let api: API? = {
        guard let h = dlopen("/System/Library/PrivateFrameworks/NetworkStatistics.framework/NetworkStatistics", RTLD_LAZY) else { return nil }
        func f<T>(_ name: String, _ type: T.Type) -> T? { dlsym(h, name).map { unsafeBitCast($0, to: type) } }
        guard let create = f("NStatManagerCreate", (@convention(c) (CFAllocator?, DispatchQueue, @escaping @convention(block) (Ref?, Ref?) -> Void) -> Ref?).self),
              let destroy = f("NStatManagerDestroy", (@convention(c) (Ref) -> Void).self),
              let addTCP = f("NStatManagerAddAllTCPWithFilter", (@convention(c) (Ref, UInt64, Int32) -> Int32).self),
              let queryAll = f("NStatManagerQueryAllSources", (@convention(c) (Ref, Done?) -> Void).self),
              let describe = f("NStatSourceQueryDescription", (@convention(c) (Ref) -> Void).self),
              let remove = f("NStatSourceRemove", (@convention(c) (Ref) -> Void).self),
              let onDescription = f("NStatSourceSetDescriptionBlock", (@convention(c) (Ref, @escaping Info) -> Void).self),
              let onCounts = f("NStatSourceSetCountsBlock", (@convention(c) (Ref, @escaping Info) -> Void).self),
              let onRemoved = f("NStatSourceSetRemovedBlock", (@convention(c) (Ref, @escaping Done) -> Void).self) else { return nil }
        return API(create: create, destroy: destroy, addTCP: addTCP, queryAll: queryAll, describe: describe, remove: remove,
                   onDescription: onDescription, onCounts: onCounts, onRemoved: onRemoved)
    }()

    private struct Line { var received = -1, bytes = 0, times = 0, at = 0.0 }
    private static let gap = 5.0
    private var manager: Ref?
    private var mine: [Ref: Line] = [:]
    private var last = -Double.infinity

    /// Everything happens on `queue`, which must also be the one that calls `poll` and reads the results.
    init(pid: pid_t, queue: DispatchQueue) {
        self.pid = pid
        guard let api = Self.api else { return }
        manager = api.create(nil, queue) { [weak self] source, _ in
            guard let source else { return }
            api.onDescription(source) { info in
                guard let self, self.manager != nil, self.mine[source] == nil else { return }
                if (info as? [String: Any])?["processID"] as? Int == Int(pid) { self.mine[source] = Line() }
                else { api.remove(source) }   // someone else's: never look at it again
            }
            api.onCounts(source) { info in
                guard let n = (info as? [String: Any])?["rxBytes"] as? Int else { return }
                self?.count(source, n)
            }
            api.onRemoved(source) { self?.mine[source] = nil }
            api.describe(source)
        }
        if let manager { _ = api.addTCP(manager, 0, 0) }
    }

    deinit { if let manager { Self.api?.destroy(manager) } }

    func poll() { if let manager { Self.api?.queryAll(manager, nil) } }

    private func count(_ source: Ref, _ received: Int) {
        guard var l = mine[source] else { return }
        defer { mine[source] = l }
        let new = received - l.received
        guard l.received >= 0, new > 0 else { l.received = max(received, l.received); return }
        let now = ProcessInfo.processInfo.systemUptime
        if now - l.at > Self.gap { l.bytes = 0; l.times = 0 }
        l.received = received; l.bytes += new; l.times += 1; l.at = now
        // A reply keeps coming. One small answer on its own is something else, like usage statistics.
        if l.times > 1 || l.bytes > 1000 { last = now }
    }
}

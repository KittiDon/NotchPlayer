import AppKit
import Combine
import Darwin

/// What Claude Code is doing, read from the small status file it keeps for each running session
/// (`~/.claude/sessions/<pid>.json`, "busy" or "idle" with a timestamp). Tokens come from the
/// session's own transcript (see ClaudeTokens.swift). Everything is read-only and stays on this Mac:
/// nothing is added to Claude Code's settings, and no text from a conversation is kept.
final class ClaudeActivity: ObservableObject {
    static let shared = ClaudeActivity()

    enum Phase: Equatable { case none, working, waiting, done }

    /// Everything the pill shows, in one value so it changes in one step.
    struct Status: Equatable {
        var phase: Phase = .none
        /// Tokens in the messages Claude has finished this turn. `count` has the live number.
        var tokens = 0
        /// How long the finished turn took.
        var took: TimeInterval = 0
        /// Sessions working right now.
        var working = 0
        /// Goes up each time a turn starts, so two turns in a row can be told apart.
        var turn = 0
    }

    @Published private(set) var status = Status()
    let count = LiveCount()

    private struct Session {
        var id: String, pid: pid_t, state: String, since: Date
    }

    /// `-claudeHome <folder>` on the command line reads another folder, for testing.
    private let home = UserDefaults.standard.string(forKey: "claudeHome").map { URL(fileURLWithPath: $0) }
        ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude")
    private let queue = DispatchQueue(label: "notchplayer.claude", qos: .utility)
    private var timer: DispatchSourceTimer?

    // Used on `queue` only.
    private var cache: [String: (modified: Date, session: Session)] = [:]
    private var turnStart: [String: Date] = [:]
    private var followed: Session?
    private var current = Status()
    private var doneAt: Date?
    private var beat = 0
    private var folder: URL?                      // the followed session's transcript, without its extension
    private var transcripts: [URL: Transcript] = [:]   // its own, and those of the agents it started
    private var begun = Date.distantPast
    private var meter: ReplyMeter?
    private var asked: TimeInterval?              // when Claude's turn to write began
    private var counted: TimeInterval = 0

    /// A finished turn stays up this long unless it's looked at first.
    private static let doneStays: TimeInterval = 300

    func start() {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 0.2, repeating: 0.25, leeway: .milliseconds(50))
        t.setEventHandler { [weak self] in self?.poll() }
        t.resume()
        timer = t
    }

    /// The finished turn has been seen.
    func dismiss() {
        queue.async { [self] in
            guard current.phase == .done else { return }
            current.phase = .none
            publish()
        }
    }

    // MARK: Reading

    private func sessions() -> [Session] {
        let dir = home.appendingPathComponent("sessions")
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        var fresh: [String: (modified: Date, session: Session)] = [:]
        for f in files where f.pathExtension == "json" {
            let name = f.lastPathComponent
            // A new URL each time, so the date isn't a cached one.
            let modified = (try? f.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            if let c = cache[name], c.modified == modified { fresh[name] = c; continue }
            guard let data = try? Data(contentsOf: f),
                  let d = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let id = d["sessionId"] as? String, let pid = d["pid"] as? Int, let state = d["status"] as? String else {
                if let c = cache[name] { fresh[name] = c }   // caught mid-write: keep the last good read
                continue
            }
            let ms = (d["statusUpdatedAt"] as? Double) ?? (d["updatedAt"] as? Double) ?? Date().timeIntervalSince1970 * 1000
            fresh[name] = (modified, Session(id: id, pid: pid_t(pid), state: state, since: Date(timeIntervalSince1970: ms / 1000)))
        }
        cache = fresh
        // A session that crashed leaves its file behind, still "busy".
        return fresh.values.map(\.session).filter { kill($0.pid, 0) == 0 || errno == EPERM }
    }

    private func poll() {
        beat += 1
        if followed == nil, beat % 2 == 1 { return }   // twice a second is enough until something happens
        let all = sessions()
        let active = all.filter { $0.state == "busy" || $0.state == "waiting" }
        let alive = Set(all.map(\.id))
        turnStart = turnStart.filter { alive.contains($0.key) }
        for s in active where turnStart[s.id] == nil { turnStart[s.id] = s.since }
        defer { for s in all where !active.contains(where: { $0.id == s.id }) { turnStart[s.id] = nil } }

        current.working = active.count

        // Stay with the session being followed while it works; otherwise take the newest one.
        let next = active.first { $0.id == followed?.id }
            ?? active.max { (turnStart[$0.id] ?? .distantPast) < (turnStart[$1.id] ?? .distantPast) }

        if let s = next {
            let start = turnStart[s.id] ?? s.since
            let new = followed?.id != s.id || begun != start
            if new {
                begun = start
                folder = nil
                transcripts = [:]
                current.turn += 1
                current.tokens = 0
            }
            if meter?.pid != s.pid { meter = ReplyMeter(pid: s.pid, queue: queue) }
            followed = s
            current.phase = s.state == "waiting" ? .waiting : .working
            countTokens(s, new: new)
        } else if let was = followed {
            followed = nil
            transcripts = [:]
            meter = nil
            if let ended = all.first(where: { $0.id == was.id }), let begun = turnStart[was.id] {
                current.phase = .done
                current.took = max(0, ended.since.timeIntervalSince(begun))
                doneAt = Date()
            } else {
                current.phase = .none   // the session was closed mid-turn
            }
        } else if current.phase == .done, let d = doneAt, Date().timeIntervalSince(d) > Self.doneStays {
            current.phase = .none
        }
        lastPID = followed?.pid ?? lastPID
        publish()
    }

    /// Finished messages count as logged. The one being written grows at Claude's own pace, while its
    /// reply is coming in.
    private func countTokens(_ s: Session, new: Bool) {
        findTranscripts(s)
        let now = ProcessInfo.processInfo.systemUptime
        let passed = min(now - counted, 1)
        counted = now
        meter?.poll()
        for t in transcripts.values { t.read() }
        current.tokens = transcripts.values.reduce(0) { $0 + $1.logged }

        let writers = current.phase == .working ? transcripts.values.filter(\.expecting) : []
        if writers.isEmpty { asked = nil } else if asked == nil { asked = now }
        // Without the byte counts, assume the reply starts about a second after it's asked for.
        let arriving = asked.map { a in meter?.working == true ? meter!.arriving(since: a) : now - a > 1.2 } ?? false
        // A pace includes the second before a reply starts, which isn't counted here. So the count runs a
        // little low, and settling on the logged number nearly always goes up.
        let usual = folder.flatMap { transcripts[$0.appendingPathExtension("jsonl")]?.pace } ?? 105
        var pace = 0.0
        if arriving, !new {
            for t in writers {
                let p = t.pace ?? usual
                t.wrote(for: passed, pace: p)
                pace += p
            }
        }
        let total = Double(current.tokens) + transcripts.values.reduce(0) { $0 + $1.writing }
        DispatchQueue.main.async { self.count.set(total, pace: pace, restart: new) }
    }

    /// `projects/<project>/<session>.jsonl`, and `<session>/subagents/…/agent-<id>.jsonl` for its agents.
    private func findTranscripts(_ s: Session) {
        let fm = FileManager.default
        if folder == nil {
            folder = ((try? fm.contentsOfDirectory(at: home.appendingPathComponent("projects"), includingPropertiesForKeys: nil)) ?? [])
                .map { $0.appendingPathComponent(s.id) }
                .first { fm.fileExists(atPath: $0.path + ".jsonl") }
            if let f = folder?.appendingPathExtension("jsonl") { transcripts[f] = Transcript(f, since: begun) }
        }
        guard let folder, beat % 4 == 0,
              let agents = fm.enumerator(at: folder.appendingPathComponent("subagents"), includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        for case let f as URL in agents where f.pathExtension == "jsonl" && f.lastPathComponent.hasPrefix("agent-") && transcripts[f] == nil {
            let modified = (try? f.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            if let modified, modified >= begun { transcripts[f] = Transcript(f, since: begun) }
        }
    }

    private func publish() {
        let s = current
        DispatchQueue.main.async {
            guard self.status != s else { return }
            if self.status.phase != s.phase || self.status.turn != s.turn {
                NSLog("NotchPlayer: Claude %@ (turn %d, %d tokens, took %.1f s)", "\(s.phase)", s.turn, s.tokens, s.took)
            }
            self.status = s
        }
    }

    // MARK: Opening the app Claude runs in

    private var lastPID: pid_t = 0

    /// Brings the app that runs the session forward: Claude, or the terminal it was started in.
    func openApp() {
        queue.async { [self] in
            var pid = lastPID
            var app: NSRunningApplication?
            for _ in 0..<12 where pid > 1 {
                if let a = NSRunningApplication(processIdentifier: pid), a.activationPolicy == .regular { app = a; break }
                var info = proc_bsdinfo()
                let size = Int32(MemoryLayout<proc_bsdinfo>.size)
                guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { break }
                pid = pid_t(info.pbi_ppid)
            }
            DispatchQueue.main.async {
                let url = app?.bundleURL ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.anthropic.claudefordesktop")
                guard let url else { return }
                let cfg = NSWorkspace.OpenConfiguration()
                cfg.activates = true
                NSWorkspace.shared.openApplication(at: url, configuration: cfg) { _, _ in }
            }
        }
    }
}

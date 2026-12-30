import CryptoKit
import Foundation

struct LyricWord: Equatable { var text: String, start: Double }

struct LyricLine: Equatable, Identifiable {
    var id = 0
    var text: String
    var start: Double
    var end: Double
    /// Each word with the moment it's sung; empty when only whole lines are timed.
    var words: [LyricWord] = []
    /// A stretch without singing, shown as three dots.
    var isBreak: Bool { text.isEmpty }
}

/// Time-synced lyrics from LRCLIB (lrclib.net), a free, open database. Only asked while the lyrics
/// are open on the lock screen; it is sent the song's title, artist, album and length, nothing else.
/// Answers are kept in the caches folder, so a song is only asked for once.
final class LyricsModel: ObservableObject {
    static let shared = LyricsModel()
    enum State: Equatable { case idle, loading, ready, missing, offline }
    @Published private(set) var state = State.idle
    @Published private(set) var lines: [LyricLine] = []

    private var key = ""
    private var task: Task<Void, Never>?

    func load(title: String, artist: String, album: String, duration: Double) {
        let k = [title, artist, album, "\(Int(duration))"].joined(separator: "\u{1F}")
        guard !title.isEmpty, k != key || state == .offline else { return }
        key = k
        lines = []
        state = .loading
        task?.cancel()
        task = Task.detached(priority: .userInitiated) { [weak self] in
            let r = await Self.find(title: title, artist: artist, album: album, duration: duration, key: k)
            if Task.isCancelled { return }
            await MainActor.run { [weak self] in
                guard let self, self.key == k else { return }
                switch r {
                case .success(let l): self.lines = l; self.state = l.isEmpty ? .missing : .ready
                case .failure: self.state = .offline
                }
            }
        }
    }

    // MARK: Finding

    private struct Entry: Codable {
        var duration: Double?
        var syncedLyrics: String?
        var lyricsfile: String?
        var usable: Bool { !(syncedLyrics ?? "").isEmpty || !(lyricsfile ?? "").isEmpty }
    }

    private static func cacheFile(_ key: String) -> URL {
        let d = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("NotchPlayer/lyrics")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        let hash = SHA256.hash(data: Data(key.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
        return d.appendingPathComponent(hash + ".json")
    }

    private static func find(title: String, artist: String, album: String, duration: Double, key: String) async -> Result<[LyricLine], Error> {
        let file = cacheFile(key)
        if let d = try? Data(contentsOf: file), let e = try? JSONDecoder().decode(Entry.self, from: d) { return .success(lines(e, duration)) }
        do {
            var hit: Entry?
            let plain = simplified(title)
            // The exact release first, then the song by any release of the same length.
            let exact = ["track_name": title, "artist_name": artist, "album_name": album, "duration": "\(Int(duration.rounded()))"]
            if let e: Entry = try await ask("get", exact), e.usable { hit = e }
            if hit == nil {
                let q = ["track_name": plain, "artist_name": artist]
                let all: [Entry] = try await ask("search", q) ?? []
                let off = { (e: Entry) in abs((e.duration ?? 0) - duration) }
                hit = all.filter { $0.usable && off($0) <= 3 }
                    .min { (($0.lyricsfile?.contains("words:") ?? false) ? 0 : 10, off($0)) < (($1.lyricsfile?.contains("words:") ?? false) ? 0 : 10, off($1)) }
            }
            guard let hit else { return .success([]) }
            if let d = try? JSONEncoder().encode(hit) { try? d.write(to: file, options: .atomic) }
            return .success(lines(hit, duration))
        } catch { return .failure(error) }
    }

    /// nil when the database doesn't have it; throws when it can't be reached.
    private static func ask<T: Decodable>(_ path: String, _ query: [String: String]) async throws -> T? {
        var c = URLComponents(string: "https://lrclib.net/api/" + path)!
        // URLComponents leaves "+" alone, which servers read as a space.
        c.percentEncodedQueryItems = query.map {
            var ok = CharacterSet.alphanumerics; ok.insert(charactersIn: "-._~")
            return URLQueryItem(name: $0.key, value: $0.value.addingPercentEncoding(withAllowedCharacters: ok))
        }
        var r = URLRequest(url: c.url!, timeoutInterval: 12)
        r.setValue("NotchPlayer", forHTTPHeaderField: "User-Agent")
        let (data, resp) = try await URLSession.shared.data(for: r)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if code == 404 { return nil }
        guard code == 200 else { throw URLError(.badServerResponse) }
        return try JSONDecoder().decode(T.self, from: data)
    }

    /// "Song (feat. Someone) - Remastered 2011" → "Song"
    static func simplified(_ t: String) -> String {
        var s = t
        for p in [#"\s*[\(\[](feat|ft|with|remaster|\d{4} remaster|deluxe|bonus)[^\)\]]*[\)\]]"#, #"\s+-\s+(\d{4}\s+)?(remaster|single|mono|stereo|bonus)[^-]*$"#] {
            s = s.replacingOccurrences(of: p, with: "", options: [.regularExpression, .caseInsensitive])
        }
        return s.isEmpty ? t : s
    }

    // MARK: Reading

    private static func lines(_ e: Entry, _ duration: Double) -> [LyricLine] {
        var l = e.lyricsfile.map(parseLyricsfile) ?? []
        if l.isEmpty { l = parseLRC(e.syncedLyrics ?? "", duration) }
        return withBreaks(l)
    }

    /// LRCLIB's own format: a small YAML file with a list of lines, each with its words.
    static func parseLyricsfile(_ s: String) -> [LyricLine] {
        var out: [LyricLine] = []
        var inLines = false, inWord = false
        for raw in s.split(separator: "\n", omittingEmptySubsequences: true) {
            let indent = raw.prefix { $0 == " " }.count
            var t = raw.dropFirst(indent)
            if indent == 0, !t.hasPrefix("-") { inLines = t.hasPrefix("lines:"); continue }
            guard inLines else { continue }
            if t.hasPrefix("- ") {
                inWord = indent > 0
                t = t.dropFirst(2)
                if inWord { guard !out.isEmpty else { continue }; out[out.count - 1].words.append(.init(text: "", start: 0)) }
                else { out.append(.init(text: "", start: 0, end: 0)) }
            }
            guard !out.isEmpty, let colon = t.firstIndex(of: ":") else { continue }
            let k = t[..<colon].trimmingCharacters(in: .whitespaces), v = unquoted(String(t[t.index(after: colon)...]))
            let i = out.count - 1
            // A line's own keys can also come after its words, back at the line's indent.
            if k == "words" { continue }
            if inWord, indent <= 2, !raw.dropFirst(indent).hasPrefix("- "), out[i].words.last?.start != 0 { inWord = false }
            switch (k, inWord) {
            case ("text", false): out[i].text = v.trimmingCharacters(in: .whitespaces)
            case ("start_ms", false): out[i].start = (Double(v) ?? 0) / 1000
            case ("end_ms", false): out[i].end = (Double(v) ?? 0) / 1000
            case ("text", true): out[i].words[out[i].words.count - 1].text = v
            case ("start_ms", true): out[i].words[out[i].words.count - 1].start = (Double(v) ?? 0) / 1000
            default: break
            }
        }
        for i in out.indices {
            // Only trust the words if together they spell the line.
            let spelled = out[i].words.map(\.text).joined()
            let strip = { (s: String) in s.filter { !$0.isWhitespace } }
            if strip(spelled) != strip(out[i].text) { out[i].words = [] }
            if out[i].end <= out[i].start { out[i].end = i + 1 < out.count ? out[i + 1].start : out[i].start + 5 }
        }
        return out
    }

    private static func unquoted(_ s: String) -> String {
        let t = s.trimmingCharacters(in: .whitespaces)
        if t.count >= 2, t.hasPrefix("'"), t.hasSuffix("'") { return String(t.dropFirst().dropLast()).replacingOccurrences(of: "''", with: "'") }
        if t.count >= 2, t.hasPrefix("\""), t.hasSuffix("\"") {
            return (try? JSONDecoder().decode(String.self, from: Data(t.utf8))) ?? String(t.dropFirst().dropLast())
        }
        return t
    }

    /// The usual "[01:23.45] words" format: a line lasts until the next one.
    static func parseLRC(_ s: String, _ duration: Double) -> [LyricLine] {
        var out: [LyricLine] = []
        for raw in s.split(whereSeparator: \.isNewline) {
            var rest = Substring(raw), times: [Double] = []
            while rest.hasPrefix("["), let close = rest.firstIndex(of: "]") {
                let p = rest[rest.index(after: rest.startIndex)..<close].split(separator: ":")
                if p.count == 2, let m = Double(p[0]), let sec = Double(p[1]) { times.append(m * 60 + sec) }
                rest = rest[rest.index(after: close)...]
            }
            for t in times { out.append(.init(text: rest.trimmingCharacters(in: .whitespaces), start: t, end: 0)) }
        }
        out.sort { $0.start < $1.start }
        for i in out.indices { out[i].end = i + 1 < out.count ? out[i + 1].start : max(duration, out[i].start + 5) }
        return out.filter { !$0.text.isEmpty }
    }

    /// Puts three dots wherever nobody sings for a while, the intro included.
    private static func withBreaks(_ l: [LyricLine]) -> [LyricLine] {
        var out: [LyricLine] = [], last = 0.0
        for line in l where !line.text.isEmpty {
            if line.start - last > 5 { out.append(.init(text: "", start: last, end: line.start)) }
            out.append(line)
            last = max(last, line.end)
        }
        for i in out.indices { out[i].id = i }
        return out
    }
}

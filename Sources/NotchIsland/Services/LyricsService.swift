import Foundation
import Observation

struct LyricLine: Identifiable, Equatable, Sendable {
    let id: Int
    let time: Double?   // Seconds from track start (`nil` for plain unsynced lyrics)
    let text: String
}

/// Fetches synced LRC (or plain) lyrics for the active song via public LRCLIB API,
/// caches per track, and tracks the active lyric line in sync with `MediaMonitor.state.position`.
@MainActor
@Observable
final class LyricsService {
    static let shared = LyricsService()

    var currentTrackKey: String = ""
    var lines: [LyricLine] = []
    var isSynced: Bool = false
    var isLoading: Bool = false
    var notFound: Bool = false

    private var cache: [String: (lines: [LyricLine], synced: Bool)] = [:]
    private var fetchTask: Task<Void, Never>?

    private init() {}

    func ensureLyrics(title: String, artist: String, duration: Double) {
        let cleanTitle = Self.cleanSongTitle(title)
        let cleanArtist = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTitle.isEmpty else {
            clear()
            return
        }

        let key = "\(cleanTitle.lowercased())|\(cleanArtist.lowercased())"
        if key == currentTrackKey && (!lines.isEmpty || isLoading || notFound) {
            return
        }

        currentTrackKey = key
        fetchTask?.cancel()

        if let cached = cache[key] {
            self.lines = cached.lines
            self.isSynced = cached.synced
            self.isLoading = false
            self.notFound = cached.lines.isEmpty
            return
        }

        self.lines = []
        self.isSynced = false
        self.notFound = false
        self.isLoading = true

        fetchTask = Task {
            let result = await Self.fetchFromLRCLib(title: cleanTitle, artist: cleanArtist, duration: duration)
            guard !Task.isCancelled, self.currentTrackKey == key else { return }
            self.cache[key] = result
            self.lines = result.lines
            self.isSynced = result.synced
            self.isLoading = false
            self.notFound = result.lines.isEmpty
        }
    }

    func activeLineIndex(at position: Double, duration: Double = 0) -> Int? {
        guard !lines.isEmpty else { return nil }
        if isSynced {
            // +0.38s vocal-onset lead compensates for Spotify/Apple Music AppleScript + audio buffer latency
            let t = position + 0.38
            var active: Int? = nil
            for (idx, line) in lines.enumerated() {
                if let lt = line.time, lt <= t {
                    active = idx
                } else if let lt = line.time, lt > t {
                    break
                }
            }
            // Returns `nil` during song intro before the first vocal line starts (Spotify intro look!)
            return active
        }
        // For songs that only have plainLyrics (no LRC timestamps), smoothly track progress
        // so upcoming lines still dim gently and auto-scroll along with the song!
        guard duration > 5 else { return 0 }
        let adjusted = max(0.0, min(1.0, (position - duration * 0.05) / (duration * 0.88)))
        return min(lines.count - 1, max(0, Int(floor(adjusted * Double(lines.count)))))
    }

    func clear() {
        fetchTask?.cancel()
        currentTrackKey = ""
        lines = []
        isSynced = false
        isLoading = false
        notFound = false
    }

    private nonisolated static func cleanSongTitle(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // Strip common YouTube suffixes like "(Official Video)", "[MV]", etc.
        let patterns = [
            #"\s*\(Official[^)]*\)"#,
            #"\s*\[Official[^\]]*\]"#,
            #"\s*\(Lyrics?[^)]*\)"#,
            #"\s*\[MV\]"#,
            #"\s*-\s*Official.*$"#
        ]
        for pat in patterns {
            s = s.replacingOccurrences(of: pat, with: "", options: [.regularExpression, .caseInsensitive])
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private nonisolated static func fetchFromLRCLib(title: String, artist: String, duration: Double) async -> (lines: [LyricLine], synced: Bool) {
        var plainFallback: (lines: [LyricLine], synced: Bool)? = nil

        // 1. Exact endpoint first when we have artist + title
        if !artist.isEmpty {
            var comps = URLComponents(string: "https://lrclib.net/api/get")
            var items = [
                URLQueryItem(name: "track_name", value: title),
                URLQueryItem(name: "artist_name", value: artist)
            ]
            if duration > 10 {
                items.append(URLQueryItem(name: "duration", value: "\(Int(round(duration)))"))
            }
            comps?.queryItems = items
            if let url = comps?.url, let parsed = await requestAndParseSingle(url: url) {
                if parsed.synced { return parsed }
                plainFallback = parsed
            }
        }

        // 2. Always try fuzzy search if exact match wasn't synced (often another release has synced LRC!)
        var searchComps = URLComponents(string: "https://lrclib.net/api/search")
        let query = [title, artist].filter { !$0.isEmpty }.joined(separator: " ")
        searchComps?.queryItems = [URLQueryItem(name: "q", value: query)]
        if let url = searchComps?.url, let parsed = await requestAndParseSearch(url: url) {
            if parsed.synced { return parsed }
            if plainFallback == nil { plainFallback = parsed }
        }

        return plainFallback ?? ([], false)
    }

    private nonisolated static func requestAndParseSingle(url: URL) async -> (lines: [LyricLine], synced: Bool)? {
        var req = URLRequest(url: url)
        req.timeoutInterval = 7
        req.setValue("Luma/1.0 (macOS)", forHTTPHeaderField: "User-Agent")
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse, http.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return extractLyrics(from: json)
    }

    private nonisolated static func requestAndParseSearch(url: URL) async -> (lines: [LyricLine], synced: Bool)? {
        var req = URLRequest(url: url)
        req.timeoutInterval = 7
        req.setValue("Luma/1.0 (macOS)", forHTTPHeaderField: "User-Agent")
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse, http.statusCode == 200,
              let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return nil
        }
        // Prefer an entry that has syncedLyrics!
        if let syncedEntry = arr.first(where: { ($0["syncedLyrics"] as? String)?.isEmpty == false }),
           let res = extractLyrics(from: syncedEntry) {
            return res
        }
        if let first = arr.first, let res = extractLyrics(from: first) {
            return res
        }
        return nil
    }

    private nonisolated static func extractLyrics(from json: [String: Any]) -> (lines: [LyricLine], synced: Bool)? {
        if let synced = json["syncedLyrics"] as? String, !synced.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let parsed = parseLRC(synced)
            if !parsed.isEmpty {
                return (parsed, true)
            }
        }
        if let plain = json["plainLyrics"] as? String, !plain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let rows = plain
                .components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
                .enumerated()
                .map { LyricLine(id: $0.offset, time: nil, text: $0.element) }
            if !rows.isEmpty {
                return (rows, false)
            }
        }
        return nil
    }

    nonisolated static func parseLRC(_ raw: String) -> [LyricLine] {
        var result: [(Double, String)] = []
        let pattern = #"\[(\d{1,2}):(\d{2})(?:\.(\d{1,3}))?\](.*)"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }

        for line in raw.components(separatedBy: .newlines) {
            let nsLine = line as NSString
            let matches = regex.matches(in: line, range: NSRange(location: 0, length: nsLine.length))
            guard let match = matches.first, match.numberOfRanges >= 5 else { continue }

            let minStr = nsLine.substring(with: match.range(at: 1))
            let secStr = nsLine.substring(with: match.range(at: 2))
            let fracStr = match.range(at: 3).location != NSNotFound ? nsLine.substring(with: match.range(at: 3)) : "0"
            let text = nsLine.substring(with: match.range(at: 4)).trimmingCharacters(in: .whitespaces)
            guard !text.isEmpty else { continue }

            let mins = Double(minStr) ?? 0
            let secs = Double(secStr) ?? 0
            let fracDiv = pow(10.0, Double(fracStr.count))
            let frac = (Double(fracStr) ?? 0) / fracDiv
            result.append((mins * 60.0 + secs + frac, text))
        }

        result.sort { $0.0 < $1.0 }
        return result.enumerated().map { LyricLine(id: $0.offset, time: $0.element.0, text: $0.element.1) }
    }
}

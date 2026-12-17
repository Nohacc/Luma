import Foundation
import Observation

struct LyricWord: Equatable, Sendable {
    let text: String        // Exact slice matching `LyricLine.text`
    let rangeLocation: Int  // UTF-16 offset inside `LyricLine.text`
    let rangeLength: Int    // UTF-16 length inside `LyricLine.text`
    let startTime: Double   // Seconds from track start
    let endTime: Double     // Seconds from track start
}

struct LyricLine: Identifiable, Equatable, Sendable {
    let id: Int
    let time: Double?       // Seconds from track start (`nil` for plain unsynced lyrics)
    let endTime: Double?    // Exact end time in seconds when known
    let text: String
    let words: [LyricWord]  // Millisecond word/syllable timings (real Apple TTML/Enhanced LRC or smart syllable-weighted)
    let hasExactWordTiming: Bool
}

/// Fetches word-by-word synced lyrics (Apple Music TTML via LyricsPlus) with parallel LRCLIB fallback,
/// Enhanced LRC `<mm:ss.xx>` parsing, and smart syllable-weighted word progression for line-only tracks.
@MainActor
@Observable
final class LyricsService {
    static let shared = LyricsService()

    var currentTrackKey: String = ""
    var lines: [LyricLine] = []
    var isSynced: Bool = false
    var isWordSynced: Bool = false
    var isLoading: Bool = false
    var notFound: Bool = false

    private struct CachedLyrics {
        let lines: [LyricLine]
        let synced: Bool
        let wordSynced: Bool
    }

    private var cache: [String: CachedLyrics] = [:]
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
            self.isWordSynced = cached.wordSynced
            self.isLoading = false
            self.notFound = cached.lines.isEmpty
            return
        }

        self.lines = []
        self.isSynced = false
        self.isWordSynced = false
        self.notFound = false
        self.isLoading = true

        fetchTask = Task {
            // Query LyricsPlus (Apple Music syllable/word TTML) and LRCLIB in parallel for lowest latency!
            async let lpResult = Self.fetchFromLyricsPlus(title: cleanTitle, artist: cleanArtist, duration: duration)
            async let lrcResult = Self.fetchFromLRCLib(title: cleanTitle, artist: cleanArtist, duration: duration)

            let lp = await lpResult
            let lrc = await lrcResult

            guard !Task.isCancelled, self.currentTrackKey == key else { return }

            let chosen: CachedLyrics
            if let lp, lp.wordSynced && !lp.lines.isEmpty {
                chosen = CachedLyrics(lines: lp.lines, synced: true, wordSynced: true)
            } else if lrc.wordSynced && !lrc.lines.isEmpty {
                chosen = CachedLyrics(lines: lrc.lines, synced: true, wordSynced: true)
            } else if let lp, lp.synced && !lp.lines.isEmpty {
                // Apple Music "Line" has exact per-line durations -> super accurate word estimation!
                chosen = CachedLyrics(lines: lp.lines, synced: true, wordSynced: false)
            } else if lrc.synced && !lrc.lines.isEmpty {
                chosen = CachedLyrics(lines: lrc.lines, synced: true, wordSynced: false)
            } else if !lrc.lines.isEmpty {
                chosen = CachedLyrics(lines: lrc.lines, synced: false, wordSynced: false)
            } else if let lp, !lp.lines.isEmpty {
                chosen = CachedLyrics(lines: lp.lines, synced: lp.synced, wordSynced: lp.wordSynced)
            } else {
                chosen = CachedLyrics(lines: [], synced: false, wordSynced: false)
            }

            self.cache[key] = chosen
            self.lines = chosen.lines
            self.isSynced = chosen.synced
            self.isWordSynced = chosen.wordSynced
            self.isLoading = false
            self.notFound = chosen.lines.isEmpty
        }
    }

    /// Vocal-onset lead compensating for Spotify / Apple Music AppleScript & audio pipeline latency.
    nonisolated static let syncLeadSeconds: Double = 0.30

    func activeLineIndex(at position: Double, duration: Double = 0) -> Int? {
        guard !lines.isEmpty else { return nil }
        if isSynced {
            let t = position + Self.syncLeadSeconds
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
        guard duration > 5 else { return 0 }
        let adjusted = max(0.0, min(1.0, (position - duration * 0.05) / (duration * 0.88)))
        return min(lines.count - 1, max(0, Int(floor(adjusted * Double(lines.count)))))
    }

    func clear() {
        fetchTask?.cancel()
        currentTrackKey = ""
        lines = []
        isSynced = false
        isWordSynced = false
        isLoading = false
        notFound = false
    }

    private nonisolated static func cleanSongTitle(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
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

    // MARK: - Provider 1: LyricsPlus (Apple Music Word/Syllable TTML JSON)

    private nonisolated static func fetchFromLyricsPlus(
        title: String,
        artist: String,
        duration: Double
    ) async -> (lines: [LyricLine], synced: Bool, wordSynced: Bool)? {
        guard !artist.isEmpty else { return nil }

        let bases = [
            "https://lyricsplus.binimum.org/v2/lyrics/get",
            "https://lyricsplus.prjktla.workers.dev/v2/lyrics/get"
        ]

        for base in bases {
            var comps = URLComponents(string: base)
            var items = [
                URLQueryItem(name: "title", value: title),
                URLQueryItem(name: "artist", value: artist),
                URLQueryItem(name: "source", value: "apple,musixmatch-word")
            ]
            if duration > 10 {
                items.append(URLQueryItem(name: "duration", value: "\(Int(round(duration)))"))
            }
            comps?.queryItems = items
            guard let url = comps?.url else { continue }

            var req = URLRequest(url: url)
            req.timeoutInterval = 4.5
            req.setValue("Luma/1.0 (macOS)", forHTTPHeaderField: "User-Agent")

            guard let (data, resp) = try? await URLSession.shared.data(for: req),
                  let http = resp as? HTTPURLResponse, http.statusCode == 200,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let rawLines = json["lyrics"] as? [[String: Any]], !rawLines.isEmpty else {
                continue
            }

            if let parsed = parseLyricsPlus(rawLines: rawLines, trackDuration: duration) {
                return parsed
            }
        }
        return nil
    }

    private nonisolated static func parseLyricsPlus(
        rawLines: [[String: Any]],
        trackDuration: Double
    ) -> (lines: [LyricLine], synced: Bool, wordSynced: Bool)? {
        struct RawEntry {
            let startSec: Double
            let endSec: Double?
            let text: String
            let words: [LyricWord]
            let exactWords: Bool
        }

        var entries: [RawEntry] = []
        var anyExactWords = false

        for item in rawLines {
            guard let timeMs = (item["time"] as? NSNumber)?.doubleValue else { continue }
            let startSec = timeMs / 1000.0
            let durMs = (item["duration"] as? NSNumber)?.doubleValue ?? 0
            let endSec: Double? = durMs > 40 ? (startSec + durMs / 1000.0) : nil

            let syllabus = item["syllabus"] as? [[String: Any]] ?? []
            if !syllabus.isEmpty {
                var builtText = ""
                var parsedWords: [LyricWord] = []
                var utf16Cursor = 0

                for syl in syllabus {
                    guard let piece = syl["text"] as? String, !piece.isEmpty else { continue }
                    let sylStartMs = (syl["time"] as? NSNumber)?.doubleValue ?? timeMs
                    let sylDurMs = (syl["duration"] as? NSNumber)?.doubleValue ?? 120
                    let wStart = sylStartMs / 1000.0
                    let wEnd = max(wStart + 0.06, wStart + max(sylDurMs, 60) / 1000.0)
                    let len = (piece as NSString).length
                    builtText += piece
                    parsedWords.append(LyricWord(
                        text: piece,
                        rangeLocation: utf16Cursor,
                        rangeLength: len,
                        startTime: wStart,
                        endTime: wEnd
                    ))
                    utf16Cursor += len
                }

                let trimmed = builtText.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty, !parsedWords.isEmpty else { continue }
                anyExactWords = true
                let finalEnd = max(endSec ?? 0, parsedWords.last?.endTime ?? (startSec + 1.0))
                entries.append(RawEntry(
                    startSec: parsedWords.first?.startTime ?? startSec,
                    endSec: finalEnd,
                    text: builtText,
                    words: parsedWords,
                    exactWords: true
                ))
            } else if let text = (item["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                entries.append(RawEntry(
                    startSec: startSec,
                    endSec: endSec,
                    text: text,
                    words: [],
                    exactWords: false
                ))
            }
        }

        guard !entries.isEmpty else { return nil }
        entries.sort { $0.startSec < $1.startSec }

        var output: [LyricLine] = []
        for idx in entries.indices {
            let e = entries[idx]
            let nextStart: Double? = (idx + 1 < entries.count) ? entries[idx + 1].startSec : (trackDuration > e.startSec ? trackDuration : nil)
            let resolvedEnd = e.endSec ?? nextStart ?? (e.startSec + 3.2)

            if e.exactWords && !e.words.isEmpty {
                output.append(LyricLine(
                    id: idx,
                    time: e.startSec,
                    endTime: resolvedEnd,
                    text: e.text,
                    words: e.words,
                    hasExactWordTiming: true
                ))
            } else {
                let estimated = estimateWordTimings(
                    text: e.text,
                    lineStart: e.startSec,
                    explicitEnd: e.endSec,
                    nextLineStart: nextStart
                )
                output.append(LyricLine(
                    id: idx,
                    time: e.startSec,
                    endTime: estimated.last?.endTime ?? resolvedEnd,
                    text: e.text,
                    words: estimated,
                    hasExactWordTiming: false
                ))
            }
        }

        return (output, true, anyExactWords)
    }

    // MARK: - Provider 2: LRCLIB (Synced LRC + Enhanced LRC `<mm:ss.xx>` + Plain Fallback)

    private nonisolated static func fetchFromLRCLib(
        title: String,
        artist: String,
        duration: Double
    ) async -> (lines: [LyricLine], synced: Bool, wordSynced: Bool) {
        var plainFallback: (lines: [LyricLine], synced: Bool, wordSynced: Bool)? = nil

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
            if let url = comps?.url, let parsed = await requestAndParseSingle(url: url, duration: duration) {
                if parsed.synced { return parsed }
                plainFallback = parsed
            }
        }

        var searchComps = URLComponents(string: "https://lrclib.net/api/search")
        let query = [title, artist].filter { !$0.isEmpty }.joined(separator: " ")
        searchComps?.queryItems = [URLQueryItem(name: "q", value: query)]
        if let url = searchComps?.url, let parsed = await requestAndParseSearch(url: url, duration: duration) {
            if parsed.synced { return parsed }
            if plainFallback == nil { plainFallback = parsed }
        }

        return plainFallback ?? ([], false, false)
    }

    private nonisolated static func requestAndParseSingle(
        url: URL,
        duration: Double
    ) async -> (lines: [LyricLine], synced: Bool, wordSynced: Bool)? {
        var req = URLRequest(url: url)
        req.timeoutInterval = 6
        req.setValue("Luma/1.0 (macOS)", forHTTPHeaderField: "User-Agent")
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse, http.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return extractLyrics(from: json, duration: duration)
    }

    private nonisolated static func requestAndParseSearch(
        url: URL,
        duration: Double
    ) async -> (lines: [LyricLine], synced: Bool, wordSynced: Bool)? {
        var req = URLRequest(url: url)
        req.timeoutInterval = 6
        req.setValue("Luma/1.0 (macOS)", forHTTPHeaderField: "User-Agent")
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse, http.statusCode == 200,
              let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return nil
        }
        if let syncedEntry = arr.first(where: { ($0["syncedLyrics"] as? String)?.isEmpty == false }),
           let res = extractLyrics(from: syncedEntry, duration: duration) {
            return res
        }
        if let first = arr.first, let res = extractLyrics(from: first, duration: duration) {
            return res
        }
        return nil
    }

    private nonisolated static func extractLyrics(
        from json: [String: Any],
        duration: Double
    ) -> (lines: [LyricLine], synced: Bool, wordSynced: Bool)? {
        if let synced = json["syncedLyrics"] as? String, !synced.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let parsed = parseLRC(synced, trackDuration: duration)
            if !parsed.isEmpty {
                let anyExact = parsed.contains(where: { $0.hasExactWordTiming })
                return (parsed, true, anyExact)
            }
        }
        if let plain = json["plainLyrics"] as? String, !plain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let rows = plain
                .components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
                .enumerated()
                .map { LyricLine(id: $0.offset, time: nil, endTime: nil, text: $0.element, words: [], hasExactWordTiming: false) }
            if !rows.isEmpty {
                return (rows, false, false)
            }
        }
        return nil
    }

    /// Parses standard LRC `[mm:ss.xx]` AND Enhanced LRC inline word tags `<mm:ss.xx>word`!
    /// For line-only LRC rows, synthesizes natural syllable-weighted word timings so every song gets smooth word-by-word sweep!
    nonisolated static func parseLRC(_ raw: String, trackDuration: Double = 0) -> [LyricLine] {
        struct RawRow {
            let time: Double
            let body: String
        }

        var rows: [RawRow] = []
        let linePattern = #"\[(\d{1,2}):(\d{2})(?:\.(\d{1,3}))?\](.*)"#
        guard let lineRegex = try? NSRegularExpression(pattern: linePattern) else { return [] }

        for line in raw.components(separatedBy: .newlines) {
            let nsLine = line as NSString
            let matches = lineRegex.matches(in: line, range: NSRange(location: 0, length: nsLine.length))
            guard let match = matches.first, match.numberOfRanges >= 5 else { continue }

            let mins = Double(nsLine.substring(with: match.range(at: 1))) ?? 0
            let secs = Double(nsLine.substring(with: match.range(at: 2))) ?? 0
            let fracStr = match.range(at: 3).location != NSNotFound ? nsLine.substring(with: match.range(at: 3)) : "0"
            let frac = (Double(fracStr) ?? 0) / pow(10.0, Double(fracStr.count))
            let body = nsLine.substring(with: match.range(at: 4)).trimmingCharacters(in: .whitespaces)
            guard !body.isEmpty else { continue }

            rows.append(RawRow(time: mins * 60.0 + secs + frac, body: body))
        }

        rows.sort { $0.time < $1.time }

        let wordTagPattern = #"<(\d{1,2}):(\d{2})(?:\.(\d{1,3}))?>([^<]*)"#
        let wordTagRegex = try? NSRegularExpression(pattern: wordTagPattern)

        var output: [LyricLine] = []
        for idx in rows.indices {
            let row = rows[idx]
            let nextStart: Double? = (idx + 1 < rows.count) ? rows[idx + 1].time : (trackDuration > row.time ? trackDuration : nil)

            // Check for Enhanced LRC inline `<mm:ss.xx>` word timestamps first!
            if let wordTagRegex, row.body.contains("<") {
                let nsBody = row.body as NSString
                let wMatches = wordTagRegex.matches(in: row.body, range: NSRange(location: 0, length: nsBody.length))
                if !wMatches.isEmpty {
                    var pieces: [(start: Double, text: String)] = []
                    for m in wMatches where m.numberOfRanges >= 5 {
                        let wm = Double(nsBody.substring(with: m.range(at: 1))) ?? 0
                        let ws = Double(nsBody.substring(with: m.range(at: 2))) ?? 0
                        let wfStr = m.range(at: 3).location != NSNotFound ? nsBody.substring(with: m.range(at: 3)) : "0"
                        let wf = (Double(wfStr) ?? 0) / pow(10.0, Double(wfStr.count))
                        let wt = nsBody.substring(with: m.range(at: 4))
                        if !wt.isEmpty {
                            pieces.append((wm * 60.0 + ws + wf, wt))
                        }
                    }
                    if !pieces.isEmpty {
                        var fullText = ""
                        var words: [LyricWord] = []
                        var cursor = 0
                        for i in pieces.indices {
                            let piece = pieces[i]
                            let wEnd: Double
                            if i + 1 < pieces.count {
                                wEnd = max(piece.start + 0.06, pieces[i + 1].start)
                            } else {
                                wEnd = max(piece.start + 0.28, min(nextStart ?? (piece.start + 0.5), piece.start + 0.9))
                            }
                            let len = (piece.text as NSString).length
                            fullText += piece.text
                            words.append(LyricWord(
                                text: piece.text,
                                rangeLocation: cursor,
                                rangeLength: len,
                                startTime: piece.start,
                                endTime: wEnd
                            ))
                            cursor += len
                        }
                        let cleanText = fullText.trimmingCharacters(in: .whitespaces)
                        if !cleanText.isEmpty {
                            output.append(LyricLine(
                                id: idx,
                                time: row.time,
                                endTime: words.last?.endTime ?? nextStart,
                                text: fullText,
                                words: words,
                                hasExactWordTiming: true
                            ))
                            continue
                        }
                    }
                }
            }

            // Standard line-level LRC -> synthesize natural syllable-weighted word timings!
            let words = estimateWordTimings(
                text: row.body,
                lineStart: row.time,
                explicitEnd: nil,
                nextLineStart: nextStart
            )
            output.append(LyricLine(
                id: idx,
                time: row.time,
                endTime: words.last?.endTime ?? nextStart,
                text: row.body,
                words: words,
                hasExactWordTiming: false
            ))
        }

        return output
    }

    /// Generates natural syllable-weighted per-word timestamps across a line when exact TTML/ELRC word tags
    /// are unavailable (e.g. indie songs only on LRCLIB or Apple "Line" sync).
    nonisolated static func estimateWordTimings(
        text: String,
        lineStart: Double,
        explicitEnd: Double?,
        nextLineStart: Double?
    ) -> [LyricWord] {
        guard let tokenRegex = try? NSRegularExpression(pattern: #"\S+\s*"#) else { return [] }
        let nsText = text as NSString
        let matches = tokenRegex.matches(in: text, range: NSRange(location: 0, length: nsText.length))
        guard !matches.isEmpty else { return [] }

        // Weight each word by letter length + subtle natural breath pause on commas/periods
        var weights: [Double] = []
        weights.reserveCapacity(matches.count)
        for m in matches {
            let rawToken = nsText.substring(with: m.range)
            let trimmed = rawToken.trimmingCharacters(in: .whitespaces)
            let letterCount = trimmed.unicodeScalars.filter { CharacterSet.letters.contains($0) || CharacterSet.decimalDigits.contains($0) }.count
            var w = max(1.0, 0.55 + Double(letterCount) * 0.22)
            if trimmed.hasSuffix(",") || trimmed.hasSuffix(";") {
                w += 0.55
            } else if trimmed.hasSuffix(".") || trimmed.hasSuffix("?") || trimmed.hasSuffix("!") {
                w += 0.70
            }
            weights.append(w)
        }

        let totalWeight = max(0.1, weights.reduce(0, +))

        // Estimate singing duration of the line (never crawl slowly over long 10s instrumental breaks!)
        let singingSpan: Double
        if let explicitEnd, explicitEnd > lineStart + 0.25 {
            singingSpan = explicitEnd - lineStart
        } else if let nextLineStart, nextLineStart > lineStart + 0.25 {
            let rawGap = nextLineStart - lineStart
            let naturalMax = max(1.5, Double(matches.count) * 0.44 + 0.55)
            singingSpan = min(rawGap * 0.92, naturalMax)
        } else {
            singingSpan = max(1.6, Double(matches.count) * 0.36)
        }

        var cursorTime = lineStart
        var words: [LyricWord] = []
        words.reserveCapacity(matches.count)
        for (i, m) in matches.enumerated() {
            let frac = weights[i] / totalWeight
            let dur = max(0.08, singingSpan * frac)
            let token = nsText.substring(with: m.range)
            words.append(LyricWord(
                text: token,
                rangeLocation: m.range.location,
                rangeLength: m.range.length,
                startTime: cursorTime,
                endTime: cursorTime + dur
            ))
            cursorTime += dur
        }
        return words
    }
}

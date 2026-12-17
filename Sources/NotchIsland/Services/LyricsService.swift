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
    let words: [LyricWord]  // Millisecond word/syllable timings (real TTML/ELRC/YRC or natural syllable-weighted)
    let hasExactWordTiming: Bool
}

/// Multi-provider consensus lyrics engine:
/// - Queries **LyricsPlus** (Apple Music TTML Word/Line), **LRCLIB** (Spotify/community LRC & Enhanced LRC),
///   and **NetEase** (YRC word-sync & LRC for indie/Asian/global catalog) IN PARALLEL.
/// - Enforces strict generic invariants on EVERY provider: title/qualifier identity, artist overlap,
///   track duration tolerance, monotonic non-zero timestamp validation (never treats `time=0` unsynced text as synced),
///   multi-timestamp `[mm:ss][mm:ss]` chorus expansion, credit-line stripping, and cross-provider completeness checks.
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

    private struct LyricsCandidate: Sendable {
        let provider: String
        let lines: [LyricLine]
        let synced: Bool
        let wordSynced: Bool
        let candidateDuration: Double?
        let titleMatchScore: Double
    }

    private struct CachedLyrics {
        let lines: [LyricLine]
        let synced: Bool
        let wordSynced: Bool
    }

    private var cache: [String: CachedLyrics] = [:]
    private var fetchTask: Task<Void, Never>?

    private init() {}

    func ensureLyrics(title: String, artist: String, duration: Double) {
        let resolved = Self.resolveQueryMetadata(rawTitle: title, rawArtist: artist)
        let cleanTitle = resolved.title
        let cleanArtist = resolved.artist
        guard !cleanTitle.isEmpty else {
            clear()
            return
        }

        let durBucket = duration > 10 ? Int(round(duration / 5.0) * 5.0) : 0
        let key = "\(cleanTitle.lowercased())|\(cleanArtist.lowercased())|\(durBucket)"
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
            // Query all 3 independent catalogs in parallel for maximum coverage & cross-validation!
            async let lpResult = Self.fetchFromLyricsPlus(title: cleanTitle, artist: cleanArtist, duration: duration)
            async let lrcResult = Self.fetchFromLRCLib(title: cleanTitle, artist: cleanArtist, duration: duration)
            async let neResult = Self.fetchFromNetEase(title: cleanTitle, artist: cleanArtist, duration: duration)

            let candidates = [await lpResult, await lrcResult, await neResult].compactMap { $0 }
            guard !Task.isCancelled, self.currentTrackKey == key else { return }

            let chosen = Self.selectBestCandidate(candidates, targetDuration: duration)
            self.cache[key] = chosen
            self.lines = chosen.lines
            self.isSynced = chosen.synced
            self.isWordSynced = chosen.wordSynced
            self.isLoading = false
            self.notFound = chosen.lines.isEmpty
        }
    }

    /// Exact audio-pipeline compensation (~100ms) so lines & words light up right ON the beat
    /// without jumping ahead of the vocals or lagging behind!
    nonisolated static let syncLeadSeconds: Double = 0.10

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
        // Plain unsynced fallback: smoothly advance proportionally through the song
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

    // MARK: - Generic Title / Artist Normalization & Strict Candidate Validation

    private nonisolated static let versionQualifiers: [String] = [
        "remix", "live", "instrumental", "karaoke", "acoustic",
        "sped up", "slowed", "reverb", "nightcore", "demo", "outro", "intro"
    ]

    private nonisolated static func resolveQueryMetadata(rawTitle: String, rawArtist: String) -> (title: String, artist: String) {
        let cleanedTitle = cleanSongTitle(rawTitle)
        let trimmedArtist = rawArtist.trimmingCharacters(in: .whitespacesAndNewlines)
        let isBrowserPlaceholder = trimmedArtist.isEmpty
            || trimmedArtist.caseInsensitiveCompare("Safari") == .orderedSame
            || trimmedArtist.caseInsensitiveCompare("Chrome") == .orderedSame
            || trimmedArtist.caseInsensitiveCompare("YouTube") == .orderedSame

        if isBrowserPlaceholder {
            // YouTube video titles often have "Artist - Song Title"
            for sep in [" - ", " – ", " — ", " | "] {
                let parts = cleanedTitle.components(separatedBy: sep)
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                if parts.count >= 2 {
                    return (parts[1], parts[0])
                }
            }
            return (cleanedTitle, "")
        }
        return (cleanedTitle, trimmedArtist)
    }

    private nonisolated static func cleanSongTitle(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let patterns = [
            #"\s*\(Official[^)]*\)"#,
            #"\s*\[Official[^\]]*\]"#,
            #"\s*\(Lyrics?[^)]*\)"#,
            #"\s*\[Lyrics?[^\]]*\]"#,
            #"\s*\(M/?V[^)]*\)"#,
            #"\s*\[M/?V[^\]]*\]"#,
            #"\s*\(Visualizer[^)]*\)"#,
            #"\s*\[Visualizer[^\]]*\]"#,
            #"\s*\(Audio[^)]*\)"#,
            #"\s*-\s*Official.*$"#
        ]
        for pat in patterns {
            s = s.replacingOccurrences(of: pat, with: "", options: [.regularExpression, .caseInsensitive])
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Strips `(feat. ...)`, `- Single`, diacritics, and punctuation for universal identity matching.
    private nonisolated static func coreNormalizedTitle(_ raw: String) -> String {
        var s = cleanSongTitle(raw)
        let stripFeat = [
            #"\s*\((?:feat\.?|ft\.?|with|prod\.?)[^)]*\)"#,
            #"\s*\[(?:feat\.?|ft\.?|with|prod\.?)[^\]]*\]"#,
            #"\s+(?:feat\.?|ft\.?)\s+.*$"#,
            #"\s*-\s*(?:Single|EP|Remastered.*)$"#
        ]
        for pat in stripFeat {
            s = s.replacingOccurrences(of: pat, with: "", options: [.regularExpression, .caseInsensitive])
        }
        return foldText(s)
    }

    private nonisolated static func foldText(_ raw: String) -> String {
        let lower = raw.lowercased()
            .replacingOccurrences(of: "đ", with: "d")
            .folding(options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive], locale: Locale(identifier: "vi"))
        let cleaned = lower.unicodeScalars.map { scalar -> Character in
            if CharacterSet.alphanumerics.contains(scalar) {
                return Character(scalar)
            }
            return " "
        }
        return String(cleaned)
            .components(separatedBy: .whitespaces)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private nonisolated static func containsQualifier(_ folded: String, _ qualifier: String) -> Bool {
        // `folded` uses single-space separated alphanumeric words; pad with spaces for whole-phrase matching.
        " \(folded) ".contains(" \(qualifier) ")
    }

    private nonisolated static func artistTokens(_ raw: String) -> [String] {
        let splitPattern = #"[,&/;|]+|\s+(?:feat\.?|ft\.?|x|va|và|with|and)\s+"#
        let replaced = raw.replacingOccurrences(of: splitPattern, with: ",", options: [.regularExpression, .caseInsensitive])
        return replaced
            .components(separatedBy: ",")
            .map { foldText($0) }
            .filter { $0.count >= 2 }
    }

    /// Generic identity & duration validator shared by ALL lyrics providers.
    /// Returns `nil` if the candidate is a wrong song, wrong edit/remix/outro, or wrong duration;
    /// otherwise returns a positive match confidence score.
    private nonisolated static func validateTrackIdentity(
        requestedTitle: String,
        requestedArtist: String,
        targetDuration: Double,
        candidateTitle: String,
        candidateArtist: String,
        candidateDuration: Double?
    ) -> Double? {
        let reqFullFolded = foldText(requestedTitle)
        let candFullFolded = foldText(candidateTitle)
        let reqCore = coreNormalizedTitle(requestedTitle)
        let candCore = coreNormalizedTitle(candidateTitle)
        guard !reqCore.isEmpty, !candCore.isEmpty else { return nil }

        // 1. Version qualifier mismatch check (never match "Outro", "Remix", "Live", "Instrumental" to studio original!)
        // Whole-word matching avoids false positives like "demo" inside "demons" or "live" inside "alive".
        for q in versionQualifiers {
            let reqHas = containsQualifier(reqFullFolded, q)
            let candHas = containsQualifier(candFullFolded, q)
            if reqHas != candHas {
                return nil
            }
        }

        // 2. Core title match check
        var score: Double = 0
        if reqCore == candCore {
            score += 60
        } else {
            let reqWords = Set(reqCore.components(separatedBy: " ").filter { !$0.isEmpty })
            let candWords = Set(candCore.components(separatedBy: " ").filter { !$0.isEmpty })
            let common = reqWords.intersection(candWords)
            if reqWords.isSubset(of: candWords) || candWords.isSubset(of: reqWords) {
                // Allow subtitle suffix like "Lan Cuoi (di ben em xot xa nguoi oi)" when primary words match
                let shorterCount = min(reqWords.count, candWords.count)
                guard shorterCount >= 1, Double(common.count) / Double(max(1, shorterCount)) >= 0.99 else { return nil }
                // Prevent a 1-word title matching an unrelated 6-word sentence unless prefix matches
                if shorterCount == 1 && max(reqWords.count, candWords.count) > 3 && !candCore.hasPrefix(reqCore) {
                    return nil
                }
                score += 38
            } else {
                let ratio = Double(common.count) / Double(max(reqWords.count, candWords.count))
                guard ratio >= 0.75 else { return nil }
                score += 24
            }
        }

        // 3. Artist overlap check (when requestedArtist is known)
        let reqArtists = artistTokens(requestedArtist)
        let candArtists = artistTokens(candidateArtist)
        if !reqArtists.isEmpty && !candArtists.isEmpty {
            var artistMatched = false
            for ra in reqArtists {
                for ca in candArtists {
                    if ra == ca || (min(ra.count, ca.count) >= 3 && (ca.contains(ra) || ra.contains(ca))) {
                        artistMatched = true
                        break
                    }
                }
                if artistMatched { break }
            }
            // Also check if artist was embedded inside candidateTitle (e.g. LRCLIB entries formatted "Artist - Title")
            if !artistMatched {
                for ra in reqArtists where ra.count >= 3 && candFullFolded.contains(ra) {
                    artistMatched = true
                    break
                }
            }
            guard artistMatched else { return nil }
            score += 40
        }

        // 4. Strict track duration check (reject 2:52 solo edit when playing 3:49 feat. version!)
        if targetDuration > 15, let candDur = candidateDuration, candDur > 5 {
            let diff = abs(candDur - targetDuration)
            if diff > 5.5 {
                return nil
            }
            score += max(0, 80.0 - diff * 14.0)
        }

        return score
    }

    /// Validates that a supposedly synced line list truly has advancing timestamps covering the song
    /// (prevents `type: None` all-zero timestamps or corrupt 1-timestamp stubs from EVER pretending to be synced!).
    private nonisolated static func hasValidSyncedTimestamps(_ lines: [LyricLine], targetDuration: Double) -> Bool {
        let times = lines.compactMap { $0.time }
        guard times.count >= 4 else { return false }
        let nonZeroCount = times.filter { $0 > 0.05 }.count
        guard nonZeroCount >= max(3, times.count / 2) else { return false }

        let firstT = times.first ?? 0
        let lastT = times.last ?? 0
        let span = lastT - firstT
        guard span >= 6.0 else { return false }

        // Ensure timestamps actually advance across multiple distinct moments
        let distinctBuckets = Set(times.map { Int(round($0 * 2.0)) })
        guard distinctBuckets.count >= min(4, max(3, times.count / 2)) else { return false }

        if targetDuration > 20 {
            // Last vocal line cannot occur way past the end of the track!
            if lastT > targetDuration + 5.0 { return false }
            // First vocal line cannot start in the last 15% of the track unless very short outro
            if firstT > targetDuration * 0.85 { return false }
        }
        return true
    }

    private nonisolated static func selectBestCandidate(
        _ candidates: [LyricsCandidate],
        targetDuration: Double
    ) -> CachedLyrics {
        let nonEmpty = candidates.filter { !$0.lines.isEmpty }
        guard !nonEmpty.isEmpty else {
            return CachedLyrics(lines: [], synced: false, wordSynced: false)
        }

        let syncedCands = nonEmpty.filter { $0.synced }
        if !syncedCands.isEmpty {
            let maxLines = syncedCands.map { $0.lines.count }.max() ?? 0
            let maxSpan: Double = syncedCands.map { cand in
                let ts = cand.lines.compactMap { $0.time }
                return (ts.last ?? 0) - (ts.first ?? 0)
            }.max() ?? 0

            let ranked = syncedCands.sorted { a, b in
                scoreFinalCandidate(a, maxLines: maxLines, maxSpan: maxSpan, targetDuration: targetDuration)
                    > scoreFinalCandidate(b, maxLines: maxLines, maxSpan: maxSpan, targetDuration: targetDuration)
            }
            if let winner = ranked.first {
                return CachedLyrics(lines: winner.lines, synced: true, wordSynced: winner.wordSynced)
            }
        }

        // Clean plain-lyrics fallback (with `time == nil` -> proportional scroll, NEVER jumps to bottom!)
        let bestPlain = nonEmpty.max { $0.lines.count < $1.lines.count }!
        let cleanPlainLines = bestPlain.lines.enumerated().map { idx, line in
            LyricLine(id: idx, time: nil, endTime: nil, text: line.text, words: [], hasExactWordTiming: false)
        }
        return CachedLyrics(lines: cleanPlainLines, synced: false, wordSynced: false)
    }

    private nonisolated static func scoreFinalCandidate(
        _ cand: LyricsCandidate,
        maxLines: Int,
        maxSpan: Double,
        targetDuration: Double
    ) -> Double {
        var score = cand.titleMatchScore + 500.0
        let ts = cand.lines.compactMap { $0.time }
        let span = max(0, (ts.last ?? 0) - (ts.first ?? 0))

        // Heavy penalty if this candidate is severely truncated compared to another valid synced provider!
        if maxLines >= 14 && cand.lines.count * 100 < maxLines * 58 {
            score -= 400
        }
        if maxSpan >= 40.0 && span < maxSpan * 0.58 {
            score -= 400
        }

        if cand.wordSynced {
            score += 115
        }
        score += min(65.0, span * 0.30)
        score += min(35.0, Double(cand.lines.count) * 0.45)

        if targetDuration > 15, let d = cand.candidateDuration {
            score += max(0, 50.0 - abs(d - targetDuration) * 10.0)
        }
        if cand.provider == "lyricsplus" || cand.provider == "lrclib" {
            score += 8
        }
        return score
    }

    /// Filters non-vocal composer/producer/lyricist credit lines at top/bottom of LRC files.
    private nonisolated static func isMetadataCreditLine(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        let creditPrefixes = [
            "作词", "作詞", "作曲", "编曲", "編曲", "制作人", "製作人", "混音", "母带", "母帶",
            "录音", "錄音", "和声", "和聲", "吉他", "贝斯", "鼓", "出品", "监制", "監製",
            "演唱", "词：", "词:", "曲：", "曲:", "编：", "编:", "op:", "op :", "sp:", "sp :",
            "lyrics by", "lyricist:", "composed by", "composer:", "arranged by", "arranger:",
            "produced by", "producer:", "mixed by", "mastered by", "mix & master"
        ]
        let lower = trimmed.lowercased()
        for prefix in creditPrefixes {
            if lower.hasPrefix(prefix) {
                return true
            }
        }
        return false
    }

    // MARK: - Provider 1: LyricsPlus (Apple Music Word/Syllable TTML JSON)

    private nonisolated static func fetchFromLyricsPlus(
        title: String,
        artist: String,
        duration: Double
    ) async -> LyricsCandidate? {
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
                URLQueryItem(name: "source", value: "apple,lyricsplus,musixmatch-word,musixmatch,spotify")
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

            let syncType = (json["type"] as? String)?.lowercased() ?? ""
            let meta = json["metadata"] as? [String: Any]
            let metaTitle = (meta?["title"] as? String) ?? title
            let metaArtist = (meta?["artist"] as? String) ?? artist
            let metaDur = parseDurationSeconds(meta?["totalDuration"] ?? meta?["duration"])

            guard let matchScore = validateTrackIdentity(
                requestedTitle: title,
                requestedArtist: artist,
                targetDuration: duration,
                candidateTitle: metaTitle,
                candidateArtist: metaArtist,
                candidateDuration: metaDur
            ) else {
                continue
            }

            if let parsed = parseLyricsPlus(rawLines: rawLines, syncType: syncType, trackDuration: duration) {
                return LyricsCandidate(
                    provider: "lyricsplus",
                    lines: parsed.lines,
                    synced: parsed.synced,
                    wordSynced: parsed.wordSynced,
                    candidateDuration: metaDur,
                    titleMatchScore: matchScore
                )
            }
        }
        return nil
    }

    private nonisolated static func parseDurationSeconds(_ raw: Any?) -> Double? {
        if let num = raw as? NSNumber {
            let v = num.doubleValue
            return v > 1000 ? v / 1000.0 : v
        }
        guard let str = (raw as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !str.isEmpty else {
            return nil
        }
        if let direct = Double(str) {
            return direct > 1000 ? direct / 1000.0 : direct
        }
        let parts = str.components(separatedBy: ":")
        if parts.count == 2, let m = Double(parts[0]), let s = Double(parts[1]) {
            return m * 60.0 + s
        }
        if parts.count == 3, let h = Double(parts[0]), let m = Double(parts[1]), let s = Double(parts[2]) {
            return h * 3600.0 + m * 60.0 + s
        }
        return nil
    }

    private nonisolated static func parseLyricsPlus(
        rawLines: [[String: Any]],
        syncType: String,
        trackDuration: Double
    ) -> (lines: [LyricLine], synced: Bool, wordSynced: Bool)? {
        // CRITICAL: Apple Music returns `type: "None"` with `time: 0` on every line for unsynced plain lyrics!
        // Never treat `type == "none"` as synced!
        if syncType == "none" {
            let plainRows = rawLines.compactMap { item -> String? in
                let t = (item["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                return (!t.isEmpty && !isMetadataCreditLine(t)) ? t : nil
            }
            guard !plainRows.isEmpty else { return nil }
            let mapped = plainRows.enumerated().map {
                LyricLine(id: $0.offset, time: nil, endTime: nil, text: $0.element, words: [], hasExactWordTiming: false)
            }
            return (mapped, false, false)
        }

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
                guard !trimmed.isEmpty, !isMetadataCreditLine(trimmed), !parsedWords.isEmpty else { continue }
                anyExactWords = true
                let finalEnd = max(endSec ?? 0, parsedWords.last?.endTime ?? (startSec + 1.0))
                entries.append(RawEntry(
                    startSec: parsedWords.first?.startTime ?? startSec,
                    endSec: finalEnd,
                    text: builtText,
                    words: parsedWords,
                    exactWords: true
                ))
            } else if let text = (item["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !text.isEmpty,
                      !isMetadataCreditLine(text) {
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

        // Verify timestamps truly advance (if all timestamps were 0, fall back to plain unsynced!)
        if !hasValidSyncedTimestamps(output, targetDuration: trackDuration) {
            let plainFallback = output.enumerated().map {
                LyricLine(id: $0.offset, time: nil, endTime: nil, text: $0.element.text, words: [], hasExactWordTiming: false)
            }
            return (plainFallback, false, false)
        }

        return (output, true, anyExactWords)
    }

    // MARK: - Provider 2: LRCLIB (Synced LRC + Enhanced LRC `<mm:ss.xx>` + Plain Fallback)

    private nonisolated static func fetchFromLRCLib(
        title: String,
        artist: String,
        duration: Double
    ) async -> LyricsCandidate? {
        var bestPlain: LyricsCandidate? = nil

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
            if let url = comps?.url,
               let cand = await requestAndParseLRCLibSingle(url: url, reqTitle: title, reqArtist: artist, duration: duration) {
                if cand.synced { return cand }
                bestPlain = cand
            }
        }

        var searchComps = URLComponents(string: "https://lrclib.net/api/search")
        let query = [title, artist].filter { !$0.isEmpty }.joined(separator: " ")
        searchComps?.queryItems = [URLQueryItem(name: "q", value: query)]
        if let url = searchComps?.url,
           let cand = await requestAndParseLRCLibSearch(url: url, reqTitle: title, reqArtist: artist, duration: duration) {
            if cand.synced { return cand }
            if bestPlain == nil { bestPlain = cand }
        }

        return bestPlain
    }

    private nonisolated static func requestAndParseLRCLibSingle(
        url: URL,
        reqTitle: String,
        reqArtist: String,
        duration: Double
    ) async -> LyricsCandidate? {
        var req = URLRequest(url: url)
        req.timeoutInterval = 5.0
        req.setValue("Luma/1.0 (macOS)", forHTTPHeaderField: "User-Agent")
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse, http.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return buildLRCLibCandidate(from: json, reqTitle: reqTitle, reqArtist: reqArtist, targetDuration: duration)
    }

    private nonisolated static func requestAndParseLRCLibSearch(
        url: URL,
        reqTitle: String,
        reqArtist: String,
        duration: Double
    ) async -> LyricsCandidate? {
        var req = URLRequest(url: url)
        req.timeoutInterval = 5.0
        req.setValue("Luma/1.0 (macOS)", forHTTPHeaderField: "User-Agent")
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse, http.statusCode == 200,
              let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]],
              !arr.isEmpty else {
            return nil
        }

        let valid = arr.compactMap {
            buildLRCLibCandidate(from: $0, reqTitle: reqTitle, reqArtist: reqArtist, targetDuration: duration)
        }
        guard !valid.isEmpty else { return nil }

        let syncedValid = valid.filter { $0.synced }
        if !syncedValid.isEmpty {
            return syncedValid.max { a, b in
                (a.titleMatchScore + Double(a.lines.count) * 0.5 + (a.wordSynced ? 80 : 0))
                    < (b.titleMatchScore + Double(b.lines.count) * 0.5 + (b.wordSynced ? 80 : 0))
            }
        }
        return valid.max { $0.titleMatchScore < $1.titleMatchScore }
    }

    private nonisolated static func buildLRCLibCandidate(
        from json: [String: Any],
        reqTitle: String,
        reqArtist: String,
        targetDuration: Double
    ) -> LyricsCandidate? {
        let candTitle = (json["trackName"] as? String) ?? (json["name"] as? String) ?? ""
        let candArtist = (json["artistName"] as? String) ?? ""
        let candDur = (json["duration"] as? NSNumber)?.doubleValue

        guard let matchScore = validateTrackIdentity(
            requestedTitle: reqTitle,
            requestedArtist: reqArtist,
            targetDuration: targetDuration,
            candidateTitle: candTitle,
            candidateArtist: candArtist,
            candidateDuration: candDur
        ) else {
            return nil
        }

        if let synced = json["syncedLyrics"] as? String, !synced.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let parsed = parseLRC(synced, trackDuration: targetDuration)
            if hasValidSyncedTimestamps(parsed, targetDuration: targetDuration) {
                let anyExact = parsed.contains(where: { $0.hasExactWordTiming })
                return LyricsCandidate(
                    provider: "lrclib",
                    lines: parsed,
                    synced: true,
                    wordSynced: anyExact,
                    candidateDuration: candDur,
                    titleMatchScore: matchScore
                )
            }
        }

        if let plain = json["plainLyrics"] as? String, !plain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let rows = plain
                .components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty && !isMetadataCreditLine($0) }
                .enumerated()
                .map { LyricLine(id: $0.offset, time: nil, endTime: nil, text: $0.element, words: [], hasExactWordTiming: false) }
            if !rows.isEmpty {
                return LyricsCandidate(
                    provider: "lrclib",
                    lines: rows,
                    synced: false,
                    wordSynced: false,
                    candidateDuration: candDur,
                    titleMatchScore: matchScore
                )
            }
        }
        return nil
    }

    // MARK: - Provider 3: NetEase Cloud Music Public Catalog (YRC Word-Sync + Millisecond LRC)

    private nonisolated static func fetchFromNetEase(
        title: String,
        artist: String,
        duration: Double
    ) async -> LyricsCandidate? {
        let query = [title, artist].filter { !$0.isEmpty }.joined(separator: " ")
        guard !query.isEmpty else { return nil }

        // NetEase frequently returns unrelated catalog results when requests reuse a pooled HTTP/2
        // connection or use a bare UA. An ephemeral per-lookup session (fresh connection + Safari UA)
        // makes search deterministic.
        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.httpShouldSetCookies = false
        sessionConfig.urlCache = nil
        sessionConfig.httpMaximumConnectionsPerHost = 1
        let session = URLSession(configuration: sessionConfig)
        defer { session.invalidateAndCancel() }
        let browserUA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"

        var searchComps = URLComponents(string: "https://music.163.com/api/search/get")
        searchComps?.queryItems = [
            URLQueryItem(name: "s", value: query),
            URLQueryItem(name: "type", value: "1"),
            URLQueryItem(name: "limit", value: "8"),
            URLQueryItem(name: "offset", value: "0")
        ]
        guard let searchURL = searchComps?.url else { return nil }

        var searchReq = URLRequest(url: searchURL)
        searchReq.timeoutInterval = 4.5
        searchReq.setValue("https://music.163.com", forHTTPHeaderField: "Referer")
        searchReq.setValue(browserUA, forHTTPHeaderField: "User-Agent")

        guard let (sData, sResp) = try? await session.data(for: searchReq),
              let sHttp = sResp as? HTTPURLResponse, sHttp.statusCode == 200,
              let sJson = try? JSONSerialization.jsonObject(with: sData) as? [String: Any],
              let resultObj = sJson["result"] as? [String: Any],
              let songs = resultObj["songs"] as? [[String: Any]], !songs.isEmpty else {
            return nil
        }

        struct MatchedSong {
            let id: Int
            let durationSec: Double?
            let score: Double
        }

        var matchedSongs: [MatchedSong] = []
        for song in songs {
            guard let songID = (song["id"] as? NSNumber)?.intValue else { continue }
            let sName = (song["name"] as? String) ?? ""
            let artistsArr = (song["artists"] as? [[String: Any]]) ?? []
            let sArtist = artistsArr.compactMap { $0["name"] as? String }.joined(separator: ", ")
            let sDurMs = (song["duration"] as? NSNumber)?.doubleValue
            let sDurSec = (sDurMs != nil && sDurMs! > 0) ? (sDurMs! / 1000.0) : nil

            if let score = validateTrackIdentity(
                requestedTitle: title,
                requestedArtist: artist,
                targetDuration: duration,
                candidateTitle: sName,
                candidateArtist: sArtist,
                candidateDuration: sDurSec
            ) {
                matchedSongs.append(MatchedSong(id: songID, durationSec: sDurSec, score: score))
            }
        }

        matchedSongs.sort { $0.score > $1.score }
        for cand in matchedSongs.prefix(2) {
            guard let lrcURL = URL(string: "https://music.163.com/api/song/lyric?id=\(cand.id)&lv=1&yv=1") else { continue }
            var lrcReq = URLRequest(url: lrcURL)
            lrcReq.timeoutInterval = 4.5
            lrcReq.setValue("https://music.163.com", forHTTPHeaderField: "Referer")
            lrcReq.setValue(browserUA, forHTTPHeaderField: "User-Agent")

            guard let (lData, lResp) = try? await session.data(for: lrcReq),
                  let lHttp = lResp as? HTTPURLResponse, lHttp.statusCode == 200,
                  let lJson = try? JSONSerialization.jsonObject(with: lData) as? [String: Any] else {
                continue
            }

            // 1. Check NetEase YRC word-by-word karaoke format first!
            if let yrcObj = lJson["yrc"] as? [String: Any],
               let yrcRaw = yrcObj["lyric"] as? String,
               !yrcRaw.isEmpty {
                let yrcLines = parseNetEaseYRC(yrcRaw)
                if hasValidSyncedTimestamps(yrcLines, targetDuration: duration) {
                    return LyricsCandidate(
                        provider: "netease",
                        lines: yrcLines,
                        synced: true,
                        wordSynced: true,
                        candidateDuration: cand.durationSec,
                        titleMatchScore: cand.score
                    )
                }
            }

            // 2. Standard millisecond LRC
            if let lrcObj = lJson["lrc"] as? [String: Any],
               let lrcRaw = lrcObj["lyric"] as? String,
               !lrcRaw.isEmpty {
                let lrcLines = parseLRC(lrcRaw, trackDuration: duration)
                if hasValidSyncedTimestamps(lrcLines, targetDuration: duration) {
                    return LyricsCandidate(
                        provider: "netease",
                        lines: lrcLines,
                        synced: true,
                        wordSynced: lrcLines.contains(where: { $0.hasExactWordTiming }),
                        candidateDuration: cand.durationSec,
                        titleMatchScore: cand.score
                    )
                }
            }
        }
        return nil
    }

    /// Parses NetEase YRC word-by-word karaoke lines: `[lineStartMs,lineDurMs](wordStartMs,wordDurMs,0)word...`
    private nonisolated static func parseNetEaseYRC(_ raw: String) -> [LyricLine] {
        let headerRegex = try? NSRegularExpression(pattern: #"^\[(\d+),(\d+)\](.*)$"#)
        let wordRegex = try? NSRegularExpression(pattern: #"\((\d+),(\d+),\d+\)([^\(]*)"#)
        guard let headerRegex, let wordRegex else { return [] }

        var output: [LyricLine] = []
        for rawLine in raw.components(separatedBy: .newlines) {
            let trimmedLine = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmedLine.hasPrefix("[") else { continue }
            let nsLine = trimmedLine as NSString
            guard let hMatch = headerRegex.firstMatch(in: trimmedLine, range: NSRange(location: 0, length: nsLine.length)),
                  hMatch.numberOfRanges >= 4 else { continue }

            let lineStartMs = Double(nsLine.substring(with: hMatch.range(at: 1))) ?? 0
            let lineDurMs = Double(nsLine.substring(with: hMatch.range(at: 2))) ?? 0
            let body = nsLine.substring(with: hMatch.range(at: 3))
            let nsBody = body as NSString
            let wMatches = wordRegex.matches(in: body, range: NSRange(location: 0, length: nsBody.length))
            guard !wMatches.isEmpty else { continue }

            var builtText = ""
            var words: [LyricWord] = []
            var cursor = 0
            for wm in wMatches where wm.numberOfRanges >= 4 {
                let wStartMs = Double(nsBody.substring(with: wm.range(at: 1))) ?? lineStartMs
                let wDurMs = Double(nsBody.substring(with: wm.range(at: 2))) ?? 100
                let piece = nsBody.substring(with: wm.range(at: 3))
                guard !piece.isEmpty else { continue }
                let len = (piece as NSString).length
                let wStart = wStartMs / 1000.0
                let wEnd = max(wStart + 0.05, wStart + max(wDurMs, 50) / 1000.0)
                builtText += piece
                words.append(LyricWord(
                    text: piece,
                    rangeLocation: cursor,
                    rangeLength: len,
                    startTime: wStart,
                    endTime: wEnd
                ))
                cursor += len
            }

            let clean = builtText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty, !isMetadataCreditLine(clean), !words.isEmpty else { continue }
            let startSec = words.first?.startTime ?? (lineStartMs / 1000.0)
            let endSec = max((lineStartMs + lineDurMs) / 1000.0, words.last?.endTime ?? (startSec + 1.0))
            output.append(LyricLine(
                id: output.count,
                time: startSec,
                endTime: endSec,
                text: builtText,
                words: words,
                hasExactWordTiming: true
            ))
        }
        return output
    }

    // MARK: - Standard LRC & Enhanced LRC Parser (Multi-Tag `[mm:ss][mm:ss]` + Credit Stripping)

    nonisolated static func parseLRC(_ raw: String, trackDuration: Double = 0) -> [LyricLine] {
        struct RawRow {
            let time: Double
            let body: String
        }

        var rows: [RawRow] = []
        let tagPattern = #"\[(\d{1,2}):(\d{2})(?:[\.:](\d{1,3}))?\]"#
        guard let tagRegex = try? NSRegularExpression(pattern: tagPattern) else { return [] }

        for line in raw.components(separatedBy: .newlines) {
            let nsLine = line as NSString
            let matches = tagRegex.matches(in: line, range: NSRange(location: 0, length: nsLine.length))
            guard !matches.isEmpty else { continue }

            // Collect ALL leading `[mm:ss.xx]` timestamps on this line (supports compressed repeated choruses!)
            var timestamps: [Double] = []
            var bodyStartIndex = 0
            for m in matches {
                if m.range.location == bodyStartIndex {
                    let mins = Double(nsLine.substring(with: m.range(at: 1))) ?? 0
                    let secs = Double(nsLine.substring(with: m.range(at: 2))) ?? 0
                    let fracStr = m.range(at: 3).location != NSNotFound ? nsLine.substring(with: m.range(at: 3)) : "0"
                    let frac = (Double(fracStr) ?? 0) / pow(10.0, Double(fracStr.count))
                    timestamps.append(mins * 60.0 + secs + frac)
                    bodyStartIndex = m.range.location + m.range.length
                } else {
                    break
                }
            }

            guard !timestamps.isEmpty, bodyStartIndex <= nsLine.length else { continue }
            let body = nsLine.substring(from: bodyStartIndex).trimmingCharacters(in: .whitespaces)
            guard !body.isEmpty, !isMetadataCreditLine(body) else { continue }

            for ts in timestamps {
                rows.append(RawRow(time: ts, body: body))
            }
        }

        rows.sort { $0.time < $1.time }

        let wordTagPattern = #"<(\d{1,2}):(\d{2})(?:[\.:](\d{1,3}))?>([^<]*)"#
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
                        if !cleanText.isEmpty, !isMetadataCreditLine(cleanText) {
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

    /// Generates natural syllable-weighted per-word timestamps across a line when exact TTML/ELRC/YRC word tags
    /// are unavailable (e.g. standard line-synced LRC).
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

        let singingSpan: Double
        if let explicitEnd, explicitEnd > lineStart + 0.25 {
            singingSpan = explicitEnd - lineStart
        } else if let nextLineStart, nextLineStart > lineStart + 0.25 {
            let rawGap = nextLineStart - lineStart
            let naturalMax = max(1.2, Double(matches.count) * 0.33 + 0.30)
            singingSpan = min(rawGap * 0.86, naturalMax)
        } else {
            singingSpan = max(1.3, Double(matches.count) * 0.28)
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

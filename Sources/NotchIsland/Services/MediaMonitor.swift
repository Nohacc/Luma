import AppKit
import Foundation
import Observation
import SwiftUI

private enum AsyncOSAScript {
    static func run(_ source: String) async -> (output: String?, failed: Bool) {
        await withCheckedContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            process.arguments = ["-e", source]

            let outPipe = Pipe()
            let errPipe = Pipe()
            process.standardOutput = outPipe
            process.standardError = errPipe

            process.terminationHandler = { proc in
                let data = outPipe.fileHandleForReading.readDataToEndOfFile()
                let str = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
                continuation.resume(returning: (str, proc.terminationStatus != 0))
            }

            do {
                try process.run()
            } catch {
                continuation.resume(returning: (nil, true))
            }
        }
    }
}

@MainActor
@Observable
final class MediaMonitor {
    static let shared = MediaMonitor()

    private struct CachedSourceSnapshot {
        var state: MediaState
        var artwork: NSImage?
        var accentColor: Color
    }

    var state = MediaState()
    var preferredSource: MediaSource? = nil
    var artworkImage: NSImage? = nil
    var artworkAccentColor: Color = Color(red: 0.20, green: 0.86, blue: 0.48)
    var availableSources: [MediaSource] = [.spotify, .youtubeSafari]
    var safariJSBlocked: Bool = false
    var chromeJSBlocked: Bool = false
    var isScrubbing: Bool = false

    private var sourceCache: [MediaSource: CachedSourceSnapshot] = [:]
    private var cachedSpotifyState: MediaState? = nil
    private var spotifyTrackArtworkCache: [String: String] = [:]
    private var imageCache: [String: (image: NSImage, accent: Color)] = [:]
    private var spotifyObserver: NSObjectProtocol?
    private var pollTimer: Timer?
    private var progressTimer: Timer?
    private var lastArtworkURL: String? = nil
    private var isFetching = false
    private var pendingForceRefresh = false
    private var selectionGeneration: Int = 0

    private init() {
        setupSpotifyDistributedObserver()
        startTimers()
        Task { await refreshAll(force: true) }
    }

    private func setupSpotifyDistributedObserver() {
        spotifyObserver = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.spotify.client.PlaybackStateChanged"),
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let info = notification.userInfo
            let playerState = info?["Player State"] as? String
            let name = info?["Name"] as? String
            let artist = info?["Artist"] as? String
            let trackID = info?["Track ID"] as? String
            let durationRaw = (info?["Duration"] as? NSNumber)?.doubleValue
            let positionSec = (info?["Playback Position"] as? NSNumber)?.doubleValue

            Task { @MainActor [weak self] in
                self?.handleSpotifyNotification(
                    playerState: playerState,
                    name: name,
                    artist: artist,
                    trackID: trackID,
                    durationRaw: durationRaw,
                    positionSec: positionSec
                )
            }
        }
    }

    private func handleSpotifyNotification(
        playerState: String?,
        name: String?,
        artist: String?,
        trackID: String?,
        durationRaw: Double?,
        positionSec: Double?
    ) {
        let lowerState = (playerState ?? "").lowercased()
        if lowerState == "stopped" {
            cachedSpotifyState = nil
            Task { await refreshAll(force: true) }
            return
        }

        let isPlaying = (lowerState == "playing")
        var dur = durationRaw ?? cachedSpotifyState?.duration ?? 0
        if dur > 36000 { dur /= 1000.0 }

        var next = cachedSpotifyState ?? MediaState(source: .spotify)
        next.source = .spotify
        if let name, !name.isEmpty { next.title = name }
        if let artist { next.subtitle = artist }
        next.isPlaying = isPlaying
        if dur > 0 { next.duration = dur }
        if let positionSec { next.position = positionSec }
        next.hasActiveTrack = !next.title.isEmpty

        if let trackID, let cachedArt = spotifyTrackArtworkCache[trackID] {
            next.artworkURL = cachedArt
        }

        cachedSpotifyState = next

        // Only auto-switch to Spotify if user hasn't manually pinned another active source
        if isPlaying && next.hasActiveTrack {
            let shouldTakeOver = (preferredSource == nil || preferredSource == .spotify)
            if shouldTakeOver {
                withAnimation(.spring(response: 0.30, dampingFraction: 0.85)) {
                    self.state = next
                }
            }
            if !availableSources.contains(.spotify) {
                availableSources.insert(.spotify, at: 0)
            }
        } else if self.state.source == .spotify && next.hasActiveTrack {
            self.state = next
            if !isPlaying, let otherPlaying = sourceCache.values.first(where: { $0.state.source != .spotify && $0.state.isPlaying && $0.state.hasActiveTrack }) {
                preferredSource = nil
                withAnimation(.spring(response: 0.32, dampingFraction: 0.85)) {
                    self.state = otherPlaying.state
                    self.artworkImage = otherPlaying.artwork
                    self.artworkAccentColor = otherPlaying.accentColor
                    self.lastArtworkURL = otherPlaying.state.artworkURL
                }
            }
        }

        // Fetch Spotify artwork via public oEmbed (zero permissions needed!) + fallback AppleScript
        Task {
            if let trackID {
                await resolveSpotifyArtworkViaOEmbed(trackID: trackID)
            }
            await refreshSpotifyMetadataOnly()
        }
    }

    private func resolveSpotifyArtworkViaOEmbed(trackID: String) async {
        if let cached = spotifyTrackArtworkCache[trackID] {
            if self.state.source == .spotify {
                self.state.artworkURL = cached
                await loadArtworkIfNeeded(urlString: cached)
            }
            return
        }

        guard let cleanID = Self.extractSpotifyTrackId(from: trackID) else { return }
        guard let url = URL(string: "https://open.spotify.com/oembed?url=https://open.spotify.com/track/\(cleanID)") else { return }

        do {
            let (data, _) = try await URLSession.shared.data(from: url)
            if let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
               let thumb = json["thumbnail_url"] as? String, !thumb.isEmpty {
                spotifyTrackArtworkCache[trackID] = thumb
                cachedSpotifyState?.artworkURL = thumb
                if self.state.source == .spotify {
                    self.state.artworkURL = thumb
                    await loadArtworkIfNeeded(urlString: thumb)
                }
            }
        } catch {
            // Fall through to AppleScript fallback
        }
    }

    private static func extractSpotifyTrackId(from raw: String) -> String? {
        // Handles "spotify:track:4cOdK2wGLETKBW3PvgPWqT" or "https://open.spotify.com/track/..."
        if raw.contains("spotify:track:") {
            return raw.components(separatedBy: "spotify:track:").last?.components(separatedBy: "?").first
        }
        if raw.contains("/track/") {
            return raw.components(separatedBy: "/track/").last?.components(separatedBy: "?").first
        }
        return nil
    }

    private func refreshSpotifyMetadataOnly() async {
        if let fetched = await Self.fetchSpotifyState() {
            var merged = fetched
            if merged.artworkURL == nil, let cachedArt = cachedSpotifyState?.artworkURL {
                merged.artworkURL = cachedArt
            }
            self.cachedSpotifyState = merged
            if self.state.source == .spotify || merged.isPlaying {
                self.state = merged
                await loadArtworkIfNeeded(urlString: merged.artworkURL)
            }
        }
    }

    private func startTimers() {
        // Fast 1.2s async poll so YouTube Home <-> Video changes react nearly instantly
        pollTimer = Timer.scheduledTimer(withTimeInterval: 1.2, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.refreshAll(force: false)
            }
        }

        // Smooth 4Hz progress glide (paused immediately while user is scrubbing)
        progressTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.isScrubbing, self.state.isPlaying, self.state.duration > 0 else { return }
                self.state.position = min(self.state.position + 0.25, self.state.duration)
            }
        }
    }

    func displayLabel(for source: MediaSource) -> String {
        switch source {
        case .spotify:
            return "Spotify"
        case .youtubeSafari:
            return availableSources.contains(.youtubeChrome) ? "YT · Safari" : "YouTube"
        case .youtubeChrome:
            return availableSources.contains(.youtubeSafari) ? "YT · Chrome" : "YouTube"
        }
    }

    func isSourceSelectable(_ source: MediaSource) -> Bool {
        if let snap = sourceCache[source], snap.state.hasActiveTrack {
            return true
        }
        if source == .spotify, let cached = cachedSpotifyState, cached.hasActiveTrack {
            return true
        }
        return false
    }

    func selectSource(_ source: MediaSource) {
        guard isSourceSelectable(source) else { return }
        selectionGeneration += 1
        preferredSource = source

        // Instant zero-latency swap from per-source cache with smooth spring transition!
        if let snap = sourceCache[source], snap.state.hasActiveTrack {
            withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                self.state = snap.state
                self.artworkImage = snap.artwork
                self.artworkAccentColor = snap.accentColor
                self.lastArtworkURL = snap.state.artworkURL
            }
        } else if source == .spotify, let cached = cachedSpotifyState, cached.hasActiveTrack {
            withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                self.state = cached
            }
        } else {
            // Immediately reflect chosen source pill even before first metadata fetch returns
            withAnimation(.spring(response: 0.26, dampingFraction: 0.86)) {
                self.state.source = source
            }
        }

        // Wait 260ms so background osascript never competes with the visual switch animation,
        // and guarantee a fresh sync even if an older poll was in-flight!
        let gen = selectionGeneration
        Task {
            try? await Task.sleep(for: .milliseconds(260))
            guard self.selectionGeneration == gen else { return }
            await refreshAll(force: true)
        }
    }

    func togglePlayPause() {
        let source = state.source
        let wasPlaying = state.isPlaying
        if state.hasActiveTrack {
            state.isPlaying.toggle()
            if var snap = sourceCache[source] {
                snap.state.isPlaying = state.isPlaying
                sourceCache[source] = snap
            }
        }

        Task {
            switch source {
            case .spotify:
                let res = await AsyncOSAScript.run(#"tell application "Spotify" to playpause"#)
                if res.failed { Self.sendSystemMediaKey(Self.NX_KEYTYPE_PLAY) }
            case .youtubeSafari:
                if safariJSBlocked {
                    Self.sendSystemMediaKey(Self.NX_KEYTYPE_PLAY)
                } else {
                    let res = await AsyncOSAScript.run(Self.safariYouTubeControlScript(action: "toggle"))
                    if res.failed { Self.sendSystemMediaKey(Self.NX_KEYTYPE_PLAY) }
                }
            case .youtubeChrome:
                if chromeJSBlocked {
                    Self.sendSystemMediaKey(Self.NX_KEYTYPE_PLAY)
                } else {
                    let res = await AsyncOSAScript.run(Self.chromeYouTubeControlScript(action: "toggle"))
                    if res.failed { Self.sendSystemMediaKey(Self.NX_KEYTYPE_PLAY) }
                }
            }
            try? await Task.sleep(for: .milliseconds(220))
            // If we just paused the active source, release manual lock so another playing source
            // smoothly hands off into view!
            if wasPlaying {
                self.preferredSource = nil
                if let other = self.sourceCache.values.first(where: { $0.state.source != source && $0.state.isPlaying && $0.state.hasActiveTrack }) {
                    withAnimation(.spring(response: 0.34, dampingFraction: 0.84)) {
                        self.state = other.state
                        self.artworkImage = other.artwork
                        self.artworkAccentColor = other.accentColor
                        self.lastArtworkURL = other.state.artworkURL
                    }
                }
            }
            await refreshAll(force: true)
        }
    }

    func nextTrack() {
        let source = state.source
        Task {
            switch source {
            case .spotify:
                let res = await AsyncOSAScript.run(#"tell application "Spotify" to next track"#)
                if res.failed { Self.sendSystemMediaKey(Self.NX_KEYTYPE_NEXT) }
            case .youtubeSafari:
                if safariJSBlocked {
                    Self.sendSystemMediaKey(Self.NX_KEYTYPE_NEXT)
                } else {
                    _ = await AsyncOSAScript.run(Self.safariYouTubeControlScript(action: "next"))
                }
            case .youtubeChrome:
                if chromeJSBlocked {
                    Self.sendSystemMediaKey(Self.NX_KEYTYPE_NEXT)
                } else {
                    _ = await AsyncOSAScript.run(Self.chromeYouTubeControlScript(action: "next"))
                }
            }
            try? await Task.sleep(for: .milliseconds(280))
            await refreshAll(force: true)
        }
    }

    func previousTrack() {
        let source = state.source
        Task {
            switch source {
            case .spotify:
                let res = await AsyncOSAScript.run(#"tell application "Spotify" to previous track"#)
                if res.failed { Self.sendSystemMediaKey(Self.NX_KEYTYPE_PREVIOUS) }
            case .youtubeSafari:
                if safariJSBlocked {
                    Self.sendSystemMediaKey(Self.NX_KEYTYPE_PREVIOUS)
                } else {
                    _ = await AsyncOSAScript.run(Self.safariYouTubeControlScript(action: "prev"))
                }
            case .youtubeChrome:
                if chromeJSBlocked {
                    Self.sendSystemMediaKey(Self.NX_KEYTYPE_PREVIOUS)
                } else {
                    _ = await AsyncOSAScript.run(Self.chromeYouTubeControlScript(action: "prev"))
                }
            }
            try? await Task.sleep(for: .milliseconds(280))
            await refreshAll(force: true)
        }
    }

    func seek(to fraction: Double) {
        guard state.duration > 0 else { return }
        let targetSec = max(0, min(state.duration, fraction * state.duration))
        state.position = targetSec
        let source = state.source
        Task {
            switch source {
            case .spotify:
                _ = await AsyncOSAScript.run("tell application \"Spotify\" to set player position to \(targetSec)")
            case .youtubeSafari:
                _ = await AsyncOSAScript.run(Self.safariYouTubeSeekScript(seconds: targetSec))
            case .youtubeChrome:
                _ = await AsyncOSAScript.run(Self.chromeYouTubeSeekScript(seconds: targetSec))
            }
        }
    }

    func refreshAll(force: Bool) async {
        if isFetching {
            if force { pendingForceRefresh = true }
            return
        }
        isFetching = true
        let startGen = selectionGeneration
        defer {
            isFetching = false
            if pendingForceRefresh {
                pendingForceRefresh = false
                Task { await self.refreshAll(force: true) }
            }
        }

        let runningApps = Set(NSWorkspace.shared.runningApplications.compactMap { $0.bundleIdentifier })
        let spotifyRunning = runningApps.contains("com.spotify.client")
        let safariRunning = runningApps.contains("com.apple.Safari") && AppSettings.shared.enableYouTubeMonitor
        let chromeRunning = runningApps.contains("com.google.Chrome") && AppSettings.shared.enableYouTubeMonitor

        // Always keep browser YouTube states fresh so YouTube pill dims/lights up immediately!

        var spotifyState: MediaState? = nil
        if spotifyRunning {
            if let fetched = await Self.fetchSpotifyState() {
                var merged = fetched
                if merged.artworkURL == nil, let cachedArt = cachedSpotifyState?.artworkURL {
                    merged.artworkURL = cachedArt
                }
                spotifyState = merged
                cachedSpotifyState = merged
                updateSourceCache(for: merged)
            } else if let cached = cachedSpotifyState, cached.hasActiveTrack {
                spotifyState = cached
                updateSourceCache(for: cached)
            }
        } else {
            cachedSpotifyState = nil
            sourceCache.removeValue(forKey: .spotify)
        }

        var safariState: MediaState? = nil
        if safariRunning {
            let res = await Self.fetchSafariYouTubeState()
            safariState = res.state
            self.safariJSBlocked = res.jsBlocked
            if let s = res.state, s.hasActiveTrack {
                updateSourceCache(for: s)
            } else {
                sourceCache.removeValue(forKey: .youtubeSafari)
            }
        } else {
            self.safariJSBlocked = false
            sourceCache.removeValue(forKey: .youtubeSafari)
        }

        var chromeState: MediaState? = nil
        if chromeRunning {
            let res = await Self.fetchChromeYouTubeState()
            chromeState = res.state
            self.chromeJSBlocked = res.jsBlocked
            if let s = res.state, s.hasActiveTrack {
                updateSourceCache(for: s)
            } else {
                sourceCache.removeValue(forKey: .youtubeChrome)
            }
        } else {
            self.chromeJSBlocked = false
            sourceCache.removeValue(forKey: .youtubeChrome)
        }

        guard self.selectionGeneration == startGen else { return }

        // Keep clean [Spotify, YouTube] pills: never double YouTube unless BOTH Safari and Chrome
        // actively have a YouTube video open at the same time!
        let hasSafariYT = (safariState?.hasActiveTrack == true)
        let hasChromeYT = (chromeState?.hasActiveTrack == true)
        var sources: [MediaSource] = [.spotify]
        if hasSafariYT && hasChromeYT {
            sources.append(.youtubeSafari)
            sources.append(.youtubeChrome)
        } else if hasChromeYT {
            sources.append(.youtubeChrome)
        } else if hasSafariYT {
            sources.append(.youtubeSafari)
        } else {
            sources.append(safariRunning ? .youtubeSafari : (chromeRunning ? .youtubeChrome : .youtubeSafari))
        }
        self.availableSources = sources

        // If user's preferred source has no active video/track anymore (e.g. went back to YouTube Home),
        // release preferredSource so active player takes over cleanly
        if let preferred = self.preferredSource, !isSourceSelectable(preferred) {
            self.preferredSource = nil
        }

        let chosen: MediaState?
        if let preferred = self.preferredSource {
            switch preferred {
            case .spotify:
                chosen = (spotifyState?.hasActiveTrack == true) ? spotifyState : (safariState ?? chromeState)
            case .youtubeSafari:
                chosen = (safariState?.hasActiveTrack == true) ? safariState : (spotifyState ?? chromeState)
            case .youtubeChrome:
                chosen = (chromeState?.hasActiveTrack == true) ? chromeState : (spotifyState ?? safariState)
            }
        } else {
            let all = [spotifyState, safariState, chromeState].compactMap { $0 }
            if let playing = all.first(where: { $0.isPlaying && $0.hasActiveTrack }) {
                chosen = playing
            } else {
                chosen = all.first(where: { $0.hasActiveTrack })
            }
        }

        if let chosen {
            // Preserve live scrub position while user is dragging the progress bar
            var nextState = chosen
            if isScrubbing && nextState.source == self.state.source {
                nextState.position = self.state.position
            }
            withAnimation(.easeInOut(duration: 0.18)) {
                self.state = nextState
            }
            await loadArtworkIfNeeded(urlString: nextState.artworkURL)
            updateSourceCache(for: nextState, artwork: self.artworkImage, accent: self.artworkAccentColor)
        } else if self.state.hasActiveTrack || force {
            withAnimation(.easeInOut(duration: 0.18)) {
                self.state = MediaState()
                self.artworkImage = nil
            }
            self.lastArtworkURL = nil
        }
    }

    private func updateSourceCache(for mediaState: MediaState, artwork: NSImage? = nil, accent: Color? = nil) {
        let existing = sourceCache[mediaState.source]
        let cachedImg = mediaState.artworkURL.flatMap { imageCache[$0] }
        let finalArt = artwork ?? cachedImg?.image ?? existing?.artwork
        let finalAccent = accent ?? cachedImg?.accent ?? existing?.accentColor ?? (
            mediaState.source == .spotify
                ? Color(red: 0.20, green: 0.86, blue: 0.48)
                : Color(red: 1.0, green: 0.35, blue: 0.32)
        )
        sourceCache[mediaState.source] = CachedSourceSnapshot(
            state: mediaState,
            artwork: finalArt,
            accentColor: finalAccent
        )
        // Warm artwork cache in background so switching sources is ALWAYS instant with cover art ready!
        if finalArt == nil, let urlStr = mediaState.artworkURL, !urlStr.isEmpty {
            Task { await preloadImageToCache(urlString: urlStr, forSource: mediaState.source) }
        }
    }

    private func preloadImageToCache(urlString: String, forSource source: MediaSource) async {
        if imageCache[urlString] != nil { return }
        guard let url = URL(string: urlString) else { return }
        guard let (data, _) = try? await URLSession.shared.data(from: url),
              let img = NSImage(data: data) else { return }
        let accent = Self.extractVibrantColor(from: img)
        imageCache[urlString] = (img, accent)
        if var snap = sourceCache[source], snap.state.artworkURL == urlString {
            snap.artwork = img
            snap.accentColor = accent
            sourceCache[source] = snap
        }
    }

    private func loadArtworkIfNeeded(urlString: String?) async {
        guard let urlString, !urlString.isEmpty else {
            if lastArtworkURL != nil {
                lastArtworkURL = nil
                artworkImage = nil
                artworkAccentColor = state.source == .spotify
                    ? Color(red: 0.20, green: 0.86, blue: 0.48)
                    : Color(red: 1.0, green: 0.35, blue: 0.32)
            }
            return
        }

        if let cached = imageCache[urlString] {
            lastArtworkURL = urlString
            withAnimation(.easeInOut(duration: 0.20)) {
                self.artworkImage = cached.image
                self.artworkAccentColor = cached.accent
            }
            return
        }

        guard urlString != lastArtworkURL else { return }
        lastArtworkURL = urlString

        guard let url = URL(string: urlString) else { return }
        do {
            let (data, _) = try await URLSession.shared.data(from: url)
            if let img = NSImage(data: data) {
                let accent = Self.extractVibrantColor(from: img)
                imageCache[urlString] = (img, accent)
                withAnimation(.easeInOut(duration: 0.20)) {
                    self.artworkImage = img
                    self.artworkAccentColor = accent
                }
            }
        } catch {
            // Keep previous artwork on transient network error
        }
    }

    /// Extracts a vibrant dominant accent color from album artwork for the Apple-style equalizer & glow
    private static func extractVibrantColor(from image: NSImage) -> Color {
        guard let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff) else {
            return Color(red: 0.25, green: 0.85, blue: 0.55)
        }
        let stepX = max(1, rep.pixelsWide / 12)
        let stepY = max(1, rep.pixelsHigh / 12)

        var bestColor: NSColor?
        var bestScore: CGFloat = 0

        for y in stride(from: 0, to: rep.pixelsHigh, by: stepY) {
            for x in stride(from: 0, to: rep.pixelsWide, by: stepX) {
                guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                let sat = c.saturationComponent
                let bri = c.brightnessComponent
                let score = sat * (bri > 0.25 && bri < 0.96 ? bri : bri * 0.4)
                if score > bestScore {
                    bestScore = score
                    bestColor = c
                }
            }
        }

        if let c = bestColor, bestScore > 0.12 {
            // Boost brightness slightly so it always pops cleanly against pitch-black notch
            let boosted = NSColor(
                hue: c.hueComponent,
                saturation: min(1.0, max(0.55, c.saturationComponent * 1.15)),
                brightness: min(1.0, max(0.72, c.brightnessComponent * 1.15)),
                alpha: 1.0
            )
            return Color(nsColor: boosted)
        }
        return Color(red: 0.35, green: 0.82, blue: 1.0)
    }

    // MARK: - Media Key Fallback

    private static let NX_KEYTYPE_PLAY: Int32 = 16
    private static let NX_KEYTYPE_NEXT: Int32 = 17
    private static let NX_KEYTYPE_PREVIOUS: Int32 = 18

    private static func sendSystemMediaKey(_ key: Int32) {
        func post(down: Bool) {
            let flags = NSEvent.ModifierFlags(rawValue: down ? 0xa00 : 0xb00)
            let data1 = Int((key << 16) | (down ? 0xa00 : 0xb00))
            guard let ev = NSEvent.otherEvent(
                with: .systemDefined,
                location: .zero,
                modifierFlags: flags,
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                subtype: 8,
                data1: data1,
                data2: -1
            ) else { return }
            ev.cgEvent?.post(tap: .cghidEventTap)
        }
        post(down: true)
        post(down: false)
    }

    // MARK: - AppleScript Queries

    private static func fetchSpotifyState() async -> MediaState? {
        let script = """
        tell application "Spotify"
            set pState to (player state as string)
            if pState is "stopped" then return ""
            set trkName to name of current track
            set artName to artist of current track
            set durSec to (duration of current track) / 1000
            set posSec to player position
            set tid to ""
            try
                set tid to id of current track
            end try
            set imgUrl to ""
            try
                set imgUrl to artwork url of current track
            end try
            return pState & "|||" & trkName & "|||" & artName & "|||" & posSec & "|||" & durSec & "|||" & imgUrl & "|||" & tid
        end tell
        """
        let res = await AsyncOSAScript.run(script)
        guard let raw = res.output, !raw.isEmpty else { return nil }
        let parts = raw.components(separatedBy: "|||")
        guard parts.count >= 6 else { return nil }
        let isPlaying = parts[0].lowercased() == "playing"
        let title = parts[1]
        let artist = parts[2]
        let pos = Double(parts[3].replacingOccurrences(of: ",", with: ".")) ?? 0
        let dur = Double(parts[4].replacingOccurrences(of: ",", with: ".")) ?? 0
        var artURL: String? = parts[5].isEmpty ? nil : parts[5]
        let trackID = parts.count >= 7 ? parts[6] : ""

        // If Spotify AppleScript didn't return artwork url, resolve via public oEmbed!
        if artURL == nil, let cleanID = extractSpotifyTrackId(from: trackID),
           let oembedURL = URL(string: "https://open.spotify.com/oembed?url=https://open.spotify.com/track/\(cleanID)") {
            if let (data, _) = try? await URLSession.shared.data(from: oembedURL),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let thumb = json["thumbnail_url"] as? String, !thumb.isEmpty {
                artURL = thumb
            }
        }

        return MediaState(
            source: .spotify,
            title: title,
            subtitle: artist,
            isPlaying: isPlaying,
            position: pos,
            duration: dur,
            artworkURL: artURL,
            hasActiveTrack: !title.isEmpty
        )
    }

    private static func fetchSafariYouTubeState() async -> (state: MediaState?, jsBlocked: Bool) {
        let script = """
        if application "Safari" is running then
            tell application "Safari"
                if (count of windows) is 0 then return ""
                set targetTab to missing value
                try
                    set ct to current tab of front window
                    if (URL of ct) contains "youtube.com/watch" then
                        set targetTab to ct
                    end if
                end try
                if targetTab is missing value then
                    set tabList to tabs of front window
                    set maxCheck to count of tabList
                    if maxCheck > 8 then set maxCheck to 8
                    repeat with idx from 1 to maxCheck
                        set t to item idx of tabList
                        try
                            if (URL of t) contains "youtube.com/watch" then
                                set targetTab to t
                                exit repeat
                            end if
                        end try
                    end repeat
                end if
                if targetTab is not missing value then
                    set u to URL of targetTab
                    set ttl to name of targetTab
                    set jsOut to "JS_BLOCKED|||0|||0"
                    try
                        set jsOut to do JavaScript "(function(){var v=document.querySelector('video');if(!v)return 'unknown|||0|||0';return (v.paused?'paused':'playing')+'|||'+(v.currentTime||0)+'|||'+(v.duration||0);})()" in targetTab
                    end try
                    return ttl & "|||" & u & "|||" & jsOut
                end if
            end tell
        end if
        return ""
        """
        let res = await AsyncOSAScript.run(script)
        return parseYouTubeResult(res.output, source: .youtubeSafari)
    }

    private static func fetchChromeYouTubeState() async -> (state: MediaState?, jsBlocked: Bool) {
        let script = """
        if application "Google Chrome" is running then
            tell application "Google Chrome"
                if (count of windows) is 0 then return ""
                set targetTab to missing value
                try
                    set ct to active tab of front window
                    if (URL of ct) contains "youtube.com/watch" then
                        set targetTab to ct
                    end if
                end try
                if targetTab is missing value then
                    set tabList to tabs of front window
                    set maxCheck to count of tabList
                    if maxCheck > 8 then set maxCheck to 8
                    repeat with idx from 1 to maxCheck
                        set t to item idx of tabList
                        try
                            if (URL of t) contains "youtube.com/watch" then
                                set targetTab to t
                                exit repeat
                            end if
                        end try
                    end repeat
                end if
                if targetTab is not missing value then
                    set u to URL of targetTab
                    set ttl to title of targetTab
                    set jsOut to "JS_BLOCKED|||0|||0"
                    try
                        set jsOut to execute targetTab javascript "(function(){var v=document.querySelector('video');if(!v)return 'unknown|||0|||0';return (v.paused?'paused':'playing')+'|||'+(v.currentTime||0)+'|||'+(v.duration||0);})()"
                    end try
                    return ttl & "|||" & u & "|||" & jsOut
                end if
            end tell
        end if
        return ""
        """
        let res = await AsyncOSAScript.run(script)
        return parseYouTubeResult(res.output, source: .youtubeChrome)
    }

    private static func parseYouTubeResult(_ raw: String?, source: MediaSource) -> (state: MediaState?, jsBlocked: Bool) {
        guard let raw, !raw.isEmpty else { return (nil, false) }
        let parts = raw.components(separatedBy: "|||")
        guard parts.count >= 5 else { return (nil, false) }

        var title = parts[0]
        if title.hasSuffix(" - YouTube") {
            title = String(title.dropLast(" - YouTube".count))
        }
        if title.hasPrefix("("), let closeIdx = title.firstIndex(of: ")") {
            let after = title.index(after: closeIdx)
            title = String(title[after...]).trimmingCharacters(in: .whitespaces)
        }

        let urlStr = parts[1]
        let status = parts[2]
        let jsBlocked = (status == "JS_BLOCKED")
        let pos = Double(parts[3].replacingOccurrences(of: ",", with: ".")) ?? 0
        let dur = Double(parts[4].replacingOccurrences(of: ",", with: ".")) ?? 0
        let thumbURL = extractYouTubeThumbnail(from: urlStr)

        let state = MediaState(
            source: source,
            title: title,
            subtitle: source == .youtubeSafari ? "Safari" : "Chrome",
            isPlaying: status.lowercased() == "playing",
            position: pos,
            duration: dur,
            artworkURL: thumbURL,
            hasActiveTrack: !title.isEmpty
        )
        return (state, jsBlocked)
    }

    private static func extractYouTubeThumbnail(from urlString: String) -> String? {
        guard let comps = URLComponents(string: urlString),
              let v = comps.queryItems?.first(where: { $0.name == "v" })?.value,
              !v.isEmpty else {
            return nil
        }
        return "https://i.ytimg.com/vi/\(v)/hqdefault.jpg"
    }

    private static func safariYouTubeControlScript(action: String) -> String {
        let js: String
        switch action {
        case "next": js = "var b=document.querySelector('.ytp-next-button');if(b)b.click();"
        case "prev": js = "var v=document.querySelector('video');if(v){if(v.currentTime>3)v.currentTime=0;else history.back();}"
        default: js = "var v=document.querySelector('video');if(v){if(v.paused)v.play();else v.pause();}"
        }
        return """
        tell application "Safari"
            repeat with t in tabs of front window
                if (URL of t) contains "youtube.com/watch" then
                    do JavaScript "\(js)" in t
                    return
                end if
            end repeat
        end tell
        """
    }

    private static func chromeYouTubeControlScript(action: String) -> String {
        let js: String
        switch action {
        case "next": js = "var b=document.querySelector('.ytp-next-button');if(b)b.click();"
        case "prev": js = "var v=document.querySelector('video');if(v){if(v.currentTime>3)v.currentTime=0;else history.back();}"
        default: js = "var v=document.querySelector('video');if(v){if(v.paused)v.play();else v.pause();}"
        }
        return """
        tell application "Google Chrome"
            repeat with t in tabs of front window
                if (URL of t) contains "youtube.com/watch" then
                    execute t javascript "\(js)"
                    return
                end if
            end repeat
        end tell
        """
    }

    private static func safariYouTubeSeekScript(seconds: Double) -> String {
        """
        tell application "Safari"
            repeat with t in tabs of front window
                if (URL of t) contains "youtube.com/watch" then
                    do JavaScript "var v=document.querySelector('video');if(v)v.currentTime=\(seconds);" in t
                    return
                end if
            end repeat
        end tell
        """
    }

    private static func chromeYouTubeSeekScript(seconds: Double) -> String {
        """
        tell application "Google Chrome"
            repeat with t in tabs of front window
                if (URL of t) contains "youtube.com/watch" then
                    execute t javascript "var v=document.querySelector('video');if(v)v.currentTime=\(seconds);"
                    return
                end if
            end repeat
        end tell
        """
    }
}

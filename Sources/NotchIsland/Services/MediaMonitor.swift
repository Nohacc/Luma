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
    var availableSources: [MediaSource] = [.spotify, .appleMusic, .youtubeSafari]
    var safariJSBlocked: Bool = false
    var chromeJSBlocked: Bool = false
    @ObservationIgnored var isScrubbing: Bool = false
    @ObservationIgnored var liveScrubFraction: Double? = nil

    private var sourceCache: [MediaSource: CachedSourceSnapshot] = [:]
    private var cachedSpotifyState: MediaState? = nil
    private var cachedAppleMusicState: MediaState? = nil
    private var spotifyTrackArtworkCache: [String: String] = [:]
    private var appleMusicArtworkCache: [String: String] = [:]
    private var imageCache: [String: (image: NSImage, accent: Color)] = [:]
    private var spotifyObserver: NSObjectProtocol?
    private var appleMusicObserver: NSObjectProtocol?
    private var pollTimer: Timer?
    private var pollTickCount: Int = 0
    private var progressTimer: Timer?
    private var lastArtworkURL: String? = nil
    private var lastArtworkTrackKey: String? = nil
    private var inFlightArtworkURLs: Set<String> = []
    private var isFetching = false
    private var pendingForceRefresh = false
    private var selectionGeneration: Int = 0
    private var seekLockUntil: CFAbsoluteTime = 0
    private var seekTargetPosition: Double = 0
    private var pendingSeekTask: Task<Void, Never>?
    private var playStateLockUntil: CFAbsoluteTime = 0
    private var lockedIsPlaying: Bool = false

    private static let artworkSession: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.requestCachePolicy = .returnCacheDataElseLoad
        cfg.timeoutIntervalForRequest = 4.0
        cfg.waitsForConnectivity = false
        cfg.urlCache = URLCache(memoryCapacity: 64 * 1024 * 1024, diskCapacity: 256 * 1024 * 1024)
        return URLSession(configuration: cfg)
    }()

    private init() {
        setupSpotifyDistributedObserver()
        setupAppleMusicDistributedObserver()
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

        let rawIsPlaying = (lowerState == "playing")
        let nowAbs = CFAbsoluteTimeGetCurrent()
        let isPlaying: Bool
        if nowAbs < playStateLockUntil && self.state.source == .spotify && (name == nil || name == self.state.title) {
            if rawIsPlaying == lockedIsPlaying {
                playStateLockUntil = 0
                isPlaying = rawIsPlaying
            } else {
                isPlaying = lockedIsPlaying
            }
        } else {
            isPlaying = rawIsPlaying
        }
        var dur = durationRaw ?? cachedSpotifyState?.duration ?? 0
        if dur > 36000 { dur /= 1000.0 }

        var next = cachedSpotifyState ?? MediaState(source: .spotify)
        let wasPlaying = next.isPlaying
        let trackChanged = (name != nil && name != next.title)
        next.source = .spotify
        if let name, !name.isEmpty { next.title = name }
        if let artist { next.subtitle = artist }
        next.isPlaying = isPlaying
        if dur > 0 { next.duration = dur }
        next.hasActiveTrack = !next.title.isEmpty

        if trackChanged {
            seekLockUntil = 0
            next.position = positionSec ?? 0
            next.positionAnchorDate = Date()
        } else if isScrubbing && self.state.source == .spotify {
            next.position = self.state.position
            next.positionAnchorDate = self.state.positionAnchorDate
        } else if let positionSec {
            let now = CFAbsoluteTimeGetCurrent()
            let currentLive = self.state.interpolatedPosition(at: Date())
            if now < seekLockUntil {
                if abs(positionSec - seekTargetPosition) <= 3.5 && abs(positionSec - currentLive) < 2.2 {
                    // Seek landed smoothly: keep our continuous anchor so bar NEVER snaps backwards!
                    seekLockUntil = 0
                    next.position = self.state.position
                    next.positionAnchorDate = self.state.positionAnchorDate
                } else {
                    next.position = self.state.position
                    next.positionAnchorDate = self.state.positionAnchorDate
                }
            } else if !trackChanged && wasPlaying == isPlaying && abs(positionSec - currentLive) < 1.6 {
                // Small AppleScript/notification jitter (<1.6s) -> keep existing smooth continuous anchor!
                next.position = self.state.position
                next.positionAnchorDate = self.state.positionAnchorDate
            } else {
                next.position = positionSec
                next.positionAnchorDate = Date()
            }
        } else {
            // Preserve live interpolated position when notification omits Playback Position
            next.position = self.state.source == .spotify ? self.state.interpolatedPosition(at: Date()) : next.position
            next.positionAnchorDate = Date()
        }

        if !trackChanged, self.state.source == .spotify, let existingArt = self.state.artworkURL, !existingArt.isEmpty {
            next.artworkURL = existingArt
        } else if let trackID, let cachedArt = spotifyTrackArtworkCache[trackID] {
            next.artworkURL = cachedArt
        } else if trackChanged {
            // NEVER carry over the previous track's artworkURL onto a brand-new track!
            next.artworkURL = nil
            lastArtworkTrackKey = nil
        }

        cachedSpotifyState = next

        // Only auto-switch to Spotify if user hasn't manually pinned another active source
        if isPlaying && next.hasActiveTrack {
            let shouldTakeOver = (preferredSource == nil || preferredSource == .spotify)
            if shouldTakeOver {
                if self.state.source != .spotify {
                    withAnimation(.spring(response: 0.30, dampingFraction: 0.85)) {
                        self.state = next
                    }
                } else if self.state != next {
                    self.state = next
                }
            }
            if !availableSources.contains(.spotify) {
                availableSources.insert(.spotify, at: 0)
            }
        } else if self.state.source == .spotify && next.hasActiveTrack {
            if self.state != next {
                self.state = next
            }
            if !isPlaying, let otherPlaying = sourceCache.values.first(where: { $0.state.source != .spotify && $0.state.isPlaying && $0.state.hasActiveTrack }) {
                preferredSource = nil
                withAnimation(.spring(response: 0.32, dampingFraction: 0.85)) {
                    self.state = otherPlaying.state
                    self.artworkImage = otherPlaying.artwork
                    self.artworkAccentColor = otherPlaying.accentColor
                    self.lastArtworkURL = otherPlaying.state.artworkURL
                    self.lastArtworkTrackKey = "\(otherPlaying.state.source.rawValue)|\(otherPlaying.state.title)|\(otherPlaying.state.subtitle)"
                }
            }
        }

        // Apply cached artwork synchronously at 0ms when already in RAM; otherwise fetch via fast local AppleScript (~60ms)!
        if let cachedArt = next.artworkURL, !cachedArt.isEmpty {
            if let cached = imageCache[cachedArt] {
                let trackKey = "\(next.source.rawValue)|\(next.title)|\(next.subtitle)"
                lastArtworkURL = cachedArt
                lastArtworkTrackKey = trackKey
                withAnimation(.easeInOut(duration: 0.14)) {
                    self.artworkImage = cached.image
                    self.artworkAccentColor = cached.accent
                }
            } else {
                Task { await loadArtworkIfNeeded(urlString: cachedArt) }
            }
        }
        let needsArtworkFetch = trackChanged || self.artworkImage == nil || next.artworkURL == nil
        if trackChanged {
            Task {
                await refreshSpotifyMetadataOnly()
                if self.state.artworkURL == nil, let trackID {
                    await resolveSpotifyArtworkViaOEmbed(trackID: trackID)
                }
            }
        } else if needsArtworkFetch, let trackID, spotifyTrackArtworkCache[trackID] == nil {
            Task { await resolveSpotifyArtworkViaOEmbed(trackID: trackID) }
        }
    }

    private func resolveSpotifyArtworkViaOEmbed(trackID: String) async {
        let expectedTitle = self.state.title
        if let cached = spotifyTrackArtworkCache[trackID] {
            if self.state.source == .spotify && self.state.title == expectedTitle {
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
                if cachedSpotifyState?.title == expectedTitle {
                    cachedSpotifyState?.artworkURL = thumb
                }
                if self.state.source == .spotify && self.state.title == expectedTitle {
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
            if merged.artworkURL == nil,
               let cached = cachedSpotifyState,
               cached.title == merged.title,
               let cachedArt = cached.artworkURL {
                merged.artworkURL = cachedArt
            }
            let sameTrack = (merged.source == self.state.source && merged.title == self.state.title)
            if sameTrack {
                let resolvedPos = resolvedPositionRespectingSeekLock(polled: merged.position, source: .spotify)
                merged.position = resolvedPos.pos
                merged.positionAnchorDate = resolvedPos.anchor
            } else {
                merged.positionAnchorDate = Date()
            }
            if CFAbsoluteTimeGetCurrent() < playStateLockUntil && merged.title == self.state.title {
                if merged.isPlaying == lockedIsPlaying {
                    playStateLockUntil = 0
                } else {
                    merged.isPlaying = lockedIsPlaying
                }
            }
            self.cachedSpotifyState = merged
            if self.state.source == .spotify || merged.isPlaying {
                if self.state != merged {
                    self.state = merged
                }
                await loadArtworkIfNeeded(urlString: merged.artworkURL)
                updateSourceCache(for: merged, artwork: self.artworkImage, accent: self.artworkAccentColor)
            }
        }
    }

    private func setupAppleMusicDistributedObserver() {
        appleMusicObserver = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.apple.Music.playerInfo"),
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let info = notification.userInfo
            let playerState = info?["Player State"] as? String
            let name = info?["Name"] as? String
            let artist = info?["Artist"] as? String
            let album = info?["Album"] as? String
            let persistentID = (info?["PersistentID"] as? CustomStringConvertible)?.description
            let durationRaw = (info?["Total Time"] as? NSNumber)?.doubleValue

            Task { @MainActor [weak self] in
                self?.handleAppleMusicNotification(
                    playerState: playerState,
                    name: name,
                    artist: artist,
                    album: album,
                    persistentID: persistentID,
                    durationRaw: durationRaw
                )
            }
        }
    }

    private func handleAppleMusicNotification(
        playerState: String?,
        name: String?,
        artist: String?,
        album: String?,
        persistentID: String?,
        durationRaw: Double?
    ) {
        let lowerState = (playerState ?? "").lowercased()
        if lowerState == "stopped" {
            cachedAppleMusicState = nil
            sourceCache.removeValue(forKey: .appleMusic)
            Task { await refreshAll(force: true) }
            return
        }

        let rawIsPlaying = (lowerState == "playing")
        let nowAbs = CFAbsoluteTimeGetCurrent()
        let isPlaying: Bool
        if nowAbs < playStateLockUntil && self.state.source == .spotify && (name == nil || name == self.state.title) {
            if rawIsPlaying == lockedIsPlaying {
                playStateLockUntil = 0
                isPlaying = rawIsPlaying
            } else {
                isPlaying = lockedIsPlaying
            }
        } else {
            isPlaying = rawIsPlaying
        }
        var dur = durationRaw ?? cachedAppleMusicState?.duration ?? 0
        if dur > 36000 { dur /= 1000.0 }

        var next = cachedAppleMusicState ?? MediaState(source: .appleMusic)
        let titleChanged = (name != nil && name != next.title)
        next.source = .appleMusic
        if let name, !name.isEmpty { next.title = name }
        if let artist { next.subtitle = artist }
        next.isPlaying = isPlaying
        if dur > 0 { next.duration = dur }
        if titleChanged {
            next.position = 0
            seekLockUntil = 0
        } else if CFAbsoluteTimeGetCurrent() < seekLockUntil {
            next.position = self.state.position
        }
        next.hasActiveTrack = !next.title.isEmpty

        let artKey = persistentID ?? "\(next.title)|\(next.subtitle)"
        if let cachedArt = appleMusicArtworkCache[artKey] {
            next.artworkURL = cachedArt
        } else if titleChanged {
            next.artworkURL = nil
        }

        cachedAppleMusicState = next
        updateSourceCache(for: next)

        if isPlaying && next.hasActiveTrack {
            let shouldTakeOver = (preferredSource == nil || preferredSource == .appleMusic)
            if shouldTakeOver {
                withAnimation(.spring(response: 0.30, dampingFraction: 0.85)) {
                    self.state = next
                }
            }
        } else if self.state.source == .appleMusic && next.hasActiveTrack {
            self.state = next
            if !isPlaying, let otherPlaying = sourceCache.values.first(where: { $0.state.source != .appleMusic && $0.state.isPlaying && $0.state.hasActiveTrack }) {
                preferredSource = nil
                withAnimation(.spring(response: 0.32, dampingFraction: 0.85)) {
                    self.state = otherPlaying.state
                    self.artworkImage = otherPlaying.artwork
                    self.artworkAccentColor = otherPlaying.accentColor
                    self.lastArtworkURL = otherPlaying.state.artworkURL
                    self.lastArtworkTrackKey = "\(otherPlaying.state.source.rawValue)|\(otherPlaying.state.title)|\(otherPlaying.state.subtitle)"
                }
            }
        }

        Task {
            await resolveAppleMusicArtwork(cacheKey: artKey, title: next.title, artist: next.subtitle, album: album)
            await refreshAppleMusicMetadataOnly()
        }
    }

    private func resolveAppleMusicArtwork(cacheKey: String, title: String, artist: String, album: String?) async {
        if let cached = appleMusicArtworkCache[cacheKey] {
            cachedAppleMusicState?.artworkURL = cached
            if self.state.source == .appleMusic {
                self.state.artworkURL = cached
                await loadArtworkIfNeeded(urlString: cached)
            }
            return
        }

        // 1. Fast iTunes Search API lookup for crisp 300x300 Retina artwork
        let queryText = [artist, title].filter { !$0.isEmpty }.joined(separator: " ")
        if !queryText.isEmpty,
           let encoded = queryText.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
           let url = URL(string: "https://itunes.apple.com/search?term=\(encoded)&media=music&entity=song&limit=1") {
            if let (data, _) = try? await URLSession.shared.data(from: url),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let results = json["results"] as? [[String: Any]],
               let first = results.first,
               let rawArt = first["artworkUrl100"] as? String, !rawArt.isEmpty {
                let highRes = rawArt.replacingOccurrences(of: "100x100bb", with: "300x300bb")
                appleMusicArtworkCache[cacheKey] = highRes
                cachedAppleMusicState?.artworkURL = highRes
                if self.state.source == .appleMusic {
                    self.state.artworkURL = highRes
                    await loadArtworkIfNeeded(urlString: highRes)
                }
                return
            }
        }

        // 2. Fallback: extract embedded artwork from Apple Music track to a temporary file
        if let localURL = await Self.exportAppleMusicEmbeddedArtwork(cacheKey: cacheKey) {
            appleMusicArtworkCache[cacheKey] = localURL
            cachedAppleMusicState?.artworkURL = localURL
            if self.state.source == .appleMusic {
                self.state.artworkURL = localURL
                await loadArtworkIfNeeded(urlString: localURL)
            }
        }
    }

    private func refreshAppleMusicMetadataOnly() async {
        if let fetched = await Self.fetchAppleMusicState() {
            var merged = fetched.state
            let artKey = fetched.artKey
            if merged.artworkURL == nil {
                merged.artworkURL = appleMusicArtworkCache[artKey] ?? cachedAppleMusicState?.artworkURL
            }
            let resolvedPos = resolvedPositionRespectingSeekLock(polled: merged.position, source: .appleMusic)
            merged.position = resolvedPos.pos
            merged.positionAnchorDate = resolvedPos.anchor
            self.cachedAppleMusicState = merged
            updateSourceCache(for: merged)
            if self.state.source == .appleMusic || (merged.isPlaying && (preferredSource == nil || preferredSource == .appleMusic)) {
                self.state = merged
                await loadArtworkIfNeeded(urlString: merged.artworkURL)
            }
        }
    }

    private func startTimers() {
        // Adaptive fast async poll: 0.55s when Dynamic Island or Lock Screen is open (instant YouTube/Spotify reaction),
        // 1.1s when collapsed to keep background CPU near 0%!
        pollTimer = Timer.scheduledTimer(withTimeInterval: 0.55, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.pollTickCount &+= 1
                let activelyViewing = NotchPanelController.shared.vm.isExpanded || LockScreenPanelController.shared.isVisible
                if activelyViewing || (self.pollTickCount % 2 == 0) {
                    await self.refreshAll(force: false)
                }
            }
        }
    }

    func displayLabel(for source: MediaSource) -> String {
        switch source {
        case .spotify:
            return "Spotify"
        case .appleMusic:
            return "Music"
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
        if source == .appleMusic, let cached = cachedAppleMusicState, cached.hasActiveTrack {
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
                self.lastArtworkTrackKey = "\(snap.state.source.rawValue)|\(snap.state.title)|\(snap.state.subtitle)"
            }
        } else if source == .spotify, let cached = cachedSpotifyState, cached.hasActiveTrack {
            withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                self.state = cached
            }
        } else if source == .appleMusic, let cached = cachedAppleMusicState, cached.hasActiveTrack {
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
        selectionGeneration += 1
        if state.hasActiveTrack {
            // Freeze live interpolated position cleanly at the exact moment of pause/play
            // and lock `isPlaying` briefly so in-flight polls never flip-flop the UI!
            let nowDate = Date()
            state.position = state.interpolatedPosition(at: nowDate)
            state.positionAnchorDate = nowDate
            state.isPlaying.toggle()
            lockedIsPlaying = state.isPlaying
            playStateLockUntil = CFAbsoluteTimeGetCurrent() + 1.15
            if var snap = sourceCache[source] {
                snap.state.position = state.position
                snap.state.positionAnchorDate = nowDate
                snap.state.isPlaying = state.isPlaying
                sourceCache[source] = snap
            }
        }

        Task {
            switch source {
            case .spotify:
                let res = await AsyncOSAScript.run(#"tell application "Spotify" to playpause"#)
                if res.failed { Self.sendSystemMediaKey(Self.NX_KEYTYPE_PLAY) }
            case .appleMusic:
                let res = await AsyncOSAScript.run(#"tell application "Music" to playpause"#)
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
                        self.lastArtworkTrackKey = "\(other.state.source.rawValue)|\(other.state.title)|\(other.state.subtitle)"
                    }
                }
            }
            await refreshAll(force: true)
        }
    }

    func nextTrack() {
        stepTrack(next: true)
    }

    func previousTrack() {
        stepTrack(next: false)
    }

    private func stepTrack(next: Bool) {
        let source = state.source
        seekLockUntil = 0
        Task {
            switch source {
            case .spotify:
                let cmd = next ? "next track" : "previous track"
                let script = """
                tell application "Spotify"
                    \(cmd)
                    delay 0.04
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
                if res.failed {
                    Self.sendSystemMediaKey(next ? Self.NX_KEYTYPE_NEXT : Self.NX_KEYTYPE_PREVIOUS)
                    try? await Task.sleep(for: .milliseconds(90))
                    await refreshAll(force: true)
                } else if let parsed = await Self.parseSpotifyResult(res.output) {
                    applyInstantTrackSwitch(parsed)
                } else {
                    await refreshSpotifyMetadataOnly()
                }
            case .appleMusic:
                let cmd = next ? "next track" : "previous track"
                let res = await AsyncOSAScript.run("tell application \"Music\" to \(cmd)")
                if res.failed { Self.sendSystemMediaKey(next ? Self.NX_KEYTYPE_NEXT : Self.NX_KEYTYPE_PREVIOUS) }
                try? await Task.sleep(for: .milliseconds(60))
                await refreshAppleMusicMetadataOnly()
            case .youtubeSafari:
                if safariJSBlocked {
                    Self.sendSystemMediaKey(next ? Self.NX_KEYTYPE_NEXT : Self.NX_KEYTYPE_PREVIOUS)
                } else {
                    _ = await AsyncOSAScript.run(Self.safariYouTubeControlScript(action: next ? "next" : "prev"))
                }
                try? await Task.sleep(for: .milliseconds(120))
                await refreshAll(force: true)
            case .youtubeChrome:
                if chromeJSBlocked {
                    Self.sendSystemMediaKey(next ? Self.NX_KEYTYPE_NEXT : Self.NX_KEYTYPE_PREVIOUS)
                } else {
                    _ = await AsyncOSAScript.run(Self.chromeYouTubeControlScript(action: next ? "next" : "prev"))
                }
                try? await Task.sleep(for: .milliseconds(120))
                await refreshAll(force: true)
            }
        }
    }

    private func applyInstantTrackSwitch(_ nextState: MediaState) {
        var updated = nextState
        updated.positionAnchorDate = Date()
        if updated.title != self.state.title {
            lastArtworkTrackKey = nil
        }
        if updated.source == .spotify {
            cachedSpotifyState = updated
        }
        self.state = updated
        Task {
            await loadArtworkIfNeeded(urlString: updated.artworkURL)
            updateSourceCache(for: updated, artwork: self.artworkImage, accent: self.artworkAccentColor)
        }
    }

    func seekRelative(by deltaSeconds: Double) {
        guard state.hasActiveTrack, state.duration > 0 else { return }
        let livePos = state.interpolatedPosition(at: Date())
        let targetSec = max(0, min(state.duration, livePos + deltaSeconds))
        seekInternal(to: targetSec / state.duration, debounceMs: 115)
    }

    func seek(to fraction: Double) {
        seekInternal(to: fraction, debounceMs: 0)
    }

    private func seekInternal(to fraction: Double, debounceMs: Int) {
        guard state.duration > 0 else { return }
        let targetSec = max(0, min(state.duration, fraction * state.duration))
        let nowDate = Date()
        state.position = targetSec
        state.positionAnchorDate = nowDate
        seekTargetPosition = targetSec
        // Hold seek lock briefly so any in-flight background poll with the OLD position
        // NEVER snaps the scrubber or lyrics backwards!
        seekLockUntil = CFAbsoluteTimeGetCurrent() + 2.4
        let source = state.source
        if var snap = sourceCache[source] {
            snap.state.position = targetSec
            snap.state.positionAnchorDate = nowDate
            sourceCache[source] = snap
        }
        // Coalesce rapid arrow-key seeks into a single clean AppleScript command so holding ←/→
        // glides smoothly without flooding Spotify/Safari/Chrome with 10 osascript processes/sec!
        pendingSeekTask?.cancel()
        pendingSeekTask = Task {
            if debounceMs > 0 {
                try? await Task.sleep(for: .milliseconds(debounceMs))
                if Task.isCancelled { return }
            }
            switch source {
            case .spotify:
                _ = await AsyncOSAScript.run("tell application \"Spotify\" to set player position to \(targetSec)")
            case .appleMusic:
                _ = await AsyncOSAScript.run("tell application \"Music\" to set player position to \(targetSec)")
            case .youtubeSafari:
                _ = await AsyncOSAScript.run(Self.safariYouTubeSeekScript(seconds: targetSec))
            case .youtubeChrome:
                _ = await AsyncOSAScript.run(Self.chromeYouTubeSeekScript(seconds: targetSec))
            }
        }
    }

    private func resolvedPositionRespectingSeekLock(polled: Double, source: MediaSource) -> (pos: Double, anchor: Date) {
        let nowDate = Date()
        guard source == self.state.source else { return (polled, nowDate) }
        let now = CFAbsoluteTimeGetCurrent()
        let livePos = self.state.interpolatedPosition(at: nowDate)
        if now < seekLockUntil {
            if abs(polled - seekTargetPosition) <= 3.5 {
                seekLockUntil = 0
                // Seek landed cleanly! If polled is within 2.2s of our smooth live clock, keep our
                // continuous anchor untouched so releasing a drag NEVER snaps backwards by 0.5–1.2s!
                if abs(polled - livePos) < 2.2 {
                    return (self.state.position, self.state.positionAnchorDate)
                }
                return (polled, nowDate)
            }
            return (self.state.position, self.state.positionAnchorDate)
        }
        // Smooth anti-jitter deadband: if playing the same track and AppleScript latency drift is < 1.6s,
        // keep our continuous 60/120fps anchor untouched so the scrubber glides straight forward!
        if self.state.isPlaying && abs(polled - livePos) < 1.6 {
            return (self.state.position, self.state.positionAnchorDate)
        }
        return (polled, nowDate)
    }

    func refreshAll(force: Bool) async {
        if isScrubbing && !force { return }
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
        let appleMusicRunning = runningApps.contains("com.apple.Music")
        let safariRunning = runningApps.contains("com.apple.Safari") && AppSettings.shared.enableYouTubeMonitor
        let chromeRunning = runningApps.contains("com.google.Chrome") && AppSettings.shared.enableYouTubeMonitor

        // Poll all active players IN PARALLEL (`async let`) so total wall-clock latency stays ~60–90ms!
        async let fetchedSpotify: MediaState? = spotifyRunning ? Self.fetchSpotifyState() : nil
        async let fetchedAppleMusic: (state: MediaState, artKey: String)? = appleMusicRunning ? Self.fetchAppleMusicState() : nil
        async let fetchedSafari: (state: MediaState?, jsBlocked: Bool) = safariRunning ? Self.fetchSafariYouTubeState() : (nil, false)
        async let fetchedChrome: (state: MediaState?, jsBlocked: Bool) = chromeRunning ? Self.fetchChromeYouTubeState() : (nil, false)

        let rawSpotify = await fetchedSpotify
        let rawAppleMusic = await fetchedAppleMusic
        let rawSafari = await fetchedSafari
        let rawChrome = await fetchedChrome

        var spotifyState: MediaState? = nil
        if spotifyRunning {
            if let fetched = rawSpotify {
                var merged = fetched
                if merged.artworkURL == nil,
                   let cached = cachedSpotifyState,
                   cached.title == merged.title,
                   let cachedArt = cached.artworkURL {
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

        var appleMusicState: MediaState? = nil
        if appleMusicRunning {
            if let fetched = rawAppleMusic {
                var merged = fetched.state
                let artKey = fetched.artKey
                if let cachedArt = appleMusicArtworkCache[artKey] {
                    merged.artworkURL = cachedArt
                } else {
                    Task { await resolveAppleMusicArtwork(cacheKey: artKey, title: merged.title, artist: merged.subtitle, album: nil) }
                }
                appleMusicState = merged
                cachedAppleMusicState = merged
                updateSourceCache(for: merged)
            } else if let cached = cachedAppleMusicState, cached.hasActiveTrack {
                appleMusicState = cached
                updateSourceCache(for: cached)
            }
        } else {
            cachedAppleMusicState = nil
            sourceCache.removeValue(forKey: .appleMusic)
        }

        var safariState: MediaState? = nil
        if safariRunning {
            safariState = rawSafari.state
            self.safariJSBlocked = rawSafari.jsBlocked
            if let s = rawSafari.state, s.hasActiveTrack {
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
            chromeState = rawChrome.state
            self.chromeJSBlocked = rawChrome.jsBlocked
            if let s = rawChrome.state, s.hasActiveTrack {
                updateSourceCache(for: s)
            } else {
                sourceCache.removeValue(forKey: .youtubeChrome)
            }
        } else {
            self.chromeJSBlocked = false
            sourceCache.removeValue(forKey: .youtubeChrome)
        }

        guard self.selectionGeneration == startGen else { return }

        // Keep clean [Spotify, Apple Music, YouTube] pills: never double YouTube unless BOTH Safari and Chrome
        // actively have a YouTube video open at the same time!
        let hasSafariYT = (safariState?.hasActiveTrack == true)
        let hasChromeYT = (chromeState?.hasActiveTrack == true)
        var sources: [MediaSource] = [.spotify, .appleMusic]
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
        if self.availableSources != sources {
            self.availableSources = sources
        }

        // If user's preferred source has no active video/track anymore (e.g. went back to YouTube Home),
        // release preferredSource so active player takes over cleanly
        if let preferred = self.preferredSource, !isSourceSelectable(preferred) {
            self.preferredSource = nil
        }

        let chosen: MediaState?
        if let preferred = self.preferredSource {
            switch preferred {
            case .spotify:
                chosen = (spotifyState?.hasActiveTrack == true) ? spotifyState : (appleMusicState ?? safariState ?? chromeState)
            case .appleMusic:
                chosen = (appleMusicState?.hasActiveTrack == true) ? appleMusicState : (spotifyState ?? safariState ?? chromeState)
            case .youtubeSafari:
                chosen = (safariState?.hasActiveTrack == true) ? safariState : (spotifyState ?? appleMusicState ?? chromeState)
            case .youtubeChrome:
                chosen = (chromeState?.hasActiveTrack == true) ? chromeState : (spotifyState ?? appleMusicState ?? safariState)
            }
        } else {
            let all = [spotifyState, appleMusicState, safariState, chromeState].compactMap { $0 }
            if let playing = all.first(where: { $0.isPlaying && $0.hasActiveTrack }) {
                chosen = playing
            } else {
                chosen = all.first(where: { $0.hasActiveTrack })
            }
        }

        if let chosen {
            // Preserve live scrub position while dragging OR while waiting for player to finish seeking!
            var nextState = chosen
            if isScrubbing && nextState.source == self.state.source {
                nextState.position = self.state.position
                nextState.positionAnchorDate = self.state.positionAnchorDate
            } else if nextState.source == self.state.source && nextState.title == self.state.title {
                let resolvedPos = resolvedPositionRespectingSeekLock(polled: nextState.position, source: nextState.source)
                nextState.position = resolvedPos.pos
                nextState.positionAnchorDate = resolvedPos.anchor
                // Keep existing artworkURL ONLY if the displayed artwork already belongs to THIS exact track!
                let nextTrackKey = "\(nextState.source.rawValue)|\(nextState.title)|\(nextState.subtitle)"
                if self.artworkImage != nil,
                   self.lastArtworkTrackKey == nextTrackKey,
                   let existingArt = self.state.artworkURL, !existingArt.isEmpty {
                    nextState.artworkURL = existingArt
                }
                if CFAbsoluteTimeGetCurrent() < playStateLockUntil {
                    if nextState.isPlaying == lockedIsPlaying {
                        playStateLockUntil = 0
                    } else {
                        nextState.isPlaying = lockedIsPlaying
                    }
                }
            } else {
                nextState.positionAnchorDate = Date()
            }
            // Skip redundant assignment when nothing actually changed -> ZERO wasted SwiftUI re-renders!
            if self.state != nextState {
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
            self.lastArtworkTrackKey = nil
        }
    }

    private func updateSourceCache(for mediaState: MediaState, artwork: NSImage? = nil, accent: Color? = nil) {
        let existing = sourceCache[mediaState.source]
        let cachedImg = mediaState.artworkURL.flatMap { imageCache[$0] }
        let finalArt = artwork ?? cachedImg?.image ?? existing?.artwork
        let defaultAccent: Color = {
            switch mediaState.source {
            case .spotify: return Color(red: 0.20, green: 0.86, blue: 0.48)
            case .appleMusic: return Color(red: 0.98, green: 0.22, blue: 0.36)
            case .youtubeSafari, .youtubeChrome: return Color(red: 1.0, green: 0.35, blue: 0.32)
            }
        }()
        let finalAccent = accent ?? cachedImg?.accent ?? existing?.accentColor ?? defaultAccent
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
        if imageCache[urlString] != nil || inFlightArtworkURLs.contains(urlString) { return }
        guard let url = URL(string: urlString) else { return }
        inFlightArtworkURLs.insert(urlString)
        defer { inFlightArtworkURLs.remove(urlString) }
        guard let (data, _) = try? await Self.artworkSession.data(from: url) else { return }
        guard let decoded = await Self.decodeArtworkOffMain(data) else { return }
        imageCache[urlString] = decoded
        if var snap = sourceCache[source], snap.state.artworkURL == urlString {
            snap.artwork = decoded.image
            snap.accentColor = decoded.accent
            sourceCache[source] = snap
        }
    }

    private func loadArtworkIfNeeded(urlString: String?) async {
        let currentTrackKey = "\(state.source.rawValue)|\(state.title)|\(state.subtitle)"

        guard let urlString, !urlString.isEmpty else {
            if lastArtworkURL != nil {
                lastArtworkURL = nil
                lastArtworkTrackKey = nil
                artworkImage = nil
                artworkAccentColor = {
                    switch state.source {
                    case .spotify: return Color(red: 0.20, green: 0.86, blue: 0.48)
                    case .appleMusic: return Color(red: 0.98, green: 0.22, blue: 0.36)
                    case .youtubeSafari, .youtubeChrome: return Color(red: 1.0, green: 0.35, blue: 0.32)
                    }
                }()
            }
            return
        }

        // If valid artwork is ALREADY displayed for this exact song, NEVER reload/crossfade it again!
        if lastArtworkTrackKey == currentTrackKey && self.artworkImage != nil {
            return
        }

        if let cached = imageCache[urlString] {
            if lastArtworkURL == urlString && self.artworkImage != nil {
                lastArtworkTrackKey = currentTrackKey
                return
            }
            lastArtworkURL = urlString
            lastArtworkTrackKey = currentTrackKey
            withAnimation(.easeInOut(duration: 0.14)) {
                self.artworkImage = cached.image
                self.artworkAccentColor = cached.accent
            }
            return
        }

        guard !inFlightArtworkURLs.contains(urlString) else { return }
        guard let url = URL(string: urlString) else { return }
        inFlightArtworkURLs.insert(urlString)
        defer { inFlightArtworkURLs.remove(urlString) }

        do {
            let (data, _) = try await Self.artworkSession.data(from: url)
            guard let decoded = await Self.decodeArtworkOffMain(data) else { return }
            imageCache[urlString] = decoded
            // Verify user didn't skip to a newer track while this cover was downloading!
            let latestTrackKey = "\(state.source.rawValue)|\(state.title)|\(state.subtitle)"
            if latestTrackKey == currentTrackKey {
                lastArtworkURL = urlString
                lastArtworkTrackKey = currentTrackKey
                withAnimation(.easeInOut(duration: 0.14)) {
                    self.artworkImage = decoded.image
                    self.artworkAccentColor = decoded.accent
                }
            }
        } catch {
            // Keep previous artwork on transient network error
        }
    }

    /// Decodes artwork and extracts vibrant accent color off-main-thread via a 16×16 CGContext (<0.3ms, zero TIFF copy!)
    private nonisolated static func decodeArtworkOffMain(_ data: Data) async -> (image: NSImage, accent: Color)? {
        let result: (cgImage: CGImage, width: Int, height: Int, accent: Color)? = await Task.detached(priority: .userInitiated) {
            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                return nil
            }
            let accent = Self.extractVibrantColorFast(from: cgImage)
            return (cgImage, cgImage.width, cgImage.height, accent)
        }.value
        guard let result else { return nil }
        let img = NSImage(cgImage: result.cgImage, size: NSSize(width: result.width, height: result.height))
        return (img, result.accent)
    }

    private nonisolated static func extractVibrantColorFast(from cgImage: CGImage) -> Color {
        let dim = 16
        var pixels = [UInt8](repeating: 0, count: dim * dim * 4)
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &pixels,
            width: dim,
            height: dim,
            bitsPerComponent: 8,
            bytesPerRow: dim * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return Color(red: 0.25, green: 0.85, blue: 0.55)
        }
        ctx.interpolationQuality = .low
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: dim, height: dim))

        var bestHue: CGFloat = 0
        var bestSat: CGFloat = 0
        var bestBri: CGFloat = 0
        var bestScore: CGFloat = 0

        for i in stride(from: 0, to: pixels.count, by: 4) {
            let r = CGFloat(pixels[i]) / 255.0
            let g = CGFloat(pixels[i + 1]) / 255.0
            let b = CGFloat(pixels[i + 2]) / 255.0
            let maxC = max(r, max(g, b))
            let minC = min(r, min(g, b))
            let delta = maxC - minC
            let bri = maxC
            let sat = maxC > 0 ? (delta / maxC) : 0
            let score = sat * (bri > 0.25 && bri < 0.96 ? bri : bri * 0.4)
            if score > bestScore && delta > 0.001 {
                var hue: CGFloat
                if maxC == r {
                    hue = ((g - b) / delta).truncatingRemainder(dividingBy: 6)
                } else if maxC == g {
                    hue = ((b - r) / delta) + 2
                } else {
                    hue = ((r - g) / delta) + 4
                }
                hue /= 6.0
                if hue < 0 { hue += 1.0 }
                bestHue = hue
                bestSat = sat
                bestBri = bri
                bestScore = score
            }
        }

        if bestScore > 0.12 {
            let boosted = NSColor(
                hue: bestHue,
                saturation: min(1.0, max(0.55, bestSat * 1.15)),
                brightness: min(1.0, max(0.72, bestBri * 1.15)),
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
        let queryStart = Date()
        let res = await AsyncOSAScript.run(script)
        let queryEnd = Date()
        let midpointAnchor = queryStart.addingTimeInterval(queryEnd.timeIntervalSince(queryStart) * 0.5)
        return await parseSpotifyResult(res.output, anchorDate: midpointAnchor)
    }

    private static func parseSpotifyResult(_ raw: String?, anchorDate: Date = Date()) async -> MediaState? {
        guard let raw, !raw.isEmpty else { return nil }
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
            if let (data, _) = try? await artworkSession.data(from: oembedURL),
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
            positionAnchorDate: anchorDate,
            duration: dur,
            artworkURL: artURL,
            hasActiveTrack: !title.isEmpty
        )
    }

    private static func fetchAppleMusicState() async -> (state: MediaState, artKey: String)? {
        let script = """
        if application "Music" is running then
            tell application "Music"
                set pState to (player state as string)
                if pState is "stopped" then return ""
                set trkName to name of current track
                set artName to artist of current track
                set durSec to duration of current track
                set posSec to player position
                set pid to ""
                try
                    set pid to persistent ID of current track
                end try
                return pState & "|||" & trkName & "|||" & artName & "|||" & posSec & "|||" & durSec & "|||" & pid
            end tell
        end if
        return ""
        """
        let res = await AsyncOSAScript.run(script)
        guard let raw = res.output, !raw.isEmpty else { return nil }
        let parts = raw.components(separatedBy: "|||")
        guard parts.count >= 5 else { return nil }
        let isPlaying = parts[0].lowercased() == "playing"
        let title = parts[1]
        let artist = parts[2]
        let pos = Double(parts[3].replacingOccurrences(of: ",", with: ".")) ?? 0
        let dur = Double(parts[4].replacingOccurrences(of: ",", with: ".")) ?? 0
        let pid = parts.count >= 6 ? parts[5] : ""
        let artKey = pid.isEmpty ? "\(title)|\(artist)" : pid

        return (
            MediaState(
                source: .appleMusic,
                title: title,
                subtitle: artist,
                isPlaying: isPlaying,
                position: pos,
                duration: dur,
                artworkURL: nil,
                hasActiveTrack: !title.isEmpty
            ),
            artKey
        )
    }

    private static func exportAppleMusicEmbeddedArtwork(cacheKey: String) async -> String? {
        let safeKey = cacheKey.replacingOccurrences(of: "[^A-Za-z0-9_-]", with: "_", options: .regularExpression)
        let tmpPath = (NSTemporaryDirectory() as NSString).appendingPathComponent("luma_am_art_\(safeKey).dat")
        if FileManager.default.fileExists(atPath: tmpPath) {
            return URL(fileURLWithPath: tmpPath).absoluteString
        }
        let script = """
        if application "Music" is running then
            tell application "Music"
                if (count of artworks of current track) > 0 then
                    set artData to raw data of artwork 1 of current track
                    set fRef to open for access POSIX file "\(tmpPath)" with write permission
                    set eof fRef to 0
                    write artData to fRef
                    close access fRef
                    return "OK"
                end if
            end tell
        end if
        return ""
        """
        let res = await AsyncOSAScript.run(script)
        if res.output == "OK", FileManager.default.fileExists(atPath: tmpPath) {
            return URL(fileURLWithPath: tmpPath).absoluteString
        }
        return nil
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

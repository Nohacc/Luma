import AppKit
import Foundation

enum MediaSource: String, CaseIterable, Identifiable, Sendable {
    case spotify = "Spotify"
    case appleMusic = "Apple Music"
    case youtubeSafari = "YouTube · Safari"
    case youtubeChrome = "YouTube · Chrome"

    var id: String { rawValue }

    var shortLabel: String {
        switch self {
        case .spotify: return "Spotify"
        case .appleMusic: return "Apple Music"
        case .youtubeSafari: return "YouTube · Safari"
        case .youtubeChrome: return "YouTube · Chrome"
        }
    }

    var iconName: String {
        switch self {
        case .spotify: return "waveform.circle.fill"
        case .appleMusic: return "music.note"
        case .youtubeSafari: return "play.rectangle.fill"
        case .youtubeChrome: return "play.rectangle.fill"
        }
    }
}

struct MediaState: Equatable, Sendable {
    var source: MediaSource = .spotify
    var title: String = ""
    var subtitle: String = ""
    var isPlaying: Bool = false
    var position: Double = 0
    var positionAnchorDate: Date = Date()
    var duration: Double = 0
    var artworkURL: String? = nil
    var hasActiveTrack: Bool = false

    func interpolatedPosition(at now: Date) -> Double {
        guard duration > 0 else { return 0 }
        guard isPlaying else { return min(max(position, 0), duration) }
        let elapsed = max(0, now.timeIntervalSince(positionAnchorDate))
        return min(max(position + elapsed, 0), duration)
    }

    func interpolatedProgress(at now: Date) -> Double {
        guard duration > 0 else { return 0 }
        return min(max(interpolatedPosition(at: now) / duration, 0), 1)
    }

    var progress: Double {
        guard duration > 0 else { return 0 }
        return min(max(position / duration, 0), 1)
    }

    static func formatTime(_ seconds: Double) -> String {
        guard seconds.isFinite && seconds >= 0 else { return "0:00" }
        let total = Int(seconds)
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%d:%02d", m, s)
    }
}

struct ShelfItem: Identifiable, Equatable {
    let id: UUID
    let url: URL
    let name: String
    let isICS: Bool
    let isImage: Bool
    let isDirectory: Bool
    let addedAt: Date

    init(url: URL) {
        self.id = UUID()
        self.url = url
        self.name = url.lastPathComponent
        let ext = url.pathExtension.lowercased()
        self.isICS = (ext == "ics")
        self.isImage = ["png", "jpg", "jpeg", "webp", "heic", "gif", "tiff"].contains(ext)
        let resVals = try? url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
        self.isDirectory = (resVals?.isDirectory == true) && (resVals?.isPackage != true)
        self.addedAt = Date()
    }

    static func == (lhs: ShelfItem, rhs: ShelfItem) -> Bool {
        lhs.id == rhs.id && lhs.url == rhs.url
    }
}

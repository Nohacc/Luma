import Foundation
import Observation

enum NotchTab: String, CaseIterable, Identifiable {
    case music = "Music"
    case tkb = "TKB"
    case exams = "Exams"
    case shelf = "Shelf"

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .music: return "music.note"
        case .tkb: return "calendar"
        case .exams: return "graduationcap.fill"
        case .shelf: return "tray.and.arrow.down.fill"
        }
    }
}

@MainActor
@Observable
final class AppSettings {
    static let shared = AppSettings()

    private let defaults = UserDefaults.standard

    var hoverOpenDelayMs: Double {
        didSet { defaults.set(hoverOpenDelayMs, forKey: "hoverOpenDelayMs") }
    }
    var hoverCloseDelayMs: Double {
        didSet { defaults.set(hoverCloseDelayMs, forKey: "hoverCloseDelayMs") }
    }
    var hideInFullscreen: Bool {
        didSet { defaults.set(hideInFullscreen, forKey: "hideInFullscreen") }
    }
    var showMediaVisualizer: Bool {
        didSet { defaults.set(showMediaVisualizer, forKey: "showMediaVisualizer") }
    }
    var enableYouTubeMonitor: Bool {
        didSet { defaults.set(enableYouTubeMonitor, forKey: "enableYouTubeMonitor") }
    }
    var enableFloatingDropBox: Bool {
        didSet { defaults.set(enableFloatingDropBox, forKey: "enableFloatingDropBox") }
    }
    var dropBoxHoldDelaySeconds: Double {
        didSet { defaults.set(dropBoxHoldDelaySeconds, forKey: "dropBoxHoldDelaySeconds") }
    }
    var enableCalendarSync: Bool {
        didSet { defaults.set(enableCalendarSync, forKey: "enableCalendarSync") }
    }
    var calendarFilterKeyword: String {
        didSet { defaults.set(calendarFilterKeyword, forKey: "calendarFilterKeyword") }
    }

    private init() {
        self.hoverOpenDelayMs = defaults.object(forKey: "hoverOpenDelayMs") as? Double ?? 0.0
        self.hoverCloseDelayMs = defaults.object(forKey: "hoverCloseDelayMs") as? Double ?? 90.0
        self.hideInFullscreen = defaults.object(forKey: "hideInFullscreen") as? Bool ?? true
        self.showMediaVisualizer = defaults.object(forKey: "showMediaVisualizer") as? Bool ?? true
        self.enableYouTubeMonitor = defaults.object(forKey: "enableYouTubeMonitor") as? Bool ?? true
        self.enableFloatingDropBox = defaults.object(forKey: "enableFloatingDropBox") as? Bool ?? true
        self.dropBoxHoldDelaySeconds = defaults.object(forKey: "dropBoxHoldDelaySeconds") as? Double ?? 1.2
        self.enableCalendarSync = defaults.object(forKey: "enableCalendarSync") as? Bool ?? true
        self.calendarFilterKeyword = defaults.string(forKey: "calendarFilterKeyword") ?? "Lịch Thi"
    }
}

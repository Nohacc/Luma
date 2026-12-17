import AppKit
import Foundation
import Observation

enum NotchTab: String, CaseIterable, Identifiable {
    case music = "Nhạc"
    case tkb = "TKB"
    case exams = "Lịch thi"
    case shelf = "Tệp"
    case clipboard = "Nhớ tạm"

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .music: return "music.note"
        case .tkb: return "calendar"
        case .exams: return "graduationcap.fill"
        case .shelf: return "tray.and.arrow.down.fill"
        case .clipboard: return "doc.on.clipboard.fill"
        }
    }
}

enum LockScreenStyle: String, CaseIterable, Identifiable {
    case widget = "Gọn"
    case lyrics = "Lời bài hát"
    case artwork = "Bìa nhạc"

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .widget: return "rectangle.inset.bottomleading.filled"
        case .lyrics: return "quote.bubble.fill"
        case .artwork: return "photo.artframe"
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
    var showIdleAmbientWings: Bool {
        didSet {
            defaults.set(showIdleAmbientWings, forKey: "showIdleAmbientWings")
            NotchPanelController.shared.refreshNotchShape(animated: true)
        }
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
    var enableNotchHUD: Bool {
        didSet { defaults.set(enableNotchHUD, forKey: "enableNotchHUD") }
    }
    var replaceSystemHUD: Bool {
        didSet {
            defaults.set(replaceSystemHUD, forKey: "replaceSystemHUD")
            SystemHUDMonitor.shared.syncEventTapState()
        }
    }
    var enableClipboardMonitor: Bool {
        didSet { defaults.set(enableClipboardMonitor, forKey: "enableClipboardMonitor") }
    }
    var showInDock: Bool {
        didSet {
            defaults.set(showInDock, forKey: "showInDock")
            NSApp.setActivationPolicy(showInDock ? .regular : .accessory)
        }
    }
    var lockScreenStyleRaw: String {
        didSet { defaults.set(lockScreenStyleRaw, forKey: "lockScreenStyleRaw") }
    }

    var lockScreenStyle: LockScreenStyle {
        get { LockScreenStyle(rawValue: lockScreenStyleRaw) ?? .widget }
        set { lockScreenStyleRaw = newValue.rawValue }
    }

    private init() {
        self.hoverOpenDelayMs = defaults.object(forKey: "hoverOpenDelayMs") as? Double ?? 0.0
        self.hoverCloseDelayMs = defaults.object(forKey: "hoverCloseDelayMs") as? Double ?? 90.0
        self.hideInFullscreen = defaults.object(forKey: "hideInFullscreen") as? Bool ?? true
        self.showMediaVisualizer = defaults.object(forKey: "showMediaVisualizer") as? Bool ?? true
        self.showIdleAmbientWings = defaults.object(forKey: "showIdleAmbientWings") as? Bool ?? true
        self.enableYouTubeMonitor = defaults.object(forKey: "enableYouTubeMonitor") as? Bool ?? true
        self.enableFloatingDropBox = defaults.object(forKey: "enableFloatingDropBox") as? Bool ?? true
        self.dropBoxHoldDelaySeconds = defaults.object(forKey: "dropBoxHoldDelaySeconds") as? Double ?? 1.2
        self.enableCalendarSync = defaults.object(forKey: "enableCalendarSync") as? Bool ?? true
        self.calendarFilterKeyword = defaults.string(forKey: "calendarFilterKeyword") ?? "Lịch Thi"
        self.enableNotchHUD = defaults.object(forKey: "enableNotchHUD") as? Bool ?? true
        self.replaceSystemHUD = defaults.object(forKey: "replaceSystemHUD") as? Bool ?? true
        self.enableClipboardMonitor = defaults.object(forKey: "enableClipboardMonitor") as? Bool ?? true
        self.showInDock = defaults.object(forKey: "showInDock") as? Bool ?? false
        self.lockScreenStyleRaw = defaults.string(forKey: "lockScreenStyleRaw") ?? LockScreenStyle.widget.rawValue
    }
}

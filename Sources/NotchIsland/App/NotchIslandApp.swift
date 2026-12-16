import AppKit
@preconcurrency import QuickLookUI
import SwiftUI
import UniformTypeIdentifiers

@main
struct NotchIslandMain {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem?

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupStatusBarMenu()
        _ = MediaMonitor.shared
        _ = ExamStore.shared
        _ = BatteryMonitor.shared
        _ = ShelfStore.shared
        _ = MenuBarOverlapDetector.shared
        NotchPanelController.shared.start()
        DropBoxPanelController.shared.start()
        QuickLookPreviewController.shared.start()
        SystemHUDMonitor.shared.start()
        ClipboardStore.shared.start()
        // Pre-warm Lock Screen wallpaper/Aerial & hidden window shortly after launch so first open is 120fps instant
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
            LockScreenPanelController.shared.prewarm()
        }
    }

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool {
        true
    }

    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated {
            QLPreviewPanel.shared().dataSource = QuickLookPreviewController.shared
            QLPreviewPanel.shared().delegate = QuickLookPreviewController.shared
        }
    }

    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated {
            QLPreviewPanel.shared().dataSource = nil
            QLPreviewPanel.shared().delegate = nil
        }
    }

    private func setupStatusBarMenu() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
            button.image = NSImage(systemSymbolName: "waveform.path.ecg.rectangle", accessibilityDescription: "Luma")
            button.image?.isTemplate = true
            button.toolTip = "Luma"
        }

        let menu = NSMenu()
        menu.addItem(withTitle: "Mở / Thu gọn Luma", action: #selector(toggleNotch), keyEquivalent: "n")
        menu.addItem(withTitle: "Mở Hộp tệp nổi", action: #selector(openDropBox), keyEquivalent: "d")
        menu.addItem(withTitle: "Mở Màn hình khóa Luma", action: #selector(openLockScreen), keyEquivalent: "l")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Nhập TKB / Lịch thi (.ics)...", action: #selector(importICS), keyEquivalent: "i")
        menu.addItem(withTitle: "Đồng bộ Apple Calendar", action: #selector(syncCalendar), keyEquivalent: "r")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Cài đặt...", action: #selector(openSettings), keyEquivalent: ",")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Thoát Luma", action: #selector(quitApp), keyEquivalent: "q")

        for mi in menu.items {
            mi.target = self
        }

        item.menu = menu
        self.statusItem = item
    }

    @objc private func toggleNotch() {
        NotchPanelController.shared.toggleExpandedManually()
    }

    @objc private func openDropBox() {
        DropBoxPanelController.shared.showNearTopRightOrLastPosition()
    }

    @objc private func openLockScreen() {
        LockScreenPanelController.shared.toggle()
    }

    @objc private func importICS() {
        let panel = NSOpenPanel()
        panel.title = "Chọn tệp TKB hoặc Lịch thi (.ics)"
        panel.allowedContentTypes = [UTType(filenameExtension: "ics") ?? .data]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        NSApp.activate(ignoringOtherApps: true)
        if panel.runModal() == .OK {
            for url in panel.urls {
                _ = ExamStore.shared.importICS(from: url)
            }
            NotchPanelController.shared.vm.selectedTab = .exams
            NotchPanelController.shared.expand()
        }
    }

    @objc private func syncCalendar() {
        ExamStore.shared.syncFromAppleCalendar()
    }

    @objc private func openSettings() {
        SettingsWindowController.shared.show()
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }
}

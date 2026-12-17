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
        let showInDock = UserDefaults.standard.object(forKey: "showInDock") as? Bool ?? false
        app.setActivationPolicy(showInDock ? .regular : .accessory)
        app.run()
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem?

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupMainMenu()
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

    func applicationWillTerminate(_ notification: Notification) {
        let logURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/Luma.log")
        let line = "[\(ISO8601DateFormatter().string(from: Date()))] Luma terminated cleanly\n"
        if let data = line.data(using: .utf8) {
            if FileManager.default.fileExists(atPath: logURL.path),
               let handle = try? FileHandle(forWritingTo: logURL) {
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
                try? handle.close()
            } else {
                try? data.write(to: logURL)
            }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        NotchPanelController.shared.toggleExpandedManually()
        return true
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        let toggleItem = NSMenuItem(title: "Mở / Thu gọn Luma", action: #selector(toggleNotch), keyEquivalent: "")
        toggleItem.target = self
        menu.addItem(toggleItem)

        let lockItem = NSMenuItem(title: "Mở Màn hình khóa Luma", action: #selector(openLockScreen), keyEquivalent: "")
        lockItem.target = self
        menu.addItem(lockItem)

        let settingsItem = NSMenuItem(title: "Cài đặt...", action: #selector(openSettings), keyEquivalent: "")
        settingsItem.target = self
        menu.addItem(settingsItem)
        return menu
    }

    private func setupMainMenu() {
        let mainMenu = NSMenu()
        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)

        let appMenu = NSMenu(title: "Luma")
        let toggleItem = NSMenuItem(title: "Mở / Thu gọn Luma", action: #selector(toggleNotch), keyEquivalent: "n")
        toggleItem.target = self
        appMenu.addItem(toggleItem)

        let settingsItem = NSMenuItem(title: "Cài đặt...", action: #selector(openSettings), keyEquivalent: ",")
        settingsItem.target = self
        appMenu.addItem(settingsItem)

        appMenu.addItem(.separator())

        let quitItem = NSMenuItem(title: "Thoát Luma", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        appMenu.addItem(quitItem)

        appMenuItem.submenu = appMenu
        NSApp.mainMenu = mainMenu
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

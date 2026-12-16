import AppKit
import Foundation
@preconcurrency import QuickLookUI

/// Native macOS Quick Look (`QLPreviewPanel`) controller for Hộp tệp & Khay tệp.
/// Supports:
/// - Pressing `Space` while hovering or selecting any file/folder in Hộp tệp or Khay tệp
/// - Pressing `Space` again (or `Esc`) to close immediately
/// - Arrow keys `←` / `→` to browse across all items currently in Hộp tệp
/// - Works seamlessly for files (PDF, images, videos, docs, code, `.ics`, archives) AND folders!
@MainActor
final class QuickLookPreviewController: NSObject, QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    static let shared = QuickLookPreviewController()

    private var previewURLs: [NSURL] = []
    private var localKeyMonitor: Any?
    private var globalKeyMonitor: Any?
    private var panelCloseObserver: NSObjectProtocol?
    private var panelResizeObserver: NSObjectProtocol?
    private var panelVisibilityTimer: Timer?
    private var lastSpaceToggleAt: CFAbsoluteTime = 0

    var isPreviewVisible: Bool {
        QLPreviewPanel.sharedPreviewPanelExists() && QLPreviewPanel.shared().isVisible
    }

    private override init() {
        super.init()
    }

    func start() {
        installSpacebarMonitors()
    }

    func togglePreview(for preferredItem: ShelfItem? = nil) {
        let now = CFAbsoluteTimeGetCurrent()
        // Debounce rapid double triggers (e.g. if both local + global monitors fire for same keystroke)
        if (now - lastSpaceToggleAt) < 0.14 { return }
        lastSpaceToggleAt = now

        if isPreviewVisible {
            // If user explicitly targeted a different item while preview is open, jump to it; otherwise close!
            if let preferredItem,
               let newIndex = previewURLs.firstIndex(where: { ($0 as URL) == preferredItem.url }),
               QLPreviewPanel.shared().currentPreviewItemIndex != newIndex {
                QLPreviewPanel.shared().currentPreviewItemIndex = newIndex
                QLPreviewPanel.shared().reloadData()
                return
            }
            closePreview()
            return
        }

        let items = ShelfStore.shared.items
        guard !items.isEmpty else { return }

        let targetItem: ShelfItem
        if let preferredItem {
            targetItem = preferredItem
        } else if let hoveredID = ShelfStore.shared.hoveredItemID,
                  let found = items.first(where: { $0.id == hoveredID }) {
            targetItem = found
        } else if let selectedID = ShelfStore.shared.selectedItemID,
                  let found = items.first(where: { $0.id == selectedID }) {
            targetItem = found
        } else {
            targetItem = items[0]
        }

        previewURLs = items.map { $0.url as NSURL }
        let startIdx = items.firstIndex(where: { $0.id == targetItem.id }) ?? 0
        ShelfStore.shared.selectedItemID = targetItem.id

        guard let panel = QLPreviewPanel.shared() else { return }
        // Keep Quick Look above both NotchPanel (+3) and DropBoxPanel (+5)
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.mainMenuWindow)) + 6)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        NSApp.activate()
        if let dropPanel = DropBoxPanelController.shared.dropBoxWindow, DropBoxPanelController.shared.state.isVisible {
            dropPanel.makeKey()
        }

        panel.updateController()
        panel.dataSource = self
        panel.delegate = self
        panel.reloadData()
        panel.currentPreviewItemIndex = startIdx
        panel.makeKeyAndOrderFront(nil)
        panel.orderFrontRegardless()

        // Immediately slide Hộp tệp out of the way (and re-adjust whenever QLPreviewPanel resizes to fit the image/PDF!)
        DropBoxPanelController.shared.dodgeForQuickLook(previewFrame: panel.frame, quickLookWindowNumber: panel.windowNumber)
        startMonitoringPreviewClose(panel: panel)

        Task {
            for delayMs in [140, 360] {
                try? await Task.sleep(for: .milliseconds(delayMs))
                if self.isPreviewVisible, let p = QLPreviewPanel.shared() {
                    DropBoxPanelController.shared.dodgeForQuickLook(previewFrame: p.frame, quickLookWindowNumber: p.windowNumber)
                }
            }
        }
    }

    func closePreview() {
        stopMonitoringPreviewClose()
        if QLPreviewPanel.sharedPreviewPanelExists() {
            let panel = QLPreviewPanel.shared()
            if panel?.isVisible == true {
                panel?.orderOut(nil)
            }
        }
        DropBoxPanelController.shared.restoreAfterQuickLook()
    }

    private func startMonitoringPreviewClose(panel: QLPreviewPanel) {
        stopMonitoringPreviewClose()
        panelCloseObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: panel,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.stopMonitoringPreviewClose()
                DropBoxPanelController.shared.restoreAfterQuickLook()
            }
        }
        panelResizeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResizeNotification,
            object: panel,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isPreviewVisible, let p = QLPreviewPanel.shared() else { return }
                DropBoxPanelController.shared.dodgeForQuickLook(previewFrame: p.frame, quickLookWindowNumber: p.windowNumber)
            }
        }
        // Also poll visibility lightly while Quick Look is open because clicking QL's `×` calls orderOut (not always willClose)
        panelVisibilityTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if !self.isPreviewVisible {
                    self.stopMonitoringPreviewClose()
                    DropBoxPanelController.shared.restoreAfterQuickLook()
                }
            }
        }
    }

    private func stopMonitoringPreviewClose() {
        if let obs = panelCloseObserver {
            NotificationCenter.default.removeObserver(obs)
            panelCloseObserver = nil
        }
        if let obs = panelResizeObserver {
            NotificationCenter.default.removeObserver(obs)
            panelResizeObserver = nil
        }
        panelVisibilityTimer?.invalidate()
        panelVisibilityTimer = nil
    }

    /// Returns the best item to Quick Look if Space is pressed right now, or `nil` if cursor isn't on Hộp tệp / Khay tệp.
    private func resolveSpacebarTargetIfActive() -> ShelfItem? {
        let shelf = ShelfStore.shared
        guard !shelf.items.isEmpty else { return nil }

        // 1. Cursor directly hovering a file/folder card in Hộp tệp or Khay tệp
        if let hoveredID = shelf.hoveredItemID,
           let item = shelf.items.first(where: { $0.id == hoveredID }) {
            return item
        }

        // 2. Cursor anywhere inside visible Hộp tệp window
        if DropBoxPanelController.shared.state.isVisible,
           let frame = DropBoxPanelController.shared.dropBoxWindow?.frame,
           frame.contains(NSEvent.mouseLocation) {
            if let selID = shelf.selectedItemID, let sel = shelf.items.first(where: { $0.id == selID }) {
                return sel
            }
            return shelf.items.first
        }

        // 3. Hộp tệp window is currently key (user clicked a card inside Hộp tệp)
        if DropBoxPanelController.shared.state.isVisible,
           DropBoxPanelController.shared.dropBoxWindow?.isKeyWindow == true {
            if let selID = shelf.selectedItemID, let sel = shelf.items.first(where: { $0.id == selID }) {
                return sel
            }
            return shelf.items.first
        }

        // 4. NotchPanel is expanded on the Tệp tab and cursor is inside it
        if NotchPanelController.shared.vm.isExpanded,
           NotchPanelController.shared.vm.selectedTab == .shelf,
           !NotchPanelController.shared.vm.isCameraMirrorOpen {
            if let selID = shelf.selectedItemID, let sel = shelf.items.first(where: { $0.id == selID }) {
                return sel
            }
            return shelf.items.first
        }

        return nil
    }

    private func installSpacebarMonitors() {
        // Local keyDown monitor: catches Spacebar cleanly when Hộp tệp or Quick Look panel is key (consumes Space!)
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            guard let self else { return event }
            let cleanMods = event.modifierFlags.intersection([.command, .control, .option])
            if event.keyCode == 49 && cleanMods.isEmpty { // Spacebar
                if self.isPreviewVisible {
                    self.closePreview()
                    return nil
                }
                if let target = self.resolveSpacebarTargetIfActive() {
                    self.togglePreview(for: target)
                    return nil
                }
            } else if event.keyCode == 53 && self.isPreviewVisible { // Escape
                self.closePreview()
                return nil
            }
            return event
        }

        // Global keyDown monitor: allows hover-over-card + Space even while another app is frontmost (when Accessibility enabled)
        globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self else { return }
                let cleanMods = event.modifierFlags.intersection([.command, .control, .option])
                guard event.keyCode == 49 && cleanMods.isEmpty else { return }
                if self.isPreviewVisible {
                    self.closePreview()
                    return
                }
                if let target = self.resolveSpacebarTargetIfActive() {
                    self.togglePreview(for: target)
                }
            }
        }
    }

    // MARK: - QLPreviewPanelDataSource

    nonisolated func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        MainActor.assumeIsolated {
            self.previewURLs.count
        }
    }

    nonisolated func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        MainActor.assumeIsolated {
            guard self.previewURLs.indices.contains(index) else { return nil }
            return self.previewURLs[index]
        }
    }

    // MARK: - QLPreviewPanelDelegate

    nonisolated func previewPanel(_ panel: QLPreviewPanel!, handle event: NSEvent!) -> Bool {
        guard let event, event.type == .keyDown else { return false }
        let keyCode = event.keyCode
        return MainActor.assumeIsolated {
            if keyCode == 49 { // Spacebar closes Quick Look
                self.closePreview()
                return true
            }
            if keyCode == 123 { // Left arrow -> previous item
                let ql = QLPreviewPanel.shared()
                let cur = ql?.currentPreviewItemIndex ?? 0
                if cur > 0 {
                    ql?.currentPreviewItemIndex = cur - 1
                    return true
                }
            }
            if keyCode == 124 { // Right arrow -> next item
                let ql = QLPreviewPanel.shared()
                let cur = ql?.currentPreviewItemIndex ?? 0
                if cur + 1 < self.previewURLs.count {
                    ql?.currentPreviewItemIndex = cur + 1
                    return true
                }
            }
            return false
        }
    }
}

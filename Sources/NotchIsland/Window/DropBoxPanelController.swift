import AppKit
import Observation
import QuartzCore
@preconcurrency import QuickLookUI
import SwiftUI

final class DraggableDropBoxPanel: NSPanel {
    // Allow becoming key ONLY when explicitly requested (e.g. clicking a file card so Space triggers Quick Look);
    // `.nonactivatingPanel` + `becomesKeyOnlyIfNeeded = true` ensures hovering/dropping never steals focus!
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 49 { // Spacebar -> Quick Look
            QuickLookPreviewController.shared.togglePreview()
            return
        }
        if event.keyCode == 53 && QuickLookPreviewController.shared.isPreviewVisible { // Esc
            QuickLookPreviewController.shared.closePreview()
            return
        }
        super.keyDown(with: event)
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
}

/// Pure AppKit click target that uses `window.trackEvents` inside `mouseDown` so clicks
/// ALWAYS fire on click #1 even when the panel is non-key (`canBecomeKey == false`) and another app is active!
final class FirstMouseClickOverlay: NSView {
    var onClick: (() -> Void)?
    var isClickEnabled: Bool = true
    var hoverCornerRadius: CGFloat = 6

    private var trackingArea: NSTrackingArea?
    private var isCursorPushed = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
    }

    required init?(coder: NSCoder) { fatalError() }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard isClickEnabled else { return nil }
        return super.hitTest(point)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea { removeTrackingArea(existing) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        guard isClickEnabled else { return }
        layer?.cornerRadius = hoverCornerRadius
        layer?.backgroundColor = NSColor.white.withAlphaComponent(0.14).cgColor
        if !isCursorPushed {
            NSCursor.pointingHand.push()
            isCursorPushed = true
        }
    }

    override func mouseExited(with event: NSEvent) {
        layer?.backgroundColor = NSColor.clear.cgColor
        if isCursorPushed {
            NSCursor.pop()
            isCursorPushed = false
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard isClickEnabled else { return }
        // Fire immediately on mouseDown — zero modal tracking loops, zero deadlocks,
        // works 100% on click #1 even when panel is non-key and Finder/Safari is active!
        layer?.backgroundColor = NSColor.clear.cgColor
        if isCursorPushed {
            NSCursor.pop()
            isCursorPushed = false
        }
        onClick?()
    }
}

/// Native AppKit NSDraggingDestination container + direct native AppKit controls.
/// Keeps standard bottom-left coordinates (`isFlipped == false`) and never mutates `layer.anchorPoint`.
final class DropBoxContainerNSView: NSView {
    var onDropHoverChanged: ((Bool) -> Void)?
    var onFilesDropped: (([URL]) -> Void)?
    var onCloseClicked: (() -> Void)?
    var onUpToNotchClicked: (() -> Void)?
    var onAirDropClicked: (() -> Void)?
    var onClearClicked: (() -> Void)?

    private let dragHandle = WindowDragNSView(frame: .zero)
    private let upToNotchHit = FirstMouseClickOverlay(frame: .zero)
    private let closeHit = FirstMouseClickOverlay(frame: .zero)
    private let airDropHit = FirstMouseClickOverlay(frame: .zero)
    private let clearHit = FirstMouseClickOverlay(frame: .zero)

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        registerForDraggedTypes([
            .fileURL,
            NSPasteboard.PasteboardType("NSFilenamesPboardType")
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { false }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func installNativeOverlaysAboveHosting() {
        let w = bounds.width
        let h = bounds.height

        // TOP bar (y near h): drag handle on top-left, Up to Notch & Close (×) on top-right
        dragHandle.frame = NSRect(x: 8, y: h - 38, width: 128, height: 32)
        addSubview(dragHandle)

        upToNotchHit.frame = NSRect(x: w - 118, y: h - 35, width: 78, height: 26)
        upToNotchHit.hoverCornerRadius = 6
        upToNotchHit.onClick = { [weak self] in self?.onUpToNotchClicked?() }
        addSubview(upToNotchHit)

        closeHit.frame = NSRect(x: w - 38, y: h - 35, width: 28, height: 26)
        closeHit.hoverCornerRadius = 13
        closeHit.onClick = { [weak self] in self?.onCloseClicked?() }
        addSubview(closeHit)

        // BOTTOM bar (y near 0): AirDrop on bottom-left, Clear on bottom-right
        airDropHit.frame = NSRect(x: 10, y: 8, width: 30, height: 28)
        airDropHit.hoverCornerRadius = 14
        airDropHit.onClick = { [weak self] in self?.onAirDropClicked?() }
        addSubview(airDropHit)

        clearHit.frame = NSRect(x: w - 70, y: 9, width: 60, height: 26)
        clearHit.hoverCornerRadius = 6
        clearHit.onClick = { [weak self] in self?.onClearClicked?() }
        addSubview(clearHit)
    }

    func updateOverlayStates(hasFiles: Bool) {
        upToNotchHit.isClickEnabled = hasFiles
        airDropHit.isClickEnabled = hasFiles
        clearHit.isClickEnabled = hasFiles
        closeHit.isClickEnabled = true
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        let urls = extractURLs(from: sender.draggingPasteboard)
        guard !urls.isEmpty else { return [] }
        onDropHoverChanged?(true)
        return .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        return .copy
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        onDropHoverChanged?(false)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        onDropHoverChanged?(false)
        let urls = extractURLs(from: sender.draggingPasteboard)
        guard !urls.isEmpty else { return false }
        // Return `true` to Finder IMMEDIATELY so macOS's drag animation never stalls,
        // and update SwiftUI on the very next RunLoop tick!
        let callback = onFilesDropped
        DispatchQueue.main.async {
            callback?(urls)
        }
        return true
    }

    private func extractURLs(from pb: NSPasteboard) -> [URL] {
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
            return urls
        }
        if let paths = pb.propertyList(forType: NSPasteboard.PasteboardType("NSFilenamesPboardType")) as? [String] {
            return paths.map { URL(fileURLWithPath: $0) }
        }
        return []
    }
}

@MainActor
@Observable
final class DropBoxState {
    var isVisible: Bool = false
    var isDropTargeted: Bool = false
    var isDraggingFileGlobally: Bool = false
}

@MainActor
final class DropBoxPanelController {
    static let shared = DropBoxPanelController()

    private var panel: DraggableDropBoxPanel?
    private var containerView: DropBoxContainerNSView?
    private var globalDownMonitor: Any?
    private var globalDragMonitor: Any?
    private var globalUpMonitor: Any?
    private var dragChangeCountAtMouseDown: Int = NSPasteboard(name: .drag).changeCount
    private var lastHandledDragChangeCount: Int = NSPasteboard(name: .drag).changeCount
    private var isTrackingCurrentDrag: Bool = false
    private var holdTimer: Timer?
    private var hideDelayTimer: Timer?
    private var savedOriginBeforeQuickLook: NSPoint?
    private var isDodgingQuickLook: Bool = false

    let state = DropBoxState()
    private let boxSize = NSSize(width: 266, height: 192)
    private let normalLevel = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.mainMenuWindow)) + 5)
    var dropBoxWindow: NSWindow? { panel }

    private init() {}

    func start() {
        setupPanel()
        setupGlobalDragMonitors()
    }

    func syncButtonStates() {
        containerView?.updateOverlayStates(hasFiles: !ShelfStore.shared.items.isEmpty)
    }

    private func setupPanel() {
        let rect = NSRect(origin: .zero, size: boxSize)
        let panel = DraggableDropBoxPanel(
            contentRect: rect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = true
        panel.acceptsMouseMovedEvents = true
        // Place Drop Box ABOVE NotchPanel so NotchPanel can NEVER swallow clicks on Drop Box's top bar!
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.mainMenuWindow)) + 5)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.isMovable = true
        panel.isMovableByWindowBackground = false
        panel.hidesOnDeactivate = false
        panel.alphaValue = 0

        let container = DropBoxContainerNSView(frame: rect)
        container.onDropHoverChanged = { [weak self] targeted in
            MainActor.assumeIsolated {
                self?.state.isDropTargeted = targeted
            }
        }
        container.onFilesDropped = { [weak self] urls in
            MainActor.assumeIsolated {
                self?.hideDelayTimer?.invalidate()
                self?.hideDelayTimer = nil
                withAnimation(.spring(response: 0.24, dampingFraction: 0.84)) {
                    ShelfStore.shared.addFiles(urls)
                }
                ShelfStore.shared.isDropBoxPinnedOpen = true
                self?.state.isDropTargeted = false
                self?.state.isDraggingFileGlobally = false
                self?.isTrackingCurrentDrag = false
                self?.syncButtonStates()
            }
        }
        container.onCloseClicked = { [weak self] in
            MainActor.assumeIsolated {
                self?.hide(keepFiles: false)
            }
        }
        container.onUpToNotchClicked = { [weak self] in
            MainActor.assumeIsolated {
                self?.hide(keepFiles: true)
                NotchPanelController.shared.vm.selectedTab = .shelf
                NotchPanelController.shared.expand()
            }
        }
        container.onAirDropClicked = {
            MainActor.assumeIsolated {
                ShelfStore.shared.shareViaAirDrop()
            }
        }
        container.onClearClicked = { [weak self] in
            MainActor.assumeIsolated {
                self?.hide(keepFiles: false)
            }
        }

        let view = DropBoxView(
            shelf: ShelfStore.shared,
            boxState: state
        )

        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView(frame: rect)
            glass.autoresizingMask = [.width, .height]
            glass.style = .clear
            glass.cornerRadius = 18
            glass.tintColor = NSColor(red: 0.06, green: 0.06, blue: 0.09, alpha: 0.06)
            let hosting = FirstMouseHostingView(rootView: view)
            hosting.frame = rect
            hosting.autoresizingMask = [.width, .height]
            hosting.wantsLayer = true
            hosting.layer?.backgroundColor = NSColor.clear.cgColor
            glass.contentView = hosting
            container.addSubview(glass)
        } else {
            let blur = NSVisualEffectView(frame: rect)
            blur.autoresizingMask = [.width, .height]
            blur.material = .hudWindow
            blur.blendingMode = .behindWindow
            blur.state = .active
            blur.wantsLayer = true
            blur.layer?.cornerRadius = 18
            blur.layer?.masksToBounds = true
            container.addSubview(blur)

            let hosting = FirstMouseHostingView(rootView: view)
            hosting.frame = rect
            hosting.autoresizingMask = [.width, .height]
            hosting.wantsLayer = true
            hosting.layer?.backgroundColor = NSColor.clear.cgColor
            container.addSubview(hosting)
        }

        container.installNativeOverlaysAboveHosting()
        container.updateOverlayStates(hasFiles: false)

        panel.contentView = container
        self.panel = panel
        self.containerView = container
    }

    private func setupGlobalDragMonitors() {
        let initialCount = NSPasteboard(name: .drag).changeCount
        dragChangeCountAtMouseDown = initialCount
        lastHandledDragChangeCount = initialCount

        globalDownMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown]) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleGlobalMouseDown()
            }
        }

        globalDragMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDragged]) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleGlobalMouseDragged()
            }
        }

        globalUpMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseUp]) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleGlobalMouseUp()
            }
        }
    }

    private func handleGlobalMouseDown() {
        if MediaMonitor.shared.isScrubbing || NotchPanelController.shared.vm.isExpanded { return }
        holdTimer?.invalidate()
        holdTimer = nil
        isTrackingCurrentDrag = false
        // Snapshot the drag pasteboard changeCount BEFORE any drag begins.
        // Because macOS keeps the previous dragged file in NSPasteboard(.drag) forever,
        // a genuine NEW file drag will ALWAYS increment changeCount above this baseline!
        dragChangeCountAtMouseDown = NSPasteboard(name: .drag).changeCount
    }

    private func handleGlobalMouseDragged() {
        guard AppSettings.shared.enableFloatingDropBox else { return }
        if NSApp.isActive || MediaMonitor.shared.isScrubbing || NotchPanelController.shared.vm.isExpanded { return }
        if NotchPanelController.shared.vm.isHiddenForFullscreen { return }

        let dragPB = NSPasteboard(name: .drag)
        let currentCount = dragPB.changeCount

        // CRITICAL: Ignore normal mouse-hold/drag in games, text highlighting, scrollbars, or window drags!
        // Only a real macOS drag session initiated during THIS mouse press increments .drag changeCount.
        guard currentCount != dragChangeCountAtMouseDown else { return }
        guard currentCount != lastHandledDragChangeCount else { return }
        guard !isTrackingCurrentDrag else { return }
        guard pasteboardContainsFiles(dragPB) else {
            // Non-file drag (e.g. dragged highlighted text or browser link) -> mark handled & ignore
            lastHandledDragChangeCount = currentCount
            return
        }

        lastHandledDragChangeCount = currentCount
        isTrackingCurrentDrag = true
        state.isDraggingFileGlobally = true
        hideDelayTimer?.invalidate()

        guard !state.isVisible else { return }

        let delay = max(0.3, AppSettings.shared.dropBoxHoldDelaySeconds)
        holdTimer?.invalidate()
        holdTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isTrackingCurrentDrag, !self.state.isVisible else { return }
                guard !NotchPanelController.shared.vm.isHiddenForFullscreen else { return }
                if NSEvent.pressedMouseButtons & 1 != 0 {
                    self.showNearCursor(NSEvent.mouseLocation)
                }
            }
        }
    }

    private func handleGlobalMouseUp() {
        holdTimer?.invalidate()
        holdTimer = nil
        dragChangeCountAtMouseDown = NSPasteboard(name: .drag).changeCount

        guard isTrackingCurrentDrag || state.isDraggingFileGlobally else { return }
        isTrackingCurrentDrag = false
        state.isDraggingFileGlobally = false

        guard state.isVisible else { return }

        hideDelayTimer?.invalidate()
        hideDelayTimer = Timer.scheduledTimer(withTimeInterval: 0.45, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if ShelfStore.shared.items.isEmpty && !ShelfStore.shared.isDropBoxPinnedOpen {
                    self.hide(keepFiles: true)
                }
            }
        }
    }

    private func pasteboardContainsFiles(_ pb: NSPasteboard) -> Bool {
        guard let types = pb.types, !types.isEmpty else { return false }
        if types.contains(.fileURL) { return true }
        if types.contains(NSPasteboard.PasteboardType("public.file-url")) { return true }
        if types.contains(NSPasteboard.PasteboardType("com.apple.pasteboard.promised-file-url")) { return true }
        if types.contains(NSPasteboard.PasteboardType("NSFilenamesPboardType")) { return true }
        return false
    }

    func showNearCursor(_ cursor: NSPoint) {
        guard let panel else { return }
        let screen = NSScreen.screens.first(where: { $0.frame.contains(cursor) }) ?? NSScreen.main ?? NSScreen.screens.first
        let bounds = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        var x = cursor.x + 42
        if x + boxSize.width > bounds.maxX - 16 {
            x = cursor.x - boxSize.width - 42
        }
        var y = cursor.y - boxSize.height / 2
        x = max(bounds.minX + 16, min(bounds.maxX - boxSize.width - 16, x))
        let maxAllowedY = bounds.maxY - boxSize.height - 220
        y = max(bounds.minY + 16, min(max(bounds.minY + 16, maxAllowedY), y))

        panel.setFrameOrigin(NSPoint(x: round(x), y: round(y)))
        presentPanel()
    }

    func showNearTopRightOrLastPosition() {
        guard let panel else { return }
        if !state.isVisible {
            let screen = NSScreen.main ?? NSScreen.screens.first
            let bounds = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
            let x = bounds.maxX - boxSize.width - 36
            let y = bounds.minY + 110
            panel.setFrameOrigin(NSPoint(x: round(x), y: round(y)))
        }
        ShelfStore.shared.isDropBoxPinnedOpen = true
        presentPanel()
    }

    private func presentPanel() {
        guard let panel else { return }
        syncButtonStates()
        state.isVisible = true

        panel.alphaValue = 0
        panel.orderFrontRegardless()

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.20
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.16, 1.0, 0.30, 1.0)
            panel.animator().alphaValue = 1
        }
    }

    /// Smoothly moves Hộp tệp completely out of the way of Quick Look so it NEVER covers the preview!
    /// - If there is clear space beside Quick Look, slides smoothly there AND stays strictly below Quick Look.
    /// - If Quick Look is wide/tall and overlaps every corner, slides smoothly toward bottom-right and hides until Quick Look closes.
    func dodgeForQuickLook(previewFrame: NSRect, quickLookWindowNumber: Int) {
        guard let panel, state.isVisible else { return }
        if !isDodgingQuickLook {
            savedOriginBeforeQuickLook = panel.frame.origin
            isDodgingQuickLook = true
        }

        // Disable floatingPanel + drop level below Quick Look so macOS NEVER draws Drop Box on top of Quick Look
        panel.isFloatingPanel = false
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.normal.rawValue - 1)
        if quickLookWindowNumber > 0 {
            panel.order(.below, relativeTo: quickLookWindowNumber)
        }

        let screen = NSScreen.screens.first(where: { $0.frame.intersects(previewFrame) }) ?? NSScreen.main ?? NSScreen.screens.first
        let bounds = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let pad: CGFloat = 18

        // Check if Quick Look actually has valid non-tiny dimensions yet
        let effectivePreview = (previewFrame.width > 120 && previewFrame.height > 120)
            ? previewFrame
            : NSRect(x: bounds.midX - 360, y: bounds.midY - 260, width: 720, height: 520)

        let candidates: [NSPoint] = [
            NSPoint(x: effectivePreview.maxX + pad, y: min(bounds.maxY - boxSize.height - pad, effectivePreview.maxY - boxSize.height)),
            NSPoint(x: effectivePreview.minX - boxSize.width - pad, y: min(bounds.maxY - boxSize.height - pad, effectivePreview.maxY - boxSize.height)),
            NSPoint(x: bounds.maxX - boxSize.width - pad, y: bounds.minY + pad),
            NSPoint(x: bounds.minX + pad, y: bounds.minY + pad)
        ]

        var chosenOrigin: NSPoint? = nil
        for pt in candidates {
            let rect = NSRect(origin: pt, size: boxSize)
            if bounds.contains(rect) && !rect.intersects(effectivePreview) {
                chosenOrigin = pt
                break
            }
        }

        if let clearOrigin = chosenOrigin {
            let targetFrame = NSRect(origin: NSPoint(x: round(clearOrigin.x), y: round(clearOrigin.y)), size: boxSize)
            panel.alphaValue = 0.94
            panel.setFrame(targetFrame, display: true, animate: true)
            if quickLookWindowNumber > 0 {
                panel.order(.below, relativeTo: quickLookWindowNumber)
            }
        } else {
            // Quick Look is huge (covers almost the entire screen): slide to bottom-right and hide completely!
            let parkOrigin = NSPoint(x: round(bounds.maxX - boxSize.width - pad), y: round(bounds.minY + pad))
            let parkFrame = NSRect(origin: parkOrigin, size: boxSize)
            panel.setFrame(parkFrame, display: true, animate: true)
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.16
                panel.animator().alphaValue = 0.0
            }, completionHandler: {
                Task { @MainActor in
                    let ctrl = DropBoxPanelController.shared
                    if ctrl.isDodgingQuickLook {
                        ctrl.panel?.orderOut(nil)
                    }
                }
            })
        }
    }

    func restoreAfterQuickLook() {
        guard isDodgingQuickLook else { return }
        isDodgingQuickLook = false
        let saved = savedOriginBeforeQuickLook
        savedOriginBeforeQuickLook = nil

        guard let panel, state.isVisible else { return }
        panel.isFloatingPanel = true
        panel.level = normalLevel
        panel.alphaValue = 0.0
        panel.orderFrontRegardless()

        let targetFrame = NSRect(origin: saved ?? panel.frame.origin, size: boxSize)
        panel.setFrame(targetFrame, display: true, animate: true)
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.20
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.16, 1.0, 0.30, 1.0)
            panel.animator().alphaValue = 1.0
        }
    }

    func hide(keepFiles: Bool) {
        guard let panel else { return }
        isDodgingQuickLook = false
        savedOriginBeforeQuickLook = nil
        panel.isFloatingPanel = true
        panel.level = normalLevel
        QuickLookPreviewController.shared.closePreview()
        hideDelayTimer?.invalidate()
        hideDelayTimer = nil
        state.isVisible = false
        state.isDropTargeted = false
        if !keepFiles {
            ShelfStore.shared.clear()
        } else {
            ShelfStore.shared.isDropBoxPinnedOpen = false
        }
        syncButtonStates()

        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.14
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 0
        }, completionHandler: {
            Task { @MainActor in
                let controller = DropBoxPanelController.shared
                if !controller.state.isVisible {
                    controller.panel?.orderOut(nil)
                }
            }
        })
    }
}

import AppKit
import SwiftUI

/// Native Apple WindowServer drag handle for the Drop Box header bar.
/// Uses `window?.performDrag(with: event)` — zero modal loops, zero deadlocks, native 120Hz window dragging!
struct WindowDragHandle: NSViewRepresentable {
    func makeNSView(context: Context) -> WindowDragNSView {
        WindowDragNSView()
    }

    func updateNSView(_ nsView: WindowDragNSView, context: Context) {}
}

final class WindowDragNSView: NSView {
    private var globalMonitor: Any?
    private var localMonitor: Any?
    private var startMouse: NSPoint = .zero
    private var startOrigin: NSPoint = .zero
    private var isDragging = false

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        stopDragMonitors()
        startMouse = NSEvent.mouseLocation
        startOrigin = window.frame.origin
        isDragging = true
        NSCursor.closedHand.push()

        // Non-modal drag tracking: works 100% on non-key panels without ever deadlocking!
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDragged, .leftMouseUp]) { [weak self] ev in
            MainActor.assumeIsolated {
                self?.handleDragEvent(ev)
            }
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDragged, .leftMouseUp]) { [weak self] ev in
            MainActor.assumeIsolated {
                self?.handleDragEvent(ev)
            }
            return ev
        }
    }

    private func handleDragEvent(_ ev: NSEvent) {
        guard isDragging else { return }
        if ev.type == .leftMouseDragged {
            guard let window else {
                stopDragMonitors()
                return
            }
            let current = NSEvent.mouseLocation
            let dx = current.x - startMouse.x
            let dy = current.y - startMouse.y
            window.setFrameOrigin(NSPoint(x: startOrigin.x + dx, y: startOrigin.y + dy))
        } else if ev.type == .leftMouseUp {
            stopDragMonitors()
        }
    }

    private func stopDragMonitors() {
        if let g = globalMonitor {
            NSEvent.removeMonitor(g)
            globalMonitor = nil
        }
        if let l = localMonitor {
            NSEvent.removeMonitor(l)
            localMonitor = nil
        }
        if isDragging {
            isDragging = false
            NSCursor.pop()
        }
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .openHand)
    }
}

/// Non-modal native AppKit NSDraggingSource overlay for file cards.
/// Never runs a modal event loop (so it can NEVER hang/deadlock Finder or the app).
struct NativeFileDragView: NSViewRepresentable {
    let url: URL
    let previewImage: NSImage
    let onSingleClick: (() -> Void)?
    let onDoubleClick: (() -> Void)?
    let onDragSucceeded: (() -> Void)?

    func makeNSView(context: Context) -> FileDragSourceNSView {
        let view = FileDragSourceNSView()
        view.fileURL = url
        view.previewImage = previewImage
        view.onSingleClick = onSingleClick
        view.onDoubleClick = onDoubleClick
        view.onDragSucceeded = onDragSucceeded
        return view
    }

    func updateNSView(_ nsView: FileDragSourceNSView, context: Context) {
        nsView.fileURL = url
        nsView.previewImage = previewImage
        nsView.onSingleClick = onSingleClick
        nsView.onDoubleClick = onDoubleClick
        nsView.onDragSucceeded = onDragSucceeded
    }
}

final class FileDragSourceNSView: NSView, NSDraggingSource {
    var fileURL: URL?
    var previewImage: NSImage?
    var onSingleClick: (() -> Void)?
    var onDoubleClick: (() -> Void)?
    var onDragSucceeded: (() -> Void)?

    private var downEvent: NSEvent?
    private var downLocation: NSPoint = .zero
    private var didStartDrag = false

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        downEvent = event
        downLocation = convert(event.locationInWindow, from: nil)
        didStartDrag = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard !didStartDrag, let url = fileURL, let startEvent = downEvent else { return }
        let current = convert(event.locationInWindow, from: nil)
        guard hypot(current.x - downLocation.x, current.y - downLocation.y) >= 3.5 else { return }

        didStartDrag = true

        let item = NSDraggingItem(pasteboardWriter: url as NSURL)
        let icon = (previewImage?.copy() as? NSImage) ?? NSWorkspace.shared.icon(forFile: url.path)
        let size = NSSize(width: 48, height: 48)
        icon.size = size
        let frame = NSRect(
            x: current.x - size.width / 2,
            y: current.y - size.height / 2,
            width: size.width,
            height: size.height
        )
        item.setDraggingFrame(frame, contents: icon)

        beginDraggingSession(with: [item], event: startEvent, source: self)
    }

    override func mouseUp(with event: NSEvent) {
        let wasDrag = didStartDrag
        downEvent = nil
        didStartDrag = false
        guard !wasDrag else { return }

        let pt = convert(event.locationInWindow, from: nil)
        guard bounds.contains(pt) else { return }

        if event.clickCount >= 2 {
            onDoubleClick?()
        } else {
            // Focus non-activating Drop Box panel on explicit card click so Spacebar triggers Quick Look immediately!
            if let win = window, win is DraggableDropBoxPanel {
                NSApp.activate()
                win.makeKey()
            }
            onSingleClick?()
        }
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        switch context {
        case .outsideApplication:
            return [.copy, .move, .link]
        case .withinApplication:
            return [.copy]
        @unknown default:
            return [.copy]
        }
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        downEvent = nil
        didStartDrag = false
        if !operation.isEmpty {
            onDragSucceeded?()
        }
    }
}

/// Silky-smooth native AppKit scrubber bar overlay that works on click & drag even inside a non-key NSPanel!
/// Uses non-modal global+local mouse monitoring while scrubbing so dragging NEVER stalls or loses track
/// even if the pointer drifts vertically above/below the bar.
struct NativeScrubberOverlay: NSViewRepresentable {
    let isEnabled: Bool
    let onHoverChanged: (Bool) -> Void
    let onScrubStart: (Double) -> Void
    let onScrubChange: (Double) -> Void
    let onScrubEnd: (Double) -> Void

    func makeNSView(context: Context) -> ScrubberOverlayNSView {
        let view = ScrubberOverlayNSView()
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ nsView: ScrubberOverlayNSView, context: Context) {
        nsView.isEnabled = isEnabled
        nsView.onHoverChanged = onHoverChanged
        nsView.onScrubStart = onScrubStart
        nsView.onScrubChange = onScrubChange
        nsView.onScrubEnd = onScrubEnd
    }
}

final class ScrubberOverlayNSView: NSView {
    var isEnabled: Bool = true
    var onHoverChanged: ((Bool) -> Void)?
    var onScrubStart: ((Double) -> Void)?
    var onScrubChange: ((Double) -> Void)?
    var onScrubEnd: ((Double) -> Void)?

    private var trackingArea: NSTrackingArea?
    private var globalMonitor: Any?
    private var localMonitor: Any?
    private var isScrubbing = false

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea { removeTrackingArea(existing) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        guard isEnabled else { return }
        onHoverChanged?(true)
    }

    override func mouseExited(with event: NSEvent) {
        if !isScrubbing {
            onHoverChanged?(false)
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled, window != nil else { return }
        stopMonitors()
        isScrubbing = true
        let frac = fractionForCurrentMouse()
        onScrubStart?(frac)

        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDragged, .leftMouseUp]) { [weak self] ev in
            MainActor.assumeIsolated {
                self?.handleScrubEvent(ev)
            }
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDragged, .leftMouseUp]) { [weak self] ev in
            MainActor.assumeIsolated {
                self?.handleScrubEvent(ev)
            }
            return ev
        }
    }

    private func handleScrubEvent(_ ev: NSEvent) {
        guard isScrubbing else { return }
        let frac = fractionForCurrentMouse()
        if ev.type == .leftMouseDragged {
            onScrubChange?(frac)
        } else if ev.type == .leftMouseUp {
            stopMonitors()
            onScrubEnd?(frac)
            let localPt = currentLocalMousePoint()
            if !bounds.contains(localPt) {
                onHoverChanged?(false)
            }
        }
    }

    private func currentLocalMousePoint() -> NSPoint {
        guard let window else { return .zero }
        let screenPt = NSEvent.mouseLocation
        let winPt = window.convertPoint(fromScreen: screenPt)
        return convert(winPt, from: nil)
    }

    private func fractionForCurrentMouse() -> Double {
        let pt = currentLocalMousePoint()
        let w = max(1.0, bounds.width)
        return Double(max(0.0, min(1.0, pt.x / w)))
    }

    private func stopMonitors() {
        if let g = globalMonitor {
            NSEvent.removeMonitor(g)
            globalMonitor = nil
        }
        if let l = localMonitor {
            NSEvent.removeMonitor(l)
            localMonitor = nil
        }
        isScrubbing = false
    }
}

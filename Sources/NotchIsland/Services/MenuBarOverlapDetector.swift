@preconcurrency import ApplicationServices
import AppKit
import Foundation
import Observation

enum CollapsedLeftWingMode: Equatable {
    case full       // Album art thumbnail on left ear (38pt; waveform sits symmetrically on right ear!)
    case compact    // Compact album art only (32pt)
    case hidden     // Flush with physical notch (0pt — zero overlap with long menu bars!)

    var width: CGFloat {
        switch self {
        case .full: return 38
        case .compact: return 32
        case .hidden: return 0
        }
    }
}

/// Detects whether the frontmost application's menu bar reaches into the left wing of the Dynamic Island
/// and smoothly shrinks the collapsed island so it NEVER covers menu bar text (like Chrome's "Trợ giúp").
/// - Uses exact `AXUIElement` menu item bounds when Accessibility is granted.
/// - Falls back immediately to a curated wide-menu-bar bundle list when Accessibility isn't granted yet.
@MainActor
@Observable
final class MenuBarOverlapDetector {
    static let shared = MenuBarOverlapDetector()

    var leftWingMode: CollapsedLeftWingMode = .full
    var hasAccessibilityPermission: Bool = AXIsProcessTrusted()

    private var appObserver: NSObjectProtocol?

    private static let wideMenuBundlePrefixes: [String] = [
        "com.google.Chrome",
        "com.brave.Browser",
        "com.microsoft.edgemac",
        "org.mozilla.firefox",
        "com.apple.dt.Xcode",
        "com.microsoft.Word",
        "com.microsoft.Excel",
        "com.microsoft.Powerpoint",
        "com.adobe.",
        "com.jetbrains.",
        "org.blenderfoundation.blender"
    ]

    private init() {
        startObserving()
        recheckFrontmostApp()
    }

    func requestAccessibilityPermission() {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        hasAccessibilityPermission = AXIsProcessTrustedWithOptions(opts)
        if !hasAccessibilityPermission,
           let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
        recheckFrontmostApp()
    }

    private func startObserving() {
        appObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                // Small delay so the newly activated app finishes painting its menu bar
                try? await Task.sleep(for: .milliseconds(80))
                self?.recheckFrontmostApp()
            }
        }
    }

    func recheckFrontmostApp() {
        hasAccessibilityPermission = AXIsProcessTrusted()
        guard let frontApp = NSWorkspace.shared.frontmostApplication else {
            applyMode(.full)
            return
        }

        let vm = NotchViewModel.shared
        guard vm.hasPhysicalNotch else {
            applyMode(.full)
            return
        }

        // Exact pixel measurement via Accessibility API if granted
        if hasAccessibilityPermission, let screen = preferredNotchScreen() {
            let notchLeftEdge = screen.frame.midX - vm.physicalNotchWidth / 2
            if let menuMaxX = Self.measureMenuBarRightEdge(pid: frontApp.processIdentifier) {
                // Keep an 8pt safety gap from the rightmost menu bar item:
                // Safari (~50-60pt free) keeps full left wing; Chrome (~15-20pt free) retracts to 0px!
                let availableLeft = notchLeftEdge - menuMaxX - 8
                if availableLeft >= 40 {
                    applyMode(.full)
                } else if availableLeft >= 32 {
                    applyMode(.compact)
                } else {
                    applyMode(.hidden)
                }
                return
            }
        }

        // Zero-permission immediate fallback for known long-menu apps (Chrome, Xcode, Office, etc.)
        if let bundleID = frontApp.bundleIdentifier {
            let isKnownWide = Self.wideMenuBundlePrefixes.contains { bundleID.hasPrefix($0) }
            if isKnownWide {
                applyMode(.hidden)
                return
            }
        }

        applyMode(.full)
    }

    private func applyMode(_ newMode: CollapsedLeftWingMode) {
        guard leftWingMode != newMode else { return }
        leftWingMode = newMode
        NotchPanelController.shared.refreshNotchShape(animated: true)
    }

    private func preferredNotchScreen() -> NSScreen? {
        NSScreen.screens.first(where: { $0.safeAreaInsets.top > 0 }) ?? NSScreen.main ?? NSScreen.screens.first
    }

    /// Reads the rightmost menu bar item's `origin.x + size.width` in screen points via AXUIElement.
    private static func measureMenuBarRightEdge(pid: pid_t) -> CGFloat? {
        let appElem = AXUIElementCreateApplication(pid)
        var menuBarObj: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElem, kAXMenuBarAttribute as CFString, &menuBarObj) == .success,
              let menuBarObj else {
            return nil
        }
        let menuBar = menuBarObj as! AXUIElement

        var childrenObj: CFTypeRef?
        guard AXUIElementCopyAttributeValue(menuBar, kAXChildrenAttribute as CFString, &childrenObj) == .success,
              let children = childrenObj as? [AXUIElement],
              !children.isEmpty else {
            return nil
        }

        var maxRightX: CGFloat = 0
        for child in children {
            var posObj: CFTypeRef?
            var sizeObj: CFTypeRef?
            guard AXUIElementCopyAttributeValue(child, kAXPositionAttribute as CFString, &posObj) == .success,
                  AXUIElementCopyAttributeValue(child, kAXSizeAttribute as CFString, &sizeObj) == .success,
                  let posObj, let sizeObj else {
                continue
            }
            var point = CGPoint.zero
            var size = CGSize.zero
            if AXValueGetValue(posObj as! AXValue, .cgPoint, &point),
               AXValueGetValue(sizeObj as! AXValue, .cgSize, &size) {
                let rightEdge = point.x + size.width
                if rightEdge > maxRightX {
                    maxRightX = rightEdge
                }
            }
        }

        return maxRightX > 0 ? maxRightX : nil
    }
}

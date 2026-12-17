import AppKit
import Observation
import SwiftUI

private final class LockScreenWindow: NSWindow {
    var onDismissRequested: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    override func sendEvent(_ event: NSEvent) {
        // Intercept Command+H (toggle dock), Space/F8 (play/pause), F7/F9 (prev/next),
        // Left/Right (±5s seek), and 1/2/3 BEFORE any focused SwiftUI button or system menu consumes them!
        if event.type == .keyDown {
            let mods = event.modifierFlags.intersection([.command, .control, .option, .shift])
            if mods == .command && event.keyCode == 4 && !event.isARepeat { // Command + H -> toggle dock
                LockScreenPanelController.shared.toggleDockHiddenDebounced()
                return
            }
            if mods.isEmpty {
                switch event.keyCode {
                case 49, 100: // Space / F8 -> Play/Pause
                    if !event.isARepeat {
                        SystemHUDMonitor.shared.triggerSpacePlayPauseDebounced()
                    }
                    return
                case 98: // F7 -> Previous track
                    if !event.isARepeat {
                        SystemHUDMonitor.shared.triggerTrackStepDebounced(next: false)
                    }
                    return
                case 101: // F9 -> Next track
                    if !event.isARepeat {
                        SystemHUDMonitor.shared.triggerTrackStepDebounced(next: true)
                    }
                    return
                case 123: // Left arrow -> Rewind 5s
                    SystemHUDMonitor.shared.triggerRelativeSeekDebounced(by: -5.0)
                    return
                case 124: // Right arrow -> Forward 5s
                    SystemHUDMonitor.shared.triggerRelativeSeekDebounced(by: 5.0)
                    return
                case 18, 83: // "1" -> Gọn
                    if !event.isARepeat && MediaMonitor.shared.state.hasActiveTrack {
                        withAnimation(.spring(response: 0.30, dampingFraction: 0.86)) {
                            AppSettings.shared.lockScreenStyle = .widget
                        }
                    }
                    return
                case 19, 84: // "2" -> Lời bài hát
                    if !event.isARepeat && MediaMonitor.shared.state.hasActiveTrack {
                        withAnimation(.spring(response: 0.30, dampingFraction: 0.86)) {
                            AppSettings.shared.lockScreenStyle = .lyrics
                        }
                    }
                    return
                case 20, 85: // "3" -> Bìa nhạc
                    if !event.isARepeat && MediaMonitor.shared.state.hasActiveTrack {
                        withAnimation(.spring(response: 0.30, dampingFraction: 0.86)) {
                            AppSettings.shared.lockScreenStyle = .artwork
                        }
                    }
                    return
                default:
                    break
                }
            }
        }
        super.sendEvent(event)
    }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 53: // Esc -> Unlock / Exit StandBy Lock Screen
            onDismissRequested?()
        case 49, 100: // Space / F8 -> Play/Pause
            SystemHUDMonitor.shared.triggerSpacePlayPauseDebounced()
        case 98: // F7 -> Previous track
            SystemHUDMonitor.shared.triggerTrackStepDebounced(next: false)
        case 101: // F9 -> Next track
            SystemHUDMonitor.shared.triggerTrackStepDebounced(next: true)
        case 123: // Left arrow -> Rewind 5s
            SystemHUDMonitor.shared.triggerRelativeSeekDebounced(by: -5.0)
        case 124: // Right arrow -> Forward 5s
            SystemHUDMonitor.shared.triggerRelativeSeekDebounced(by: 5.0)
        case 18, 83: // "1" -> Widget style
            withAnimation(.spring(response: 0.30, dampingFraction: 0.86)) {
                AppSettings.shared.lockScreenStyle = .widget
            }
        case 19, 84: // "2" -> Lyrics style
            withAnimation(.spring(response: 0.30, dampingFraction: 0.86)) {
                AppSettings.shared.lockScreenStyle = .lyrics
            }
        case 20, 85: // "3" -> Artwork style
            withAnimation(.spring(response: 0.30, dampingFraction: 0.86)) {
                AppSettings.shared.lockScreenStyle = .artwork
            }
        default:
            super.keyDown(with: event)
        }
    }
}

@MainActor
@Observable
final class LockScreenPanelController {
    static let shared = LockScreenPanelController()

    var isVisible: Bool = false
    var isPresented: Bool = false
    var isDockHidden: Bool = false
    var wallpaperImage: NSImage? = nil
    var aerialVideoURL: URL? = nil

    private var window: LockScreenWindow?
    private var hasLoadedWallpaper: Bool = false
    private var animationGeneration: Int = 0
    private var lastDockToggleAt: CFAbsoluteTime = 0

    func toggleDockHiddenDebounced() {
        let now = CFAbsoluteTimeGetCurrent()
        guard (now - lastDockToggleAt) > 0.15 else { return }
        lastDockToggleAt = now
        withAnimation(.spring(response: 0.34, dampingFraction: 0.88)) {
            isDockHidden.toggle()
        }
    }

    private init() {}

    /// Pre-resolves macOS Lock Screen Aerial/Wallpaper & warms the hidden window off-screen
    /// so even the VERY FIRST click on the Lock icon opens at 120fps with zero allocation hitch!
    func prewarm() {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        if !hasLoadedWallpaper {
            loadSystemLockWallpaperAsync(for: screen)
        }
        ensureWindowPrepared(for: screen)
    }

    func toggle() {
        if isPresented {
            hide()
        } else {
            show()
        }
    }

    private func ensureWindowPrepared(for screen: NSScreen) {
        guard window == nil else { return }
        let win = LockScreenWindow(
            contentRect: screen.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        win.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.mainMenuWindow)) + 8)
        win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        win.backgroundColor = .clear
        win.isOpaque = false
        win.hasShadow = false
        win.isReleasedWhenClosed = false
        win.alphaValue = 0
        win.onDismissRequested = { [weak self] in
            self?.hide()
        }

        let rootView = LockScreenView(
            controller: self,
            media: MediaMonitor.shared,
            lyrics: LyricsService.shared,
            battery: BatteryMonitor.shared,
            exams: ExamStore.shared,
            settings: AppSettings.shared,
            onUnlock: { [weak self] in self?.hide() },
            onSleepDisplay: { [weak self] in self?.sleepDisplayNow() }
        )
        win.contentView = NSHostingView(rootView: rootView)
        self.window = win
    }

    func show() {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }

        animationGeneration += 1
        let gen = animationGeneration

        // Hide transient notch UI cleanly while Lock Screen is active
        NotchPanelController.shared.collapse(force: true)
        SystemHUDMonitor.shared.dismissImmediately()
        ClipboardStore.shared.dismissToastImmediately()
        BatteryMonitor.shared.refresh()

        if !hasLoadedWallpaper {
            loadSystemLockWallpaperAsync(for: screen)
        }

        if let media = MediaMonitor.shared.state.hasActiveTrack ? MediaMonitor.shared.state : nil {
            LyricsService.shared.ensureLyrics(title: media.title, artist: media.subtitle, duration: media.duration)
        }

        ensureWindowPrepared(for: screen)
        guard let win = window else { return }

        if win.frame != screen.frame {
            win.setFrame(screen.frame, display: false)
        }
        isVisible = true
        isPresented = false
        win.alphaValue = 0
        NSApp.activate()
        win.makeKeyAndOrderFront(nil)
        win.orderFrontRegardless()

        // Let WindowServer commit the freshly ordered surface for 1 frame before starting the fade + glide-in,
        // eliminating first-frame stutter completely!
        DispatchQueue.main.async { [weak self] in
            guard let self, self.animationGeneration == gen, let win = self.window else { return }
            self.isPresented = true
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.40
                ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.16, 1.0, 0.30, 1.0)
                win.animator().alphaValue = 1
            }
        }
    }

    func hide() {
        guard (isPresented || isVisible), let win = window else { return }
        animationGeneration += 1
        let gen = animationGeneration
        isPresented = false

        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.26
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.25, 0.1, 0.25, 1.0)
            win.animator().alphaValue = 0
        }, completionHandler: {
            Task { @MainActor in
                let ctrl = LockScreenPanelController.shared
                guard ctrl.animationGeneration == gen else { return }
                ctrl.isVisible = false
                ctrl.window?.orderOut(nil)
            }
        })
    }

    func sleepDisplayNow() {
        hide()
        Task.detached(priority: .utility) {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
            proc.arguments = ["displaysleepnow"]
            try? proc.run()
        }
    }

    /// Reads macOS's real Lock Screen wallpaper from `com.apple.wallpaper/Store/Index.plist`:
    /// 1. Live macOS Aerial Lock Screen video (`AllSpacesAndDisplays.Idle`) if configured
    /// 2. User's custom Desktop/Lock Screen image (`imageFile`) if configured
    /// 3. Fallback to `NSWorkspace.desktopImageURL(for:)`
    private func loadSystemLockWallpaperAsync(for screen: NSScreen) {
        let fallbackURL = NSWorkspace.shared.desktopImageURL(for: screen)
        Task.detached(priority: .userInitiated) {
            let resolved = Self.resolveMacOSLockWallpaper(fallbackURL: fallbackURL)
            let loadedImage = resolved.imageURL.flatMap { NSImage(contentsOf: $0) }
            await MainActor.run {
                let ctrl = LockScreenPanelController.shared
                ctrl.hasLoadedWallpaper = true
                ctrl.aerialVideoURL = resolved.videoURL
                if let loadedImage {
                    ctrl.wallpaperImage = loadedImage
                }
            }
        }
    }

    private nonisolated static func resolveMacOSLockWallpaper(fallbackURL: URL?) -> (videoURL: URL?, imageURL: URL?) {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        let indexPath = home
            .appendingPathComponent("Library/Application Support/com.apple.wallpaper/Store/Index.plist")

        var foundVideo: URL? = nil
        var foundImage: URL? = nil

        if let data = try? Data(contentsOf: indexPath),
           let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] {

            // 1. Check macOS Lock Screen / Idle Aerial video first (AllSpacesAndDisplays.Idle -> SystemDefault.Idle)
            let idleNodes: [[String: Any]?] = [
                (plist["AllSpacesAndDisplays"] as? [String: Any])?["Idle"] as? [String: Any],
                (plist["SystemDefault"] as? [String: Any])?["Idle"] as? [String: Any]
            ]
            for node in idleNodes.compactMap({ $0 }) {
                if let choice = firstChoice(in: node),
                   let configData = choice["Configuration"] as? Data,
                   let cfg = try? PropertyListSerialization.propertyList(from: configData, options: [], format: nil) as? [String: Any] {
                    if let assetID = cfg["assetID"] as? String {
                        let candidateVideos = [
                            home.appendingPathComponent("Library/Application Support/com.apple.wallpaper/aerials/videos/\(assetID).mov"),
                            URL(fileURLWithPath: "/Library/Application Support/com.apple.idleassetsd/Customer/4KSDR240FPS/\(assetID).mov")
                        ]
                        if let existing = candidateVideos.first(where: { fm.fileExists(atPath: $0.path) }) {
                            foundVideo = existing
                            break
                        }
                    }
                    if let urlDict = cfg["url"] as? [String: Any],
                       let rel = urlDict["relative"] as? String,
                       let u = URL(string: rel),
                       fm.fileExists(atPath: u.path) {
                        foundImage = u
                        break
                    }
                }
            }

            // 2. Also inspect Spaces custom imageFile as crisp fallback image
            if foundImage == nil, let spaces = plist["Spaces"] as? [String: Any] {
                for (_, spaceVal) in spaces {
                    guard let spaceDict = spaceVal as? [String: Any],
                          let defDict = spaceDict["Default"] as? [String: Any],
                          let desktop = defDict["Desktop"] as? [String: Any],
                          let choice = firstChoice(in: desktop),
                          let configData = choice["Configuration"] as? Data,
                          let cfg = try? PropertyListSerialization.propertyList(from: configData, options: [], format: nil) as? [String: Any],
                          let urlDict = cfg["url"] as? [String: Any],
                          let rel = urlDict["relative"] as? String,
                          let u = URL(string: rel),
                          fm.fileExists(atPath: u.path) else { continue }
                    foundImage = u
                    break
                }
            }
        }

        return (foundVideo, foundImage ?? fallbackURL)
    }

    private nonisolated static func firstChoice(in node: [String: Any]) -> [String: Any]? {
        guard let content = node["Content"] as? [String: Any],
              let choices = content["Choices"] as? [[String: Any]] else { return nil }
        return choices.first
    }
}

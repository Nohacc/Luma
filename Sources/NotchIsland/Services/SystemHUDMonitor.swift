import AppKit
import AudioToolbox
import CoreAudio
import CoreGraphics
import Darwin
import Foundation
import Observation
import SwiftUI

enum NotchHUDKind: Equatable {
    case volume
    case brightness
}

struct NotchHUDState: Equatable {
    let kind: NotchHUDKind
    let value: Float      // 0.0 ... 1.0
    let isMuted: Bool

    var percentage: Int {
        if kind == .volume && isMuted { return 0 }
        return max(0, min(100, Int(round(value * 100))))
    }

    var iconName: String {
        switch kind {
        case .volume:
            if isMuted || value <= 0.005 { return "speaker.slash.fill" }
            if value < 0.34 { return "speaker.wave.1.fill" }
            if value < 0.68 { return "speaker.wave.2.fill" }
            return "speaker.wave.3.fill"
        case .brightness:
            if value < 0.35 { return "sun.min.fill" }
            return "sun.max.fill"
        }
    }
}

/// Monitors and optionally intercepts macOS system Volume (CoreAudio/AudioToolbox)
/// & Built-in Display Brightness (DisplayServices) so Luma's Dynamic Island HUD can
/// cleanly replace macOS's native top-right HUD without touching SIP or system files.
/// Also handles Spacebar Play/Pause while Dynamic Island or Lock Screen is open!
@MainActor
@Observable
final class SystemHUDMonitor {
    static let shared = SystemHUDMonitor()

    var activeHUD: NotchHUDState? = nil
    var isInterceptTapActive: Bool = false

    private var dismissTimer: Timer?
    private var pollTimer: Timer?
    private var mediaKeyMonitor: Any?

    private var eventTap: CFMachPort?
    private var eventTapRunLoopSource: CFRunLoopSource?
    private var lastInterceptedHUDKey: Int32? = nil
    private var lastInterceptedMediaKey: Int32? = nil
    private var lastTapRetryAt: CFAbsoluteTime = 0
    private var lastSpacePlayPauseAt: CFAbsoluteTime = 0
    private var lastRelativeSeekAt: CFAbsoluteTime = 0
    private var lastTrackStepAt: CFAbsoluteTime = 0

    private var lastKnownVolume: Float = -1
    private var lastKnownMuted: Bool = false
    private var lastKnownBrightness: Float = -1
    private var currentOutputDeviceID: AudioObjectID = kAudioObjectUnknown
    private var suppressPassiveHUDUntil: CFAbsoluteTime = 0
    private var isStarted = false

    private typealias DisplayServicesGetBrightnessFunc = @convention(c) (UInt32, UnsafeMutablePointer<Float>) -> Int32
    private typealias DisplayServicesSetBrightnessFunc = @convention(c) (UInt32, Float) -> Int32
    private var displayServicesHandle: UnsafeMutableRawPointer?
    private var getBrightnessFn: DisplayServicesGetBrightnessFunc?
    private var setBrightnessFn: DisplayServicesSetBrightnessFunc?

    private init() {}

    func start() {
        guard !isStarted else { return }
        isStarted = true

        loadDisplayServices()

        // Seed initial baseline silently (do NOT pop HUD on app launch!)
        let initialVol = readSystemVolume()
        lastKnownVolume = initialVol.volume
        lastKnownMuted = initialVol.muted
        if let b = readBuiltInBrightness() {
            lastKnownBrightness = b
        }

        installCoreAudioListeners()
        installSystemMediaKeyMonitor()
        syncEventTapState()

        // Lightweight 0.25s check for Brightness (Control Center slider) & Bluetooth volume switches,
        // plus auto-attaching the CGEventTap if Accessibility permission is granted after launch.
        pollTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.pollHardwareChanges()
            }
        }
    }

    func syncEventTapState() {
        // Keep the CGEventTap active whenever Accessibility is granted so both:
        // 1) Volume/Brightness HUD replacement (when `replaceSystemHUD` is on)
        // 2) Spacebar Play/Pause when Dynamic Island / Lock Screen is open
        // work instantaneously with zero leaked keystrokes!
        if eventTap == nil {
            installInterceptEventTap()
        } else if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: true)
            isInterceptTapActive = CGEvent.tapIsEnabled(tap: tap)
        }
    }

    /// Debounced Space/F8 Play/Pause shared between CGEventTap and LockScreenWindow fallback
    /// so pressing Space or F8 NEVER triggers a double toggle!
    func triggerSpacePlayPauseDebounced() {
        let now = CFAbsoluteTimeGetCurrent()
        guard (now - lastSpacePlayPauseAt) > 0.14 else { return }
        lastSpacePlayPauseAt = now
        MediaMonitor.shared.togglePlayPause()
    }

    /// Debounced ±5s relative seek for Left / Right arrows
    func triggerRelativeSeekDebounced(by deltaSeconds: Double) {
        let now = CFAbsoluteTimeGetCurrent()
        guard (now - lastRelativeSeekAt) > 0.10 else { return }
        lastRelativeSeekAt = now
        MediaMonitor.shared.seekRelative(by: deltaSeconds)
    }

    /// Debounced Previous / Next track for F7 / F9 keys
    func triggerTrackStepDebounced(next: Bool) {
        let now = CFAbsoluteTimeGetCurrent()
        guard (now - lastTrackStepAt) > 0.16 else { return }
        lastTrackStepAt = now
        if next {
            MediaMonitor.shared.nextTrack()
        } else {
            MediaMonitor.shared.previousTrack()
        }
    }

    func dismissImmediately() {
        dismissTimer?.invalidate()
        dismissTimer = nil
        if activeHUD != nil {
            activeHUD = nil
            NotchPanelController.shared.refreshNotchShape(animated: true)
        }
    }

    private func showHUD(_ hud: NotchHUDState) {
        guard AppSettings.shared.enableNotchHUD else { return }
        if NotchPanelController.shared.vm.isHiddenForFullscreen && !LockScreenPanelController.shared.isVisible {
            return
        }

        // HUD takes priority over any transient clipboard toast
        ClipboardStore.shared.dismissToastImmediately()

        let wasNil = (activeHUD == nil)
        activeHUD = hud
        if wasNil && !NotchPanelController.shared.vm.isExpanded && !LockScreenPanelController.shared.isVisible {
            NotchPanelController.shared.refreshNotchShape(animated: true)
        }

        dismissTimer?.invalidate()
        dismissTimer = Timer.scheduledTimer(withTimeInterval: 1.45, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.activeHUD = nil
                if !NotchPanelController.shared.vm.isExpanded {
                    NotchPanelController.shared.refreshNotchShape(animated: true)
                }
            }
        }
    }

    private func pollHardwareChanges() {
        // Retry installing CGEventTap every 2s if Accessibility permission was just granted
        if eventTap == nil {
            let now = CFAbsoluteTimeGetCurrent()
            if (now - lastTapRetryAt) > 2.0 {
                lastTapRetryAt = now
                if AXIsProcessTrusted() {
                    installInterceptEventTap()
                }
            }
        }

        guard AppSettings.shared.enableNotchHUD else { return }

        // Avoid redundant passive pops right after our own hardware key adjustment or device wake
        let nowAbs = CFAbsoluteTimeGetCurrent()
        let passiveAllowed = nowAbs >= suppressPassiveHUDUntil

        // Check Volume changes (e.g. Control Center slider); ignore tiny CoreAudio wake/rounding jitter (<2.5%)
        let vol = readSystemVolume()
        if lastKnownVolume >= 0 {
            let volDelta = abs(vol.volume - lastKnownVolume)
            let muteChanged = (vol.muted != lastKnownMuted)
            let threshold: Float = isInterceptTapActive ? 0.028 : 0.015
            if volDelta > threshold || muteChanged {
                lastKnownVolume = vol.volume
                lastKnownMuted = vol.muted
                if passiveAllowed {
                    showHUD(NotchHUDState(kind: .volume, value: vol.volume, isMuted: vol.muted))
                }
                return
            }
        } else {
            lastKnownVolume = vol.volume
            lastKnownMuted = vol.muted
        }

        // Check Brightness changes:
        // macOS Auto-Brightness slowly drifts ±0.005–0.025 on ambient room light changes!
        // Silently absorb slow ambient drift so phantom Brightness HUDs NEVER appear on their own;
        // only pop HUD on deliberate Control Center slider drags (>4.5% jump in 0.25s) or real F1/F2 key presses!
        if let b = readBuiltInBrightness() {
            if lastKnownBrightness >= 0 {
                let delta = abs(b - lastKnownBrightness)
                let manualThreshold: Float = isInterceptTapActive ? 0.045 : 0.025
                if delta > manualThreshold {
                    lastKnownBrightness = b
                    if passiveAllowed {
                        showHUD(NotchHUDState(kind: .brightness, value: b, isMuted: false))
                    }
                } else if delta > 0.0005 {
                    // Silently track macOS Auto-Brightness baseline without popping HUD
                    lastKnownBrightness = b
                }
            } else {
                lastKnownBrightness = b
            }
        }
    }

    // MARK: - Active CGEventTap (Replaces macOS Native HUD + Space Play/Pause!)

    private func installInterceptEventTap() {
        guard eventTap == nil else { return }

        // NX_SYSDEFINED (14) for hardware Volume/Brightness keys
        // + keyDown for Space / Left / Right media shortcuts
        // + otherMouseDown for mouse Back/Forward side buttons (button 3 / button 4)
        let sysDefinedMask: CGEventMask = 1 << 14
        let keyDownMask: CGEventMask = 1 << CGEventType.keyDown.rawValue
        let otherMouseMask: CGEventMask = 1 << CGEventType.otherMouseDown.rawValue
        let mask = sysDefinedMask | keyDownMask | otherMouseMask

        let callback: CGEventTapCallBack = { _, type, event, _ in
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                MainActor.assumeIsolated {
                    SystemHUDMonitor.shared.reenableEventTap()
                }
                return Unmanaged.passUnretained(event)
            }

            if type == .keyDown {
                let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
                let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
                let flagsRaw = event.flags.rawValue
                let swallow = MainActor.assumeIsolated {
                    SystemHUDMonitor.shared.handleKeyDownTap(keyCode: keyCode, isRepeat: isRepeat, flagsRaw: flagsRaw)
                }
                return swallow ? nil : Unmanaged.passUnretained(event)
            }

            if type == .otherMouseDown {
                let buttonNumber = event.getIntegerValueField(.mouseEventButtonNumber)
                let swallow = MainActor.assumeIsolated {
                    SystemHUDMonitor.shared.handleOtherMouseTap(buttonNumber: buttonNumber)
                }
                return swallow ? nil : Unmanaged.passUnretained(event)
            }

            if type.rawValue == 14 {
                guard let nsEvent = NSEvent(cgEvent: event), nsEvent.subtype.rawValue == 8 else {
                    return Unmanaged.passUnretained(event)
                }
                let data1 = nsEvent.data1
                let flagsRaw = event.flags.rawValue
                let swallow = MainActor.assumeIsolated {
                    SystemHUDMonitor.shared.handleSysDefinedTap(data1: data1, flagsRaw: flagsRaw)
                }
                return swallow ? nil : Unmanaged.passUnretained(event)
            }

            return Unmanaged.passUnretained(event)
        }

        // CRITICAL: Must use `.cghidEventTap` (BEFORE WindowServer / BezelServices / ControlCenter!)
        // so macOS 26 Tahoe's top-right Volume/Brightness pill NEVER receives the hardware keypress!
        let createdTap = CGEvent.tapCreate(
            tap: .cghidEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: callback,
            userInfo: nil
        ) ?? CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: callback,
            userInfo: nil
        )

        guard let tap = createdTap else {
            isInterceptTapActive = false
            NSLog("[Luma HUD] CGEventTap unavailable (AXIsProcessTrusted=%@)", AXIsProcessTrusted() ? "true" : "false")
            return
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)

        self.eventTap = tap
        self.eventTapRunLoopSource = source
        self.isInterceptTapActive = true
        NSLog("[Luma HUD] CGEventTap active on cghidEventTap")
    }

    private func reenableEventTap() {
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: true)
            isInterceptTapActive = CGEvent.tapIsEnabled(tap: tap)
        }
    }

    private func handleOtherMouseTap(buttonNumber: Int64) -> Bool {
        // Mouse Back (button 3) / Forward (button 4) -> Previous / Next track when Lock Screen or Dynamic Island is open!
        guard buttonNumber == 3 || buttonNumber == 4,
              MediaMonitor.shared.state.hasActiveTrack else {
            return false
        }
        let inLockScreen = LockScreenPanelController.shared.isPresented
        let inNotch = NotchPanelController.shared.isPointerInsideExpandedNotch()
        guard inLockScreen || inNotch else { return false }

        if buttonNumber == 3 {
            MediaMonitor.shared.previousTrack()
        } else {
            MediaMonitor.shared.nextTrack()
        }
        return true
    }

    private func handleKeyDownTap(keyCode: Int64, isRepeat: Bool, flagsRaw: UInt64) -> Bool {
        // Space (49) / F8 (100) -> Play/Pause
        // F7 (98) / F9 (101) -> Previous / Next track
        // Left (123) / Right (124) -> Seek -5s / +5s
        // Command+H (4) in Lock Screen -> Toggle bottom dock visibility
        // 1/2/3 in Lock Screen -> Gọn / Lời bài hát / Bìa nhạc
        // 1/2/3/4/5 in Dynamic Island -> Nhạc / TKB / Lịch thi / Tệp / Nhớ tạm
        let flags = CGEventFlags(rawValue: flagsRaw)
        let modMask: CGEventFlags = [.maskCommand, .maskControl, .maskAlternate, .maskShift]
        let activeMods = flags.intersection(modMask)

        // Lock Screen active: Command + H toggles dock, plus Space/F7/F8/F9/Left/Right/1-3
        if LockScreenPanelController.shared.isPresented {
            if activeMods == .maskCommand && keyCode == 4 && !isRepeat {
                LockScreenPanelController.shared.toggleDockHiddenDebounced()
                return true
            }
            guard activeMods.isEmpty else { return false }
            switch keyCode {
            case 49, 100: // Space / F8 -> Play/Pause
                if !isRepeat { triggerSpacePlayPauseDebounced() }
                return true
            case 98: // F7 -> Previous track
                if !isRepeat { triggerTrackStepDebounced(next: false) }
                return true
            case 101: // F9 -> Next track
                if !isRepeat { triggerTrackStepDebounced(next: true) }
                return true
            case 123: // Left arrow -> Rewind 5s
                triggerRelativeSeekDebounced(by: -5.0)
                return true
            case 124: // Right arrow -> Forward 5s
                triggerRelativeSeekDebounced(by: 5.0)
                return true
            case 18, 83:
                if !isRepeat && MediaMonitor.shared.state.hasActiveTrack {
                    withAnimation(.spring(response: 0.30, dampingFraction: 0.86)) {
                        AppSettings.shared.lockScreenStyle = .widget
                    }
                }
                return true
            case 19, 84:
                if !isRepeat && MediaMonitor.shared.state.hasActiveTrack {
                    withAnimation(.spring(response: 0.30, dampingFraction: 0.86)) {
                        AppSettings.shared.lockScreenStyle = .lyrics
                    }
                }
                return true
            case 20, 85:
                if !isRepeat && MediaMonitor.shared.state.hasActiveTrack {
                    withAnimation(.spring(response: 0.30, dampingFraction: 0.86)) {
                        AppSettings.shared.lockScreenStyle = .artwork
                    }
                }
                return true
            default:
                return false
            }
        }

        guard activeMods.isEmpty else { return false }

        // Dynamic Island expanded: 1/2/3/4/5 -> switch tabs smoothly
        if !isRepeat {
            let notchTabForKey: NotchTab? = {
                switch keyCode {
                case 18, 83: return .music
                case 19, 84: return .tkb
                case 20, 85: return .exams
                case 21, 86: return .shelf
                case 23, 87: return .clipboard
                default: return nil
                }
            }()
            if let tab = notchTabForKey, NotchPanelController.shared.shouldHandleNotchTabShortcut() {
                NotchPanelController.shared.selectTabViaShortcut(tab)
                return true
            }
        }

        // Dynamic Island expanded: Space / F8 (Play/Pause), F7 / F9 (Prev/Next), Left / Right (±5s seek)
        if NotchPanelController.shared.shouldHandleSpaceForMedia() {
            switch keyCode {
            case 49, 100: // Space / F8 -> Play/Pause
                if !isRepeat { triggerSpacePlayPauseDebounced() }
                return true
            case 98: // F7 -> Previous track
                if !isRepeat { triggerTrackStepDebounced(next: false) }
                return true
            case 101: // F9 -> Next track
                if !isRepeat { triggerTrackStepDebounced(next: true) }
                return true
            case 123: // Left arrow -> Rewind 5s
                triggerRelativeSeekDebounced(by: -5.0)
                return true
            case 124: // Right arrow -> Forward 5s
                triggerRelativeSeekDebounced(by: 5.0)
                return true
            default:
                break
            }
        }
        return false
    }

    private func handleSysDefinedTap(data1: Int, flagsRaw: UInt64) -> Bool {
        let keyCode = Int32((data1 & 0xFFFF0000) >> 16)
        let keyFlags = data1 & 0x0000FFFF
        let keyState = (keyFlags & 0xFF00) >> 8
        let isKeyDown = (keyState == 0x0A)
        let isKeyUp = (keyState == 0x0B)

        // 1. Hardware Media Keys (MacBook F7=Rewind(20)/Prev(18), F8=Play(16), F9=Fast(19)/Next(17))
        // Intercept cleanly while Lock Screen or Dynamic Island is open so they control Luma's active
        // Spotify / Apple Music / YouTube source directly without double-triggering!
        if keyCode == 16 || keyCode == 17 || keyCode == 18 || keyCode == 19 || keyCode == 20 {
            if isKeyUp {
                if lastInterceptedMediaKey == keyCode {
                    lastInterceptedMediaKey = nil
                    return true
                }
                return false
            }
            let canHandleMedia = LockScreenPanelController.shared.isPresented || NotchPanelController.shared.shouldHandleSpaceForMedia()
            guard isKeyDown, canHandleMedia else { return false }

            switch keyCode {
            case 16: // F8 Play/Pause
                triggerSpacePlayPauseDebounced()
            case 18, 20: // F7 Previous track
                triggerTrackStepDebounced(next: false)
            case 17, 19: // F9 Next track
                triggerTrackStepDebounced(next: true)
            default:
                return false
            }
            lastInterceptedMediaKey = keyCode
            return true
        }

        // 2. Hardware Volume (F10/F11/F12) & Brightness (F1/F2) keys -> swallow to hide macOS native HUD!
        guard AppSettings.shared.enableNotchHUD,
              AppSettings.shared.replaceSystemHUD else {
            return false
        }

        // Respect fullscreen hiding: if Luma is hidden for fullscreen video/game, pass keys to macOS normally
        if NotchPanelController.shared.vm.isHiddenForFullscreen && !LockScreenPanelController.shared.isVisible {
            return false
        }

        // Only intercept Volume Up (0), Volume Down (1), Mute (7), Brightness Up (2), Brightness Down (3)
        guard keyCode == 0 || keyCode == 1 || keyCode == 7 || keyCode == 2 || keyCode == 3 else {
            return false
        }

        if isKeyUp {
            if lastInterceptedHUDKey == keyCode {
                lastInterceptedHUDKey = nil
                return true
            }
            return false
        }

        guard isKeyDown else {
            return false
        }

        let flags = CGEventFlags(rawValue: flagsRaw)
        let isFineStep = flags.contains(.maskAlternate) && flags.contains(.maskShift)
        let step: Float = isFineStep ? (1.0 / 64.0) : (1.0 / 16.0)

        let handled: Bool
        switch keyCode {
        case 0: // NX_KEYTYPE_SOUND_UP
            handled = adjustSystemVolume(delta: step)
        case 1: // NX_KEYTYPE_SOUND_DOWN
            handled = adjustSystemVolume(delta: -step)
        case 7: // NX_KEYTYPE_MUTE
            handled = toggleSystemMute()
        case 2: // NX_KEYTYPE_BRIGHTNESS_UP
            handled = adjustBuiltInBrightness(delta: step)
        case 3: // NX_KEYTYPE_BRIGHTNESS_DOWN
            handled = adjustBuiltInBrightness(delta: -step)
        default:
            handled = false
        }

        if handled {
            lastInterceptedHUDKey = keyCode
            return true // Swallow event -> macOS top-right Volume/Brightness HUD stays hidden!
        }

        // Safe fallback (e.g. external HDMI monitor with non-settable volume): let macOS handle normally!
        lastInterceptedHUDKey = nil
        return false
    }

    private func installSystemMediaKeyMonitor() {
        // Passive fallback observer when `replaceSystemHUD` is OFF or Accessibility isn't granted yet
        mediaKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.systemDefined]) { [weak self] event in
            guard event.subtype.rawValue == 8 else { return }
            let data1 = event.data1
            let keyCode = Int32((data1 & 0xFFFF0000) >> 16)
            let keyFlags = data1 & 0x0000FFFF
            let isKeyDown = ((keyFlags & 0xFF00) >> 8) == 0x0A
            guard isKeyDown else { return }

            if keyCode == 0 || keyCode == 1 || keyCode == 7 {
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(35))
                    guard let self else { return }
                    let vol = self.readSystemVolume()
                    self.lastKnownVolume = vol.volume
                    self.lastKnownMuted = vol.muted
                    self.showHUD(NotchHUDState(kind: .volume, value: vol.volume, isMuted: vol.muted))
                }
            } else if keyCode == 2 || keyCode == 3 {
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(35))
                    guard let self, let b = self.readBuiltInBrightness() else { return }
                    self.lastKnownBrightness = b
                    self.showHUD(NotchHUDState(kind: .brightness, value: b, isMuted: false))
                }
            }
        }
    }

    // MARK: - CoreAudio / AudioToolbox Volume Control

    private func installCoreAudioListeners() {
        var defaultDeviceAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &defaultDeviceAddr,
            DispatchQueue.main
        ) { [weak self] _, _ in
            Task { @MainActor [weak self] in
                self?.rebindOutputDeviceVolumeListener()
            }
        }

        rebindOutputDeviceVolumeListener()
    }

    private func rebindOutputDeviceVolumeListener() {
        let devID = defaultOutputAudioDeviceID()
        guard devID != kAudioObjectUnknown else { return }
        if devID == currentOutputDeviceID { return }
        currentOutputDeviceID = devID

        // Silently sync new output device's baseline volume (e.g. AirPods connecting / audio wake)
        // so switching devices doesn't pop a phantom Volume HUD!
        let baseline = readSystemVolume()
        lastKnownVolume = baseline.volume
        lastKnownMuted = baseline.muted
        suppressPassiveHUDUntil = CFAbsoluteTimeGetCurrent() + 0.8

        var virtualVolAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var volAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyVolumeScalar,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var muteAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )

        let notifyBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let vol = self.readSystemVolume()
                let threshold: Float = self.isInterceptTapActive ? 0.025 : 0.012
                if abs(vol.volume - self.lastKnownVolume) > threshold || vol.muted != self.lastKnownMuted {
                    self.lastKnownVolume = vol.volume
                    self.lastKnownMuted = vol.muted
                    if CFAbsoluteTimeGetCurrent() >= self.suppressPassiveHUDUntil {
                        self.showHUD(NotchHUDState(kind: .volume, value: vol.volume, isMuted: vol.muted))
                    }
                }
            }
        }

        AudioObjectAddPropertyListenerBlock(devID, &virtualVolAddr, DispatchQueue.main, notifyBlock)
        AudioObjectAddPropertyListenerBlock(devID, &volAddr, DispatchQueue.main, notifyBlock)
        AudioObjectAddPropertyListenerBlock(devID, &muteAddr, DispatchQueue.main, notifyBlock)
    }

    private func defaultOutputAudioDeviceID() -> AudioObjectID {
        var deviceID = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &deviceID)
        return status == noErr ? deviceID : kAudioObjectUnknown
    }

    func readSystemVolume() -> (volume: Float, muted: Bool) {
        let devID = defaultOutputAudioDeviceID()
        guard devID != kAudioObjectUnknown else { return (0, false) }

        var volume: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)
        var gotVolume = false

        // 1. Prefer AudioToolbox VirtualMainVolume (works across MacBook speakers, AirPods, Bluetooth, USB)
        var virtualAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectHasProperty(devID, &virtualAddr),
           AudioObjectGetPropertyData(devID, &virtualAddr, 0, nil, &size, &volume) == noErr {
            gotVolume = true
        }

        // 2. Fallback to per-channel scalar volume
        if !gotVolume {
            let channels: [UInt32] = [kAudioObjectPropertyElementMain, 1, 2]
            for ch in channels {
                var addr = AudioObjectPropertyAddress(
                    mSelector: kAudioDevicePropertyVolumeScalar,
                    mScope: kAudioDevicePropertyScopeOutput,
                    mElement: ch
                )
                if AudioObjectHasProperty(devID, &addr),
                   AudioObjectGetPropertyData(devID, &addr, 0, nil, &size, &volume) == noErr {
                    gotVolume = true
                    break
                }
            }
        }

        var mutedInt: UInt32 = 0
        var muteSize = UInt32(MemoryLayout<UInt32>.size)
        var muteAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var isMuted = false
        if AudioObjectHasProperty(devID, &muteAddr),
           AudioObjectGetPropertyData(devID, &muteAddr, 0, nil, &muteSize, &mutedInt) == noErr {
            isMuted = (mutedInt != 0)
        }

        return (gotVolume ? max(0, min(1, volume)) : max(0, lastKnownVolume), isMuted)
    }

    private func writeSystemVolume(_ target: Float) -> Bool {
        let devID = defaultOutputAudioDeviceID()
        guard devID != kAudioObjectUnknown else { return false }

        var clamped = max(0.0, min(1.0, Float32(target)))
        let size = UInt32(MemoryLayout<Float32>.size)

        // 1. Prefer AudioToolbox VirtualMainVolume
        var virtualAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var settable: DarwinBoolean = false
        if AudioObjectHasProperty(devID, &virtualAddr),
           AudioObjectIsPropertySettable(devID, &virtualAddr, &settable) == noErr,
           settable.boolValue {
            if AudioObjectSetPropertyData(devID, &virtualAddr, 0, nil, size, &clamped) == noErr {
                return true
            }
        }

        // 2. Fallback to Main scalar, or stereo Left+Right channels
        var mainAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyVolumeScalar,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        settable = false
        if AudioObjectHasProperty(devID, &mainAddr),
           AudioObjectIsPropertySettable(devID, &mainAddr, &settable) == noErr,
           settable.boolValue {
            if AudioObjectSetPropertyData(devID, &mainAddr, 0, nil, size, &clamped) == noErr {
                return true
            }
        }

        var wroteAnyChannel = false
        for ch: UInt32 in [1, 2] {
            var chAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyVolumeScalar,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: ch
            )
            settable = false
            if AudioObjectHasProperty(devID, &chAddr),
               AudioObjectIsPropertySettable(devID, &chAddr, &settable) == noErr,
               settable.boolValue {
                if AudioObjectSetPropertyData(devID, &chAddr, 0, nil, size, &clamped) == noErr {
                    wroteAnyChannel = true
                }
            }
        }
        return wroteAnyChannel
    }

    @discardableResult
    private func writeSystemMute(_ muted: Bool) -> Bool {
        let devID = defaultOutputAudioDeviceID()
        guard devID != kAudioObjectUnknown else { return false }

        var val: UInt32 = muted ? 1 : 0
        let size = UInt32(MemoryLayout<UInt32>.size)
        var muteAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var settable: DarwinBoolean = false
        if AudioObjectHasProperty(devID, &muteAddr),
           AudioObjectIsPropertySettable(devID, &muteAddr, &settable) == noErr,
           settable.boolValue {
            return AudioObjectSetPropertyData(devID, &muteAddr, 0, nil, size, &val) == noErr
        }
        return false
    }

    private func adjustSystemVolume(delta: Float) -> Bool {
        let cur = readSystemVolume()
        let baseVol = cur.muted && delta > 0 ? max(0, cur.volume) : cur.volume
        let nextVol = max(0.0, min(1.0, baseVol + delta))

        guard writeSystemVolume(nextVol) else { return false }

        let nextMuted: Bool
        if nextVol <= 0.002 {
            _ = writeSystemMute(true)
            nextMuted = true
        } else {
            if cur.muted { _ = writeSystemMute(false) }
            nextMuted = false
        }

        lastKnownVolume = nextVol
        lastKnownMuted = nextMuted
        suppressPassiveHUDUntil = CFAbsoluteTimeGetCurrent() + 0.45
        showHUD(NotchHUDState(kind: .volume, value: nextVol, isMuted: nextMuted))
        return true
    }

    private func toggleSystemMute() -> Bool {
        let cur = readSystemVolume()
        let nextMuted = !cur.muted
        guard writeSystemMute(nextMuted) else { return false }
        lastKnownVolume = cur.volume
        lastKnownMuted = nextMuted
        suppressPassiveHUDUntil = CFAbsoluteTimeGetCurrent() + 0.45
        showHUD(NotchHUDState(kind: .volume, value: cur.volume, isMuted: nextMuted))
        return true
    }

    // MARK: - DisplayServices Brightness Reader & Writer (Apple Silicon)

    private func loadDisplayServices() {
        let path = "/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices"
        guard let handle = dlopen(path, RTLD_LAZY) else { return }
        displayServicesHandle = handle
        if let sym = dlsym(handle, "DisplayServicesGetBrightness") {
            getBrightnessFn = unsafeBitCast(sym, to: DisplayServicesGetBrightnessFunc.self)
        }
        if let sym = dlsym(handle, "DisplayServicesSetBrightness") {
            setBrightnessFn = unsafeBitCast(sym, to: DisplayServicesSetBrightnessFunc.self)
        }
    }

    private func targetBrightnessDisplayID() -> CGDirectDisplayID? {
        var displayCount: UInt32 = 0
        var displays = [CGDirectDisplayID](repeating: 0, count: 8)
        guard CGGetOnlineDisplayList(8, &displays, &displayCount) == .success, displayCount > 0 else {
            return nil
        }
        // Prefer built-in MacBook display; fallback to main display
        return displays.prefix(Int(displayCount)).first(where: { CGDisplayIsBuiltin($0) != 0 }) ?? CGMainDisplayID()
    }

    func readBuiltInBrightness() -> Float? {
        guard let fn = getBrightnessFn, let displayID = targetBrightnessDisplayID() else { return nil }
        var brightness: Float = 0
        let err = fn(displayID, &brightness)
        guard err == 0, brightness.isFinite else { return nil }
        return max(0, min(1, brightness))
    }

    private func adjustBuiltInBrightness(delta: Float) -> Bool {
        guard let setFn = setBrightnessFn,
              let displayID = targetBrightnessDisplayID(),
              let current = readBuiltInBrightness() else {
            return false
        }
        let next = max(0.0, min(1.0, current + delta))
        guard setFn(displayID, next) == 0 else { return false }
        lastKnownBrightness = next
        suppressPassiveHUDUntil = CFAbsoluteTimeGetCurrent() + 0.45
        showHUD(NotchHUDState(kind: .brightness, value: next, isMuted: false))
        return true
    }
}

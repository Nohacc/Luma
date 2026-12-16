import AppKit
import CoreAudio
import CoreGraphics
import Darwin
import Foundation
import Observation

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

/// Monitors macOS system Volume (CoreAudio) and Built-in Display Brightness (DisplayServices)
/// and surfaces a sleek compact Notch HUD banner whenever either changes.
@MainActor
@Observable
final class SystemHUDMonitor {
    static let shared = SystemHUDMonitor()

    var activeHUD: NotchHUDState? = nil

    private var dismissTimer: Timer?
    private var pollTimer: Timer?
    private var mediaKeyMonitor: Any?

    private var lastKnownVolume: Float = -1
    private var lastKnownMuted: Bool = false
    private var lastKnownBrightness: Float = -1
    private var currentOutputDeviceID: AudioObjectID = kAudioObjectUnknown
    private var isStarted = false

    private typealias DisplayServicesGetBrightnessFunc = @convention(c) (UInt32, UnsafeMutablePointer<Float>) -> Int32
    private var displayServicesHandle: UnsafeMutableRawPointer?
    private var getBrightnessFn: DisplayServicesGetBrightnessFunc?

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

        // Lightweight 0.25s check for Brightness (which has no public notification API on Apple Silicon)
        // and fallback Volume check (e.g. AirPods / Bluetooth output switches). Costs <0.02% CPU!
        pollTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.pollHardwareChanges()
            }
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
        // Don't show HUD if Luma is hidden for fullscreen or already expanded
        if NotchPanelController.shared.vm.isHiddenForFullscreen { return }
        if LockScreenPanelController.shared.isVisible { return }

        // HUD takes priority over any transient clipboard toast
        ClipboardStore.shared.dismissToastImmediately()

        let wasNil = (activeHUD == nil)
        activeHUD = hud
        if wasNil {
            NotchPanelController.shared.refreshNotchShape(animated: true)
        }

        dismissTimer?.invalidate()
        dismissTimer = Timer.scheduledTimer(withTimeInterval: 1.45, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.activeHUD = nil
                NotchPanelController.shared.refreshNotchShape(animated: true)
            }
        }
    }

    private func pollHardwareChanges() {
        guard AppSettings.shared.enableNotchHUD else { return }

        // Check Volume changes (catches Control Center slider, Bluetooth devices, Touch Bar, etc.)
        let vol = readSystemVolume()
        if lastKnownVolume >= 0 {
            if abs(vol.volume - lastKnownVolume) > 0.008 || vol.muted != lastKnownMuted {
                lastKnownVolume = vol.volume
                lastKnownMuted = vol.muted
                showHUD(NotchHUDState(kind: .volume, value: vol.volume, isMuted: vol.muted))
                return
            }
        } else {
            lastKnownVolume = vol.volume
            lastKnownMuted = vol.muted
        }

        // Check Brightness changes
        if let b = readBuiltInBrightness() {
            if lastKnownBrightness >= 0 {
                if abs(b - lastKnownBrightness) > 0.008 {
                    lastKnownBrightness = b
                    showHUD(NotchHUDState(kind: .brightness, value: b, isMuted: false))
                }
            } else {
                lastKnownBrightness = b
            }
        }
    }

    private func installSystemMediaKeyMonitor() {
        // React immediately on hardware Volume (F10/F11/F12) & Brightness (F1/F2) keys
        mediaKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.systemDefined]) { [weak self] event in
            guard event.subtype.rawValue == 8 else { return }
            let data1 = event.data1
            let keyCode = Int32((data1 & 0xFFFF0000) >> 16)
            let keyFlags = data1 & 0x0000FFFF
            let isKeyDown = ((keyFlags & 0xFF00) >> 8) == 0x0A
            guard isKeyDown else { return }

            // NX_KEYTYPE_SOUND_UP=0, SOUND_DOWN=1, BRIGHTNESS_UP=2, BRIGHTNESS_DOWN=3, MUTE=7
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

    // MARK: - CoreAudio Volume Listener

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
                if abs(vol.volume - self.lastKnownVolume) > 0.005 || vol.muted != self.lastKnownMuted {
                    self.lastKnownVolume = vol.volume
                    self.lastKnownMuted = vol.muted
                    self.showHUD(NotchHUDState(kind: .volume, value: vol.volume, isMuted: vol.muted))
                }
            }
        }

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

        // Try virtual main volume first (works on MacBook speakers, AirPods, USB DACs)
        let channels: [UInt32] = [kAudioObjectPropertyElementMain, 1, 2]
        var gotVolume = false
        for ch in channels {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyVolumeScalar,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: ch
            )
            if AudioObjectHasProperty(devID, &addr) {
                if AudioObjectGetPropertyData(devID, &addr, 0, nil, &size, &volume) == noErr {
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

    // MARK: - DisplayServices Brightness Reader (Safe dynamic load for Apple Silicon)

    private func loadDisplayServices() {
        let path = "/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices"
        guard let handle = dlopen(path, RTLD_LAZY) else { return }
        displayServicesHandle = handle
        if let sym = dlsym(handle, "DisplayServicesGetBrightness") {
            getBrightnessFn = unsafeBitCast(sym, to: DisplayServicesGetBrightnessFunc.self)
        }
    }

    func readBuiltInBrightness() -> Float? {
        guard let fn = getBrightnessFn else { return nil }
        var displayCount: UInt32 = 0
        var displays = [CGDirectDisplayID](repeating: 0, count: 8)
        guard CGGetOnlineDisplayList(8, &displays, &displayCount) == .success, displayCount > 0 else {
            return nil
        }

        // Prefer built-in MacBook display; fallback to main display
        let targetDisplay: CGDirectDisplayID = displays.prefix(Int(displayCount)).first(where: { CGDisplayIsBuiltin($0) != 0 }) ?? CGMainDisplayID()

        var brightness: Float = 0
        let err = fn(targetDisplay, &brightness)
        guard err == 0, brightness.isFinite else { return nil }
        return max(0, min(1, brightness))
    }
}

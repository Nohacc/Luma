import Foundation
import IOKit.ps
import Observation

@MainActor
@Observable
final class BatteryMonitor {
    static let shared = BatteryMonitor()

    var percentage: Int = 100
    var isCharging: Bool = false
    var isPluggedIn: Bool = false
    var timeRemainingMinutes: Int? = nil

    private var runLoopSource: CFRunLoopSource?

    private init() {
        refresh()
        startPowerSourceObserver()
    }

    func refresh() {
        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sources = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef] else {
            return
        }

        for ps in sources {
            guard let desc = IOPSGetPowerSourceDescription(blob, ps)?.takeUnretainedValue() as? [String: Any] else {
                continue
            }
            if let type = desc[kIOPSTypeKey] as? String, type != kIOPSInternalBatteryType {
                continue
            }

            let cur = desc[kIOPSCurrentCapacityKey] as? Int ?? 100
            let maxCap = max(1, desc[kIOPSMaxCapacityKey] as? Int ?? 100)
            let pct = min(100, max(0, Int(round(Double(cur) / Double(maxCap) * 100.0))))
            let powerState = desc[kIOPSPowerSourceStateKey] as? String
            let charging = desc[kIOPSIsChargingKey] as? Bool ?? false

            self.percentage = pct
            self.isCharging = charging
            self.isPluggedIn = (powerState == kIOPSACPowerValue)

            if charging {
                let toFull = desc[kIOPSTimeToFullChargeKey] as? Int ?? -1
                self.timeRemainingMinutes = toFull > 0 ? toFull : nil
            } else {
                let toEmpty = desc[kIOPSTimeToEmptyKey] as? Int ?? -1
                self.timeRemainingMinutes = toEmpty > 0 ? toEmpty : nil
            }
            break
        }
    }

    var statusText: String {
        if isCharging {
            if let mins = timeRemainingMinutes {
                return "Đang sạc · \(formatMinutes(mins)) đầy"
            }
            return "Đang sạc"
        } else if isPluggedIn {
            return "Đã cắm nguồn · Đầy"
        } else if let mins = timeRemainingMinutes {
            return "Còn khoảng \(formatMinutes(mins))"
        }
        return "Đang dùng pin"
    }

    private func formatMinutes(_ mins: Int) -> String {
        let h = mins / 60
        let m = mins % 60
        if h > 0 { return "\(h)g \(m)p" }
        return "\(m) phút"
    }

    private func startPowerSourceObserver() {
        let callback: IOPowerSourceCallbackType = { _ in
            Task { @MainActor in
                BatteryMonitor.shared.refresh()
            }
        }
        if let source = IOPSNotificationCreateRunLoopSource(callback, nil)?.takeRetainedValue() {
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
            self.runLoopSource = source
        }
    }
}

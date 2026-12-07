import Foundation
import IOKit.ps

/// Pauses harvesting while the Mac runs on battery and resumes when power returns,
/// unless the person turned this off. Only an automatic pause is undone automatically:
/// a pause the person chose stays until they press Resume.
@MainActor
final class HarvestPowerPolicy {
    static let settingKey = "harvest.pauseOnBattery"
    nonisolated(unsafe) private var source: CFRunLoopSource?
    private var onChange: ((Bool) -> Void)?

    static var isEnabled: Bool {
        get { UserDefaults.standard.object(forKey: settingKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: settingKey) }
    }

    /// True when the current power source is the internal battery.
    nonisolated static func isOnBattery() -> Bool {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String? else { return false }
        return type == kIOPSBatteryPowerValue
    }

    /// Calls `onChange(onBattery)` whenever the power source changes.
    func start(_ onChange: @escaping (Bool) -> Void) {
        self.onChange = onChange
        let context = Unmanaged.passUnretained(self).toOpaque()
        guard let loopSource = IOPSNotificationCreateRunLoopSource({ context in
            guard let context else { return }
            let policy = Unmanaged<HarvestPowerPolicy>.fromOpaque(context).takeUnretainedValue()
            MainActor.assumeIsolated { policy.onChange?(HarvestPowerPolicy.isOnBattery()) }
        }, context)?.takeRetainedValue() else { return }
        source = loopSource
        CFRunLoopAddSource(CFRunLoopGetMain(), loopSource, .defaultMode)
    }

    deinit {
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .defaultMode) }
    }
}

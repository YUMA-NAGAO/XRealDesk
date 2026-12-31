import Foundation
import IOKit.ps
import XRCore

/// Event-driven power & thermal governor for Apple Silicon Macs (zero polling).
/// Observes AC/Battery switches (`IOPSCreateLimitedPowerNotification`), macOS Low Power Mode,
/// and `ProcessInfo.thermalStateDidChangeNotification`. Degrades immediately when hot/on battery,
/// and waits 45 s of cool/AC headroom before stepping back up.
final class PowerGovernor: ObservableObject {
    @Published private(set) var budget: PowerBudget
    private let settings: Settings
    private var tokens: [NSObjectProtocol] = []
    private var powerSource: CFRunLoopSource?
    private var tier: PowerTier
    private var relaxWork: DispatchWorkItem?
    var onBudgetChange: ((PowerBudget) -> Void)?

    init(settings: Settings) {
        self.settings = settings
        // Read thermalState before registering notification (required by Apple docs).
        self.tier = Self.readTier(settings)
        self.budget = Self.buildBudget(settings, self.tier)

        let nc = NotificationCenter.default
        for name in [ProcessInfo.thermalStateDidChangeNotification, Notification.Name.NSProcessInfoPowerStateDidChange] {
            tokens.append(nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.refresh()
            })
        }
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        if let src = IOPSCreateLimitedPowerNotification({ rawCtx in
            guard let rawCtx else { return }
            let gov = Unmanaged<PowerGovernor>.fromOpaque(rawCtx).takeUnretainedValue()
            DispatchQueue.main.async { gov.refresh() }
        }, ctx)?.takeRetainedValue() {
            CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
            powerSource = src
        }
    }

    deinit {
        relaxWork?.cancel()
        for t in tokens { NotificationCenter.default.removeObserver(t) }
        if let src = powerSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), src, .commonModes) }
    }

    func refresh() {
        let next = Self.readTier(settings)
        relaxWork?.cancel()
        relaxWork = nil
        if next.rawValue >= tier.rawValue {
            tier = next
        } else {
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.tier = Self.readTier(self.settings)
                self.publishIfChanged()
            }
            relaxWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 45, execute: work)
        }
        publishIfChanged()
    }

    private func publishIfChanged() {
        let next = Self.buildBudget(settings, tier)
        guard next != budget else { return }
        budget = next
        onBudgetChange?(next)
    }

    private static func buildBudget(_ s: Settings, _ t: PowerTier) -> PowerBudget {
        PowerBudget.make(s.performanceProfile.defaults, refreshRate: s.refreshRate,
                         captureThrottle: s.captureThrottle, tier: t)
    }

    private static func readTier(_ s: Settings) -> PowerTier {
        var onBattery = false
        if let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
           let type = IOPSGetProvidingPowerSourceType(info)?.takeRetainedValue() {
            onBattery = (type as String) == kIOPSBatteryPowerValue
        }
        let pi = ProcessInfo.processInfo
        return PowerTier.resolve(onBattery: onBattery, lowPower: pi.isLowPowerModeEnabled,
                                 thermal: pi.thermalState, guardOn: s.thermalGuard)
    }
}

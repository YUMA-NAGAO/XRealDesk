import Foundation
import simd

/// Hardware detection, Apple Silicon / M1 Air 120Hz Ultra-Eco profiles, and unified
/// AC/Battery + Low Power Mode + Thermal power governor.
/// Pure logic in XRCore so `xrcheck` tests every chip tier and power state without hardware.
public enum PerformanceProfile: String, CaseIterable, Identifiable, Sendable {
    /// 120 Hz head tracking + decoupled 60 Hz virtual screens + FP16 grid-culled Eco shader +
    /// 3-tier gaze capture (60/15/2 fps). Designed for MacBook Air M1 (16 GB) fanless envelope.
    case m1Air120Eco
    /// Maximum battery life (60 Hz output & capture, 1x native, Eco shader).
    case m1Air60UltraBattery = "m1AirEco"
    /// Mid-tier balance: HiDPI crispness with decoupled 60 Hz capture & moderate GPU load.
    case balanced
    /// Maximum fidelity for actively cooled Pro/Max/Ultra or M4+ Macs: 3x HiDPI, 120 Hz, 2x quality, subpixel.
    case maxQuality

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .m1Air120Eco: return "120Hz Eco"
        case .m1Air60UltraBattery: return "60Hz Battery"
        case .balanced: return "Balanced"
        case .maxQuality: return "Max Quality"
        }
    }

    public var detail: String {
        switch self {
        case .m1Air120Eco:
            return "120 Hz head tracking over 60 Hz virtual screens, FP16 culled Eco shader, 60/15/2 fps gaze capture & low memory. Best for MacBook Air M1 (16 GB)."
        case .m1Air60UltraBattery:
            return "60 Hz head tracking & capture, 1x native screens, FP16 Eco shader. Longest battery life on fanless MacBook Air."
        case .balanced:
            return "120 Hz head tracking, HiDPI screens, 60 Hz decoupled capture and clean sharpening."
        case .maxQuality:
            return "120 Hz full HiDPI, 2x Ultra filter and subpixel text rendering. Best for M3/M4 or Pro/Max Macs."
        }
    }

    public struct Defaults: Equatable, Sendable {
        public var screenCount: Int
        public var hiDPI: Bool
        /// Glasses output / head-tracked compositor refresh rate (Hz).
        public var refreshRate: Int
        /// Virtual display WindowServer refresh rate (Hz). Decoupling at 60 Hz halves WindowServer
        /// compositing power while keeping head tracking & cursor at 120 Hz.
        public var virtualRefreshRate: Int
        public var gazedFPS: Int
        public var peripheralFPS: Int
        public var offscreenFPS: Int
        public var renderScale: Double
        public var subpixel: Int
        public var sharpen: Double
        public var ecoShader: Bool
        public var captureThrottle: Bool
        public var captureQueueDepth: Int
        public var lowMemoryHeadroom: Bool
    }

    public var defaults: Defaults {
        switch self {
        case .m1Air120Eco:
            return Defaults(
                screenCount: 2,
                hiDPI: false,
                refreshRate: 120,
                virtualRefreshRate: 60,
                gazedFPS: 60,
                peripheralFPS: 15,
                offscreenFPS: 2,
                renderScale: 1.0,
                subpixel: 0,
                sharpen: 0.20,
                ecoShader: true,
                captureThrottle: true,
                captureQueueDepth: 3,
                lowMemoryHeadroom: true
            )
        case .m1Air60UltraBattery:
            return Defaults(
                screenCount: 2,
                hiDPI: false,
                refreshRate: 60,
                virtualRefreshRate: 60,
                gazedFPS: 60,
                peripheralFPS: 15,
                offscreenFPS: 2,
                renderScale: 1.0,
                subpixel: 0,
                sharpen: 0.15,
                ecoShader: true,
                captureThrottle: true,
                captureQueueDepth: 3,
                lowMemoryHeadroom: true
            )
        case .balanced:
            return Defaults(
                screenCount: 2,
                hiDPI: true,
                refreshRate: 120,
                virtualRefreshRate: 60,
                gazedFPS: 60,
                peripheralFPS: 20,
                offscreenFPS: 3,
                renderScale: 1.5,
                subpixel: 0,
                sharpen: 0.30,
                ecoShader: true,
                captureThrottle: true,
                captureQueueDepth: 3,
                lowMemoryHeadroom: false
            )
        case .maxQuality:
            return Defaults(
                screenCount: 3,
                hiDPI: true,
                refreshRate: 120,
                virtualRefreshRate: 120,
                gazedFPS: 120,
                peripheralFPS: 60,
                offscreenFPS: 10,
                renderScale: 2.0,
                subpixel: 2,
                sharpen: 0.35,
                ecoShader: false,
                captureThrottle: false,
                captureQueueDepth: 5,
                lowMemoryHeadroom: false
            )
        }
    }
}

public struct HardwareInfo: Equatable, Sendable {
    public var cpuBrand: String
    public var modelIdentifier: String
    public var memoryGB: Int
    public var osMajor: Int
    public var osMinor: Int
    public var osPatch: Int
    public var isFanlessAir: Bool
    public var isBaseM1: Bool
    public var recommendedProfile: PerformanceProfile

    public var summary: String {
        let os = "\(osMajor).\(osMinor)" + (osPatch > 0 ? ".\(osPatch)" : "")
        let airTag = isFanlessAir ? " (Fanless Air)" : ""
        return "\(cpuBrand)\(airTag) · \(memoryGB) GB · macOS \(os)"
    }

    public static func detect() -> HardwareInfo {
        let cpu = sysctlString("machdep.cpu.brand_string") ?? "Apple Silicon"
        let model = sysctlString("hw.model") ?? "Mac"
        let bytes = ProcessInfo.processInfo.physicalMemory
        let gb = max(1, Int((Double(bytes) / 1_073_741_824.0).rounded()))
        let os = ProcessInfo.processInfo.operatingSystemVersion
        return classify(cpuBrand: cpu, modelIdentifier: model, memoryGB: gb, osVersion: os)
    }

    /// Pure classification helper (unit-tested in `xrcheck`).
    public static func classify(cpuBrand: String, modelIdentifier: String, memoryGB: Int,
                                osVersion: OperatingSystemVersion) -> HardwareInfo {
        let lowerCPU = cpuBrand.lowercased()
        let lowerModel = modelIdentifier.lowercased()

        let airModels: Set<String> = [
            "macbookair10,1", "mac14,2", "mac14,15", "mac15,12", "mac15,13", "mac16,12", "mac16,13",
        ]
        let isFanlessAir = lowerModel.contains("macbookair") || airModels.contains(lowerModel)

        let isProMaxUltra = lowerCPU.contains(" pro") || lowerCPU.contains(" max") || lowerCPU.contains(" ultra")
        let isBaseM1 = lowerCPU.contains("apple m1") && !isProMaxUltra
        let isBaseM2 = lowerCPU.contains("apple m2") && !isProMaxUltra
        let isIntel = lowerCPU.contains("intel")

        let profile: PerformanceProfile
        if isIntel || memoryGB <= 8 {
            profile = .m1Air60UltraBattery
        } else if isBaseM1 || (isFanlessAir && memoryGB <= 16) {
            profile = .m1Air120Eco
        } else if isBaseM2 || isFanlessAir || (!isProMaxUltra && memoryGB <= 16) {
            profile = .balanced
        } else {
            profile = .maxQuality
        }

        return HardwareInfo(
            cpuBrand: cpuBrand,
            modelIdentifier: modelIdentifier,
            memoryGB: memoryGB,
            osMajor: osVersion.majorVersion,
            osMinor: osVersion.minorVersion,
            osPatch: osVersion.patchVersion,
            isFanlessAir: isFanlessAir,
            isBaseM1: isBaseM1,
            recommendedProfile: profile
        )
    }

    private static func sysctlString(_ name: String) -> String? {
        var size: Int = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 1 else { return nil }
        var buf = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buf, &size, nil, 0) == 0 else { return nil }
        let bytes = buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }
}

/// Combined power & thermal tier: degrades capture FPS first, then shader complexity, and only
/// steps down 120 Hz head-tracked rendering to 60 Hz (a clean divisor of 120 Hz) on `.critical`.
public enum PowerTier: Int, CaseIterable, Sendable {
    case full = 0
    case battery = 1
    case saver = 2
    case hot = 3
    case critical = 4

    public var label: String {
        switch self {
        case .full: return "Nominal"
        case .battery: return "Battery Eco"
        case .saver: return "Low Power"
        case .hot: return "Hot (Cooling)"
        case .critical: return "Critical (60Hz)"
        }
    }

    public static func resolve(onBattery: Bool, lowPower: Bool,
                               thermal: ProcessInfo.ThermalState, guardOn: Bool) -> PowerTier {
        let heat: Int
        switch guardOn ? thermal : .nominal {
        case .nominal: heat = 0
        case .fair: heat = onBattery ? 2 : 1
        case .critical: heat = 4
        default: heat = 3
        }
        return PowerTier(rawValue: max(lowPower ? 2 : (onBattery ? 1 : 0), heat)) ?? .hot
    }
}

/// Thermal/power step-down policy for fanless Macs (M1 MacBook Air under sustained 120 Hz AR).
public struct ThermalAdaptation: Equatable, Sendable {
    public var supersampleCap: Float
    public var allowSubpixel: Bool
    public var sharpenCap: Float
    public var forceEcoShader: Bool
    public var forceCaptureThrottle: Bool
    /// nil = no cap; 60 = clean divisor of 120 Hz (never 45 Hz which causes judder on 120 Hz OLED).
    public var fpsCap: Int?
    public var label: String

    public static func forState(_ state: ProcessInfo.ThermalState, enabled: Bool) -> ThermalAdaptation {
        let tier = PowerTier.resolve(onBattery: false, lowPower: false, thermal: state, guardOn: enabled)
        return PowerBudget.make(PerformanceProfile.maxQuality.defaults, refreshRate: 120,
                                captureThrottle: false, tier: tier).look
    }
}

public struct PowerBudget: Equatable, Sendable {
    public var tier: PowerTier
    public var renderFPS: Int
    public var gazedFPS: Int
    public var peripheralFPS: Int
    public var offscreenFPS: Int
    public var look: ThermalAdaptation

    public static func make(_ p: PerformanceProfile.Defaults, refreshRate: Int,
                            captureThrottle: Bool, tier: PowerTier) -> PowerBudget {
        let c: (g: Int, p: Int, o: Int, ss: Float, sh: Float)
        switch tier {
        case .full:     c = (120, 120, 120, 2.0, 1.0)
        case .battery:  c = (60, 15, 2, 1.5, 0.25)
        case .saver:    c = (30, 10, 1, 1.0, 0.0)
        case .hot:      c = (20, 5, 1, 1.0, 0.0)
        case .critical: c = (15, 2, 1, 1.0, 0.0)
        }
        let forceEco = tier.rawValue >= PowerTier.saver.rawValue
        let crit = tier == .critical
        let g = min(p.gazedFPS, c.g)
        let per = (captureThrottle || forceEco) ? min(p.peripheralFPS, c.p) : g
        let off = (captureThrottle || forceEco) ? min(p.offscreenFPS, c.o) : g
        return PowerBudget(
            tier: tier,
            renderFPS: crit ? min(refreshRate, 60) : refreshRate,
            gazedFPS: max(1, g),
            peripheralFPS: max(1, per),
            offscreenFPS: max(1, off),
            look: ThermalAdaptation(
                supersampleCap: c.ss,
                allowSubpixel: !forceEco,
                sharpenCap: c.sh,
                forceEcoShader: forceEco || p.ecoShader,
                forceCaptureThrottle: forceEco,
                fpsCap: crit ? 60 : nil,
                label: tier.label
            )
        )
    }
}

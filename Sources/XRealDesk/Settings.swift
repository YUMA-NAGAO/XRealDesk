import Foundation
import CoreGraphics
import Combine
import XRCore

extension ScreenPlacement {
    var title: String {
        switch self {
        case .above: return "Above laptop"
        case .below: return "Below laptop"
        case .left: return "Left of laptop"
        case .right: return "Right of laptop"
        case .custom: return "Custom"
        }
    }
}

enum TrackingMode: String, CaseIterable, Identifiable {
    /// Screens stay fixed in space; turn your head to look between them.
    case anchored
    /// Anchored for normal head movement; a quick flick drags the screens along, and looking past
    /// the outermost screen pushes them into view.
    case smart
    /// The focused screen glides after your head with a slight lag (walking, lying down).
    case smoothFollow
    /// Screens are glued to your view (like plain mirroring).
    case headLocked
    var id: String { rawValue }
    var title: String {
        switch self {
        case .anchored: return "Anchored"
        case .smart: return "Smart"
        case .smoothFollow: return "Follow"
        case .headLocked: return "Locked"
        }
    }
    var detail: String {
        switch self {
        case .anchored: return "Screens stay put. Turn your head to look around."
        case .smart: return "Look around the whole group freely. Look past its edge on any side and it glides after you."
        case .smoothFollow: return "The screen in front of you glides after your head. ⌃⌥←/→ switches screens."
        case .headLocked: return "Screens move with your head. Use ⌃⌥←/→ to switch screens."
        }
    }
}

struct ResolutionPreset: Hashable, Identifiable {
    let width: Int
    let height: Int
    var id: String { "\(width)x\(height)" }
    var aspect: Float { Float(width) / Float(height) }
    var title: String {
        let ratio: String
        switch Double(width) / Double(height) {
        case 1.7...1.8: ratio = "16:9"
        case 1.55...1.65: ratio = "16:10"
        case 2.3...2.45: ratio = "21:9"
        case 3.5...3.6: ratio = "32:9"
        default: ratio = ""
        }
        return "\(width) × \(height)" + (ratio.isEmpty ? "" : "  (\(ratio))")
    }

    static let all: [ResolutionPreset] = [
        .init(width: 1280, height: 720),
        .init(width: 1600, height: 900),
        .init(width: 1920, height: 1080),
        .init(width: 2560, height: 1440),
        .init(width: 1920, height: 1200),
        .init(width: 2560, height: 1080),
        .init(width: 3440, height: 1440),
        .init(width: 3840, height: 1080),
    ]
    /// 1600 px across ~33° is 1:1 with the Air 2 Pro's ~49 px/degree: the sharpest default.
    static let `default` = ResolutionPreset(width: 1600, height: 900)

    static func from(id: String) -> ResolutionPreset {
        all.first { $0.id == id } ?? .default
    }
}

/// One-click setups.
struct LayoutPreset: Identifiable {
    let id: String
    let title: String
    let symbol: String
    let count: Int
    let rows: Int
    let resolution: ResolutionPreset
    let widthDegrees: Double
    let curve: Double

    static let all: [LayoutPreset] = [
        .init(id: "single", title: "Single", symbol: "rectangle", count: 1, rows: 1,
              resolution: .init(width: 1920, height: 1080), widthDegrees: 36, curve: 0.25),
        .init(id: "dual", title: "Dual", symbol: "rectangle.split.2x1", count: 2, rows: 1,
              resolution: .default, widthDegrees: 33, curve: 0.45),
        .init(id: "triple", title: "Triple", symbol: "rectangle.split.3x1", count: 3, rows: 1,
              resolution: .default, widthDegrees: 33, curve: 0.55),
        .init(id: "ultrawide", title: "Wide", symbol: "rectangle.ratio.16.to.9", count: 1, rows: 1,
              resolution: .init(width: 3840, height: 1080), widthDegrees: 80, curve: 0.85),
        .init(id: "quad", title: "Quad", symbol: "rectangle.split.2x2", count: 4, rows: 2,
              resolution: .default, widthDegrees: 33, curve: 0.45),
        .init(id: "command", title: "Six", symbol: "square.grid.3x2", count: 6, rows: 2,
              resolution: .default, widthDegrees: 33, curve: 0.7),
    ]
}

/// User settings, persisted in UserDefaults. Main-thread only.
final class Settings: ObservableObject {
    private let d: UserDefaults

    /// A stored number, or the default if it's missing, not a number (NaN/∞ from a corrupted
    /// preferences file), or outside what the controls allow. (`min(max(nan, lo), hi)` is NaN.)
    private static func number(_ d: UserDefaults, _ key: String, _ lo: Double, _ hi: Double) -> Double {
        let v = d.double(forKey: key)
        let fallback = (d.volatileDomain(forName: UserDefaults.registrationDomain)[key] as? Double) ?? lo
        return v.isFinite ? min(max(v, lo), hi) : min(max(fallback, lo), hi)
    }

    // Screens
    /// Include the Mac's built-in screen as one of the screens shown in the glasses (default ON:
    /// 1 screen = Mac only, 2 screens = Mac + 1 virtual, 3 screens = Mac + 2 virtual).
    @Published var includeMacScreen: Bool { didSet { d.set(includeMacScreen, forKey: "includeMacScreen") } }
    /// Runtime aspect ratio of the Mac's physical display (not persisted; updated when displays change).
    @Published private(set) var macAspect: Float = 16.0 / 10.0
    @Published var screenCount: Int {
        didSet {
            d.set(screenCount, forKey: "screenCount")
            if oldValue != screenCount { switchLook(from: layoutKey(count: oldValue, rows: rows, resolution: resolutionID)) }
        }
    }
    @Published var rows: Int {
        didSet {
            d.set(rows, forKey: "rows")
            if oldValue != rows { switchLook(from: layoutKey(count: screenCount, rows: oldValue, resolution: resolutionID)) }
        }
    }

    // Each layout (screen count × rows × resolution) remembers its own curve, size and gap: going
    // 2 → 1 → 2 screens brings back exactly how the two looked. A layout never used before keeps
    // the current look (steppers) or takes its preset's (preset tiles).
    private func layoutKey(count: Int, rows: Int, resolution: String) -> String { "\(count)x\(rows)-\(resolution)" }
    private var currentLayoutKey: String { layoutKey(count: screenCount, rows: rows, resolution: resolutionID) }
    private var switchingLayout = false
    private func saveLook(as key: String) {
        var looks = (d.dictionary(forKey: "layoutLooks") as? [String: [Double]]) ?? [:]
        looks[key] = [curve, screenWidthDegrees, gapDegrees]
        d.set(looks, forKey: "layoutLooks")
    }
    /// Restores the saved look of the current layout; false if it has none.
    @discardableResult
    private func restoreLook() -> Bool {
        guard let v = (d.dictionary(forKey: "layoutLooks") as? [String: [Double]])?[currentLayoutKey], v.count == 3,
              v.allSatisfy(\.isFinite) else { return false }
        curve = min(max(v[0], 0), 1)
        screenWidthDegrees = min(max(v[1], 16), 100)
        gapDegrees = min(max(v[2], 0), 10)
        return true
    }
    private func switchLook(from oldKey: String) {
        guard !switchingLayout else { return }
        saveLook(as: oldKey)
        restoreLook()
    }
    @Published var resolutionID: String { didSet { d.set(resolutionID, forKey: "resolution") } }
    @Published var hiDPI: Bool { didSet { d.set(hiDPI, forKey: "hiDPI") } }
    /// Glasses output / head-tracked compositor refresh rate (60 or 120 Hz).
    @Published var refreshRate: Int { didSet { d.set(refreshRate, forKey: "refreshRate") } }
    /// Virtual display refresh rate (decoupled at 60 Hz in M1 120Hz Eco to halve WindowServer power).
    @Published var virtualRefreshRate: Int { didSet { d.set(virtualRefreshRate, forKey: "virtualRefreshRate") } }
    @Published var glassesIsMain: Bool { didSet { d.set(glassesIsMain, forKey: "glassesIsMain") } }
    @Published var placement: ScreenPlacement { didSet { d.set(placement.rawValue, forKey: "placement") } }
    /// Custom arrangement: each glasses screen's offset from the laptop screen's top-left (points).
    @Published var customOffsets: [Int: CGPoint] {
        didSet {
            d.set(Dictionary(uniqueKeysWithValues: customOffsets.map { ("\($0.key)", [Double($0.value.x), Double($0.value.y)]) }),
                  forKey: "customOffsets")
        }
    }

    // Layout
    /// Angular width of each screen in degrees (the Air 2 Pro shows ~39° × 22°).
    @Published var screenWidthDegrees: Double { didSet { d.set(screenWidthDegrees, forKey: "screenWidthDegrees") } }
    @Published var gapDegrees: Double { didSet { d.set(gapDegrees, forKey: "gapDegrees") } }
    /// 0 = flat wall, 1 = wrapped around you.
    @Published var curve: Double { didSet { d.set(curve, forKey: "curve") } }
    /// Raise (+) or lower (−) all screens, degrees.
    @Published var tiltDegrees: Double { didSet { d.set(tiltDegrees, forKey: "tiltDegrees") } }
    @Published var keepMissionControlLayout: Bool { didSet { d.set(keepMissionControlLayout, forKey: "keepMissionControlLayout") } }

    // Tracking
    @Published var trackingMode: TrackingMode { didSet { d.set(trackingMode.rawValue, forKey: "trackingMode") } }
    @Published var cursorFollowsGaze: Bool { didSet { d.set(cursorFollowsGaze, forKey: "cursorFollowsGaze") } }
    /// Failsafe: bake macOS's native cursor into ScreenCaptureKit frames instead of the 120 Hz Metal overlay.
    @Published var useSystemCursor: Bool { didSet { d.set(useSystemCursor, forKey: "useSystemCursor") } }
    /// When the cursor jumps to the screen you look at, focus the window you last used there.
    @Published var keyboardFollowsGaze: Bool { didSet { d.set(keyboardFollowsGaze, forKey: "keyboardFollowsGaze") } }
    /// Put windows back on their glasses screens after restarts, unplugging, sleep.
    @Published var windowMemory: Bool { didSet { d.set(windowMemory, forKey: "windowMemory") } }
    @Published var predictionMs: Double { didSet { d.set(predictionMs, forKey: "predictionMs") } }
    /// Neck model: turning or nodding swings your eyes around your neck, and the screens shift the
    /// way real objects at their distance would.
    @Published var neckModel: Bool { didSet { d.set(neckModel, forKey: "neckModel") } }
    /// Rolling scan-out compensation: the glasses light their rows one after another; while you
    /// turn, each row is drawn for where your head is when it lights. 0 off, 1 top→bottom, -1 bottom→top.
    @Published var scanOut: Int { didSet { d.set(scanOut, forKey: "scanOut") } }
    /// Screens ignore head wobble smaller than this (degrees): typing, breathing. 0 = off (recommended:
    /// any leash makes the screens ride along with small, slow head movements).
    @Published var stabilityDegrees: Double { didSet { d.set(stabilityDegrees, forKey: "stabilityDegrees") } }
    /// Smooth-follow lag time constant, seconds (smaller = snappier).
    @Published var followLag: Double { didSet { d.set(followLag, forKey: "followLag") } }
    /// Smart mode: 0 = only very fast flicks move the screens, 1 = gentle flicks do.
    @Published var flickSensitivity: Double { didSet { d.set(flickSensitivity, forKey: "flickSensitivity") } }
    /// Smart mode: a quick head flick also drags the screens along.
    @Published var smartFlick: Bool { didSet { d.set(smartFlick, forKey: "smartFlick") } }
    /// Rotates the picture clockwise (+) / counter-clockwise (−) to match how the glasses sit on your face.
    @Published var rollDegrees: Double { didSet { d.set(rollDegrees, forKey: "rollDegrees") } }
    /// How far away the screens sit (m). Only noticeable in 3D: their size stays the same.
    @Published var screenDistance: Double { didSet { d.set(screenDistance, forKey: "screenDistance") } }

    // Look
    @Published var sharpen: Double { didSet { d.set(sharpen, forKey: "sharpen") } }
    /// Subpixel text rendering for the glasses' color stripes: 0 off, 1 RGB, 2 BGR (the Air 2 Pro as
    /// seen through its mirror optics, chosen by eye at full strength), 3/4 the same with vertical stripes.
    @Published var subpixel: Int { didSet { d.set(subpixel, forKey: "subpixel") } }
    @Published var subpixelStrength: Double { didSet { d.set(subpixelStrength, forKey: "subpixelStrength") } }
    /// White point: −1 cooler … 0 neutral … +1 warmer.
    @Published var warmth: Double { didSet { d.set(warmth, forKey: "warmth") } }

    /// Linear-light multipliers for `warmth`, scaled so the strongest channel stays at 1 (no clipping).
    /// Roughly 6500 K ± 2500 K: warmer drops blue (and a little green), cooler drops red.
    var whitePoint: SIMD3<Float> {
        let w = Float(min(max(warmth, -1), 1))
        let rgb = w >= 0 ? SIMD3<Float>(1, 1 - 0.10 * w, 1 - 0.38 * w) : SIMD3<Float>(1 + 0.30 * w, 1 + 0.07 * w, 1)
        return rgb / max(rgb.x, max(rgb.y, rgb.z))
    }
    /// How much to dim screens you're not looking at.
    @Published var focusDim: Double { didSet { d.set(focusDim, forKey: "focusDim") } }
    /// Overall image brightness. Lower = more see-through on the glasses.
    @Published var brightness: Double { didSet { d.set(brightness, forKey: "brightness") } }
    @Published var highlightCursorScreen: Bool { didSet { d.set(highlightCursorScreen, forKey: "highlightCursorScreen") } }
    @Published var cornerRadius: Double { didSet { d.set(cornerRadius, forKey: "cornerRadius") } }
    /// Offscreen render scale: 1 = Standard, 1.5 = High, 2 = Ultra.
    @Published var renderScale: Double { didSet { d.set(renderScale, forKey: "renderScale") } }
    /// Correct the glasses' lens distortion with their factory calibration.
    @Published var lensCorrection: Bool { didSet { d.set(lensCorrection, forKey: "lensCorrection") } }

    // General
    @Published var performanceProfile: PerformanceProfile { didSet { d.set(performanceProfile.rawValue, forKey: "performanceProfile") } }
    @Published var thermalGuard: Bool { didSet { d.set(thermalGuard, forKey: "thermalGuard") } }
    @Published var ecoShader: Bool { didSet { d.set(ecoShader, forKey: "ecoShader") } }
    @Published var adaptiveIdleSave: Bool { didSet { d.set(adaptiveIdleSave, forKey: "adaptiveIdleSave") } }
    @Published var captureThrottle: Bool { didSet { d.set(captureThrottle, forKey: "captureThrottle") } }
    @Published var captureQueueDepth: Int { didSet { d.set(captureQueueDepth, forKey: "captureQueueDepth") } }
    @Published var lowMemoryHeadroom: Bool { didSet { d.set(lowMemoryHeadroom, forKey: "lowMemoryHeadroom") } }
    @Published var autoExtendDisplay: Bool { didSet { d.set(autoExtendDisplay, forKey: "autoExtendDisplay") } }
    @Published var hotkeysEnabled: Bool { didSet { d.set(hotkeysEnabled, forKey: "hotkeysEnabled") } }
    @Published var showHUD: Bool { didSet { d.set(showHUD, forKey: "showHUD") } }
    /// On quit, set the glasses to mirror the main screen (their normal state without XRealDesk).
    @Published var mirrorWhenQuitting: Bool { didSet { d.set(mirrorWhenQuitting, forKey: "mirrorWhenQuitting") } }
    /// Full diagnostic log on disk (frame timing, tracking health, events). Off: errors only.
    @Published var diagnosticLog: Bool { didSet { d.set(diagnosticLog, forKey: "diagnosticLog"); Log.diagnostics = diagnosticLog } }
    /// Seconds after the glasses come off before your windows move to the Mac (and back when you
    /// put them on). < 0 = never.
    @Published var glassesOffMoveDelay: Double { didSet { d.set(glassesOffMoveDelay, forKey: "glassesOffMoveDelay") } }
    @Published var showInDock: Bool { didSet { d.set(showInDock, forKey: "showInDock") } }

    var resolution: ResolutionPreset {
        get { .from(id: resolutionID) }
        set { resolutionID = newValue.id }
    }

    static let maxScreens = 8

    let hardware: HardwareInfo

    init(defaults: UserDefaults = .standard, hardware: HardwareInfo = HardwareInfo.detect()) {
        self.hardware = hardware
        let rec = hardware.recommendedProfile
        let pd = rec.defaults
        d = defaults
        d.register(defaults: [
            "performanceProfile": rec.rawValue,
            "thermalGuard": true,
            "ecoShader": pd.ecoShader,
            "adaptiveIdleSave": true,
            "captureThrottle": pd.captureThrottle,
            "captureQueueDepth": pd.captureQueueDepth,
            "lowMemoryHeadroom": pd.lowMemoryHeadroom,
            "includeMacScreen": true,
            "screenCount": pd.screenCount, "rows": 1, "resolution": ResolutionPreset.default.id, "hiDPI": pd.hiDPI,
            "refreshRate": pd.refreshRate, "virtualRefreshRate": pd.virtualRefreshRate, "glassesIsMain": false,
            "screenWidthDegrees": 33.0, "gapDegrees": 1.5, "curve": 0.55, "tiltDegrees": 0.0,
            "keepMissionControlLayout": false,
            "trackingMode": TrackingMode.smart.rawValue, "cursorFollowsGaze": true, "useSystemCursor": false, "keyboardFollowsGaze": true, "windowMemory": true,
            "predictionMs": 14.0, "neckModel": true, "scanOut": 1, "stabilityDegrees": 0.0, "followLag": 0.3, "flickSensitivity": 0.5, "smartFlick": false, "rollDegrees": 0.0, "screenDistance": 1.5,
            "sharpen": pd.sharpen, "subpixel": pd.subpixel, "subpixelStrength": 1.0, "warmth": 0.0, "focusDim": 0.25, "brightness": 1.0, "highlightCursorScreen": true, "cornerRadius": 0.018, "renderScale": pd.renderScale, "lensCorrection": true,
            "autoExtendDisplay": true, "hotkeysEnabled": true, "showHUD": true, "mirrorWhenQuitting": true, "glassesOffMoveDelay": 10.0, "diagnosticLog": false, "showInDock": true,
        ])
        performanceProfile = PerformanceProfile(rawValue: d.string(forKey: "performanceProfile") ?? "") ?? rec
        thermalGuard = d.bool(forKey: "thermalGuard")
        ecoShader = d.bool(forKey: "ecoShader")
        adaptiveIdleSave = d.bool(forKey: "adaptiveIdleSave")
        captureThrottle = d.bool(forKey: "captureThrottle")
        captureQueueDepth = min(max(d.integer(forKey: "captureQueueDepth"), 3), 6)
        lowMemoryHeadroom = d.bool(forKey: "lowMemoryHeadroom")
        includeMacScreen = d.bool(forKey: "includeMacScreen")
        screenCount = min(max(d.integer(forKey: "screenCount"), 1), Settings.maxScreens)
        rows = min(max(d.integer(forKey: "rows"), 1), 3)
        resolutionID = ResolutionPreset.from(id: d.string(forKey: "resolution") ?? "").id
        hiDPI = d.bool(forKey: "hiDPI")
        refreshRate = d.integer(forKey: "refreshRate") == 120 ? 120 : 60
        virtualRefreshRate = d.integer(forKey: "virtualRefreshRate") == 120 ? 120 : 60
        glassesIsMain = d.bool(forKey: "glassesIsMain")
        placement = ScreenPlacement(rawValue: d.string(forKey: "placement") ?? "") ?? .above
        var offsets: [Int: CGPoint] = [:]
        for (k, v) in (d.dictionary(forKey: "customOffsets") as? [String: [Double]]) ?? [:] where v.count == 2 {
            if let i = Int(k) { offsets[i] = CGPoint(x: v[0], y: v[1]) }
        }
        customOffsets = offsets
        screenWidthDegrees = Self.number(d, "screenWidthDegrees", 16, 100)
        gapDegrees = Self.number(d, "gapDegrees", 0, 10)
        curve = Self.number(d, "curve", 0, 1)
        tiltDegrees = Self.number(d, "tiltDegrees", -30, 30)
        keepMissionControlLayout = d.bool(forKey: "keepMissionControlLayout")
        trackingMode = TrackingMode(rawValue: d.string(forKey: "trackingMode") ?? "") ?? .smart
        cursorFollowsGaze = d.bool(forKey: "cursorFollowsGaze")
        useSystemCursor = d.bool(forKey: "useSystemCursor")
        keyboardFollowsGaze = d.bool(forKey: "keyboardFollowsGaze")
        windowMemory = d.bool(forKey: "windowMemory")
        predictionMs = Self.number(d, "predictionMs", 0, 40)
        // The old 0.03° default made screens trail small head movements by ~40 ms (measured on real
        // recordings: world-lock error halves without it). Move anyone still on it to off, once.
        if !d.bool(forKey: "stabilityOffMigrated") {
            if abs(Self.number(d, "stabilityDegrees", 0, 0.4) - 0.03) < 0.001 { d.set(0.0, forKey: "stabilityDegrees") }
            d.set(true, forKey: "stabilityOffMigrated")
        }
        stabilityDegrees = Self.number(d, "stabilityDegrees", 0, 0.4)
        neckModel = d.bool(forKey: "neckModel")
        scanOut = min(max(d.integer(forKey: "scanOut"), -1), 1)
        followLag = Self.number(d, "followLag", 0.05, 1.0)
        flickSensitivity = Self.number(d, "flickSensitivity", 0, 1)
        smartFlick = d.bool(forKey: "smartFlick")
        rollDegrees = Self.number(d, "rollDegrees", -15, 15)
        screenDistance = Self.number(d, "screenDistance", 0.5, 10)
        sharpen = Self.number(d, "sharpen", 0, 1)
        subpixel = min(max(d.integer(forKey: "subpixel"), 0), 4)
        subpixelStrength = Self.number(d, "subpixelStrength", 0, 1)
        warmth = Self.number(d, "warmth", -1, 1)
        focusDim = Self.number(d, "focusDim", 0, 0.8)
        brightness = Self.number(d, "brightness", 0.2, 1)
        highlightCursorScreen = d.bool(forKey: "highlightCursorScreen")
        cornerRadius = Self.number(d, "cornerRadius", 0, 0.06)
        renderScale = Self.number(d, "renderScale", 1, 2)
        lensCorrection = d.bool(forKey: "lensCorrection")
        autoExtendDisplay = d.bool(forKey: "autoExtendDisplay")
        hotkeysEnabled = d.bool(forKey: "hotkeysEnabled")
        showHUD = d.bool(forKey: "showHUD")
        mirrorWhenQuitting = d.bool(forKey: "mirrorWhenQuitting")
        glassesOffMoveDelay = Self.number(d, "glassesOffMoveDelay", -1, 600)
        diagnosticLog = d.bool(forKey: "diagnosticLog")
        Log.diagnostics = d.bool(forKey: "diagnosticLog")
        showInDock = d.bool(forKey: "showInDock")
        // One-time upgrade for M1 Air 16GB users who previously landed on 60Hz Eco.
        if !d.bool(forKey: "eco120Migrated") {
            d.set(true, forKey: "eco120Migrated")
            if performanceProfile == .m1Air60UltraBattery && rec == .m1Air120Eco {
                apply(profile: .m1Air120Eco, includeScreenCount: false)
            }
        }
    }

    /// Number of macOS virtual displays to create (`0` when 1 screen with Mac included).
    var virtualCount: Int { includeMacScreen ? max(0, screenCount - 1) : screenCount }

    /// Slot index occupied by the Mac's built-in screen (bottom row, center-left), or `nil` when excluded.
    var macSlot: Int? { Arrangement.macSlot(count: screenCount, rows: rows, includeMacScreen: includeMacScreen) }

    /// Updates runtime `macAspect` from a resolved physical Mac display ID (read-only, never persisted).
    func updateMacAspect(display id: CGDirectDisplayID) {
        let b = CGDisplayBounds(id)
        guard b.width > 0, b.height > 0 else { return }
        let a = Float(b.width / b.height)
        if abs(a - macAspect) > 1e-3 { macAspect = a }
    }

    /// Settings that require (re)creating macOS virtual displays when changed.
    /// Uses `virtualCount` and `virtualRefreshRate` so switching glasses 60/120 Hz never tears down virtual screens.
    var displaySignature: String { displaySignature(virtualCount: virtualCount) }

    func displaySignature(virtualCount n: Int) -> String {
        n == 0 ? "" : "\(n)-\(resolutionID)-\(hiDPI)-\(virtualRefreshRate)"
    }

    func layout(macIncluded: Bool? = nil) -> ScreenLayout {
        let useMac = macIncluded ?? includeMacScreen
        let slot = Arrangement.macSlot(count: screenCount, rows: rows, includeMacScreen: useMac)
        let refAspect = (useMac && screenCount == 1) ? macAspect : resolution.aspect
        let aspects = (0..<screenCount).map { $0 == slot ? macAspect : resolution.aspect }
        return ScreenLayout(aspects: aspects, referenceAspect: refAspect, rows: rows,
                            widthDegrees: Float(screenWidthDegrees), gapDegrees: Float(gapDegrees),
                            curve: Float(curve), tiltDegrees: Float(tiltDegrees),
                            distance: Float(screenDistance))
    }

    func apply(_ p: LayoutPreset) {
        saveLook(as: currentLayoutKey)
        switchingLayout = true
        if p.id == "ultrawide" { includeMacScreen = false }   // 32:9 ultrawide requires a virtual display
        screenCount = p.count
        rows = p.rows
        resolution = p.resolution
        switchingLayout = false
        if !restoreLook() {
            screenWidthDegrees = p.widthDegrees
            curve = p.curve
        }
    }

    var matchingPreset: String? {
        LayoutPreset.all.first {
            $0.count == screenCount && $0.rows == rows && $0.resolution == resolution
                && abs($0.widthDegrees - screenWidthDegrees) < 0.5 && abs($0.curve - curve) < 0.01
        }?.id
    }

    /// Applies a hardware performance profile (120Hz Eco, 60Hz Battery, Balanced, or Max Quality).
    func apply(profile: PerformanceProfile, includeScreenCount: Bool = false) {
        let pd = profile.defaults
        performanceProfile = profile
        if includeScreenCount { screenCount = pd.screenCount }
        hiDPI = pd.hiDPI
        refreshRate = pd.refreshRate
        virtualRefreshRate = pd.virtualRefreshRate
        renderScale = pd.renderScale
        subpixel = pd.subpixel
        sharpen = pd.sharpen
        ecoShader = pd.ecoShader
        captureThrottle = pd.captureThrottle
        captureQueueDepth = pd.captureQueueDepth
        lowMemoryHeadroom = pd.lowMemoryHeadroom
    }

    /// The settings that work best for this Mac: on M1 / fanless Air 16GB uses 120Hz Eco;
    /// on M3/M4 Pro/Max uses full 120 Hz HiDPI. Leaves your layout alone.
    func applyRecommended() {
        apply(profile: hardware.recommendedProfile, includeScreenCount: false)
        thermalGuard = true
        adaptiveIdleSave = true
        trackingMode = .smart
        lensCorrection = true
        predictionMs = 14
        stabilityDegrees = 0
        neckModel = true
        scanOut = 1
        followLag = 0.3
        cursorFollowsGaze = true
        keyboardFollowsGaze = true
        windowMemory = true
        glassesOffMoveDelay = 10
        autoExtendDisplay = true
        mirrorWhenQuitting = true
        showHUD = true
        hotkeysEnabled = true
        focusDim = 0.25; brightness = 1; highlightCursorScreen = true; cornerRadius = 0.018; warmth = 0; subpixelStrength = 1
    }

    /// True when every recommended value for this Mac's hardware profile is already set.
    var isRecommended: Bool {
        let pd = hardware.recommendedProfile.defaults
        return hiDPI == pd.hiDPI && trackingMode == .smart && refreshRate == pd.refreshRate
            && virtualRefreshRate == pd.virtualRefreshRate && ecoShader == pd.ecoShader
            && abs(renderScale - pd.renderScale) < 0.05 && subpixel == pd.subpixel
            && captureThrottle == pd.captureThrottle && lensCorrection && predictionMs == 14
            && stabilityDegrees < 0.005 && neckModel && scanOut == 1 && cursorFollowsGaze
            && keyboardFollowsGaze && windowMemory && autoExtendDisplay && mirrorWhenQuitting
    }

    func resetLook() {
        let pd = performanceProfile.defaults
        subpixel = pd.subpixel
        subpixelStrength = 1
        warmth = 0
        sharpen = pd.sharpen; ecoShader = pd.ecoShader
        focusDim = 0.25; brightness = 1; highlightCursorScreen = true; cornerRadius = 0.018
    }
}

/// Stores learned gyro bias per headset serial.
final class DefaultsBiasStore: GlassesBiasStore, @unchecked Sendable {
    func loadBias(serial: String) -> SIMD3<Float>? {
        guard let a = UserDefaults.standard.array(forKey: "gyroBias.v2.\(serial)") as? [Double], a.count == 3 else { return nil }
        return SIMD3(Float(a[0]), Float(a[1]), Float(a[2]))
    }
    func saveBias(_ bias: SIMD3<Float>, serial: String) {
        UserDefaults.standard.set([Double(bias.x), Double(bias.y), Double(bias.z)], forKey: "gyroBias.v2.\(serial)")
    }
}

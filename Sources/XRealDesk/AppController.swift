import AppKit
import Combine
import Darwin
import Metal
import QuartzCore
import simd
import XRCore

struct EcoStats: Equatable {
    var refreshHz = 120
    var presentedFPS = 0
    var idlePercent = 0
    var captureCap = 60
    var gpuMs = 0.0
    var lowPower = false
    var thermal = "Nominal"
}

/// Separate 1 Hz observable so ControlPanel & SettingsView telemetry never triggers 15–60 Hz SwiftUI redraws.
final class EcoLive: ObservableObject {
    @Published var stats = EcoStats()
}

/// Owns everything and keeps it consistent. All state changes funnel into `reconcile()`, which is
/// idempotent: it looks at what's actually connected and makes the app match. That's what makes
/// plugging, unplugging, sleeping and display changes all recover on their own.
/// Values that change many times a second. Observed only by small leaf views.
final class LiveState: ObservableObject {
    @Published var gazeScreen: Int?
    @Published var cursorScreen: Int?
    /// Head yaw/pitch relative to the layout, radians.
    @Published var viewYawPitch = SIMD2<Float>(0, 0)
    @Published var renderFPS: Double = 0
    /// Which tracking model is in use (Settings > Tracking), and whether one is being trained.
    @Published var personalModelStatus = ""
    @Published var trainingModel = false
    @Published var hasPersonalModel = false
    /// A trained model waiting for the wearer's verdict (blind A/B, then Use it).
    @Published var hasCandidateModel = false
    @Published var recordedSessions = 0
    /// A stopped tracking session picks up at this level (0-based) next time.
    @Published var sessionResumeLevel: Int?
    @Published var imuRate: Double = 0
    /// The glasses are in their side-by-side 3D mode (button), running at 60 Hz.
    @Published var sideBySide = false
    /// Live thermal status and GPU frame time (for MacBook Air M1 thermal visibility).
    @Published var thermalLabel = "Nominal"
    @Published var gpuFrameMs: Double = 0
}

final class AppController: ObservableObject {

    // MARK: Published status (for the menu / settings UI)

    @Published private(set) var glassesState: GlassesHIDService.State = .searching
    @Published private(set) var deviceInfo: GlassesHIDService.DeviceInfo?
    @Published private(set) var glassesDisplayName: String?
    @Published private(set) var permissionGranted = CGPreflightScreenCaptureAccess()
    @Published private(set) var activeScreenCount = 0
    @Published private(set) var capturingCount = 0
    @Published private(set) var trackingHealthy = false
    @Published private(set) var needsRelaunchForPermission = false
    /// Accessibility permission (window memory + keyboard focus following your eyes).
    @Published private(set) var accessibilityGranted = WindowKeeper.isTrusted
    /// Detailed Accessibility permission state (detects post-re-sign TCC drift).
    @Published private(set) var axState: AXPermissionState = .checking
    /// Active display slots shown in the glasses (Mac built-in + virtual displays, ordered by layout).
    @Published private(set) var displaySlots: [DisplaySlot] = []
    /// Taken off your face (wear sensor): drawing is paused.
    @Published private(set) var glassesOffFace = false
    /// Called right before XRealDesk restarts itself (so the UI can remember where it was).
    var onBeforeRelaunch: (() -> Void)?
    /// Fast-changing values (gaze, fps…) live in their own object so only the small views that
    /// show them re-render, not the whole settings UI.
    let live = LiveState()
    let eco = EcoLive()

    let settings = Settings()
    private(set) lazy var power = PowerGovernor(settings: settings)
    let preview: Bool
    /// Set by the app delegate: opens the control panel (⌃⌥X).
    var onShowControlPanel: (() -> Void)?

    /// True only while a popover, floating panel, settings or setup window is actually visible.
    /// When false, `LiveState` & `EcoLive` publish 0 SwiftUI updates (zero background UI CPU).
    var uiVisible = false {
        didSet {
            guard uiVisible != oldValue else { return }
            if uiVisible {
                everyLive.next = 0
                everyStats.next = 0
                wakeUI()
            }
        }
    }
    /// Non-published raw telemetry (safe to read when UI is hidden, e.g. from menuNeedsUpdate).
    private(set) var rawEco = EcoStats()

    // MARK: Subsystems

    private let biasStore = DefaultsBiasStore()
    private let hid: GlassesHIDService
    /// The glasses screens, owned by the display host so they survive restarts (see DisplayHost).
    private let virtualDisplays = DisplayHostClient()
    /// Restarting (e.g. for a permission): leave the screens and their windows where they are.
    private var keepScreensOnQuit = false
    private var captures: [DisplayCapture] = []
    private var window: GlassesWindow?
    /// Side-by-side 3D with real depth (experimental; the flat picture felt better on the Air 2 Pro).
    private var stereoDepth = false
    /// Screen setup whose leaving windows were already moved onto the remaining screens.
    private var evacuatedFor: String?
    /// Stall watchdog: when rendering last (re)started after a deliberate pause.
    private var watchdogArmedAt: CFTimeInterval = 0
    /// Just-in-time frame start (`set jit=1`): measured to gain < 1 ms here (the GPU is shared with
    /// WindowServer, so there's little slack before the deadline), so off by default.
    private var lateStart = false
    private var presentDelay = 0
    private var handoffOffset: Double?
    private var followPresentation = true
    /// Record window positions at the next quiet moment (e.g. after the first check following a restore).
    private var needsWindowSnapshot = true
    /// Capture size relative to the screen's pixels (`set capturescale=`, for measuring).
    private var captureScale: CGFloat = 1
    private var sharpDownsample = true
    private var directRender = true
    private var renderer: Renderer?
    private let cursor = CursorController()
    private let overviewMonitor = OverviewMonitor()
    private var overview: SystemOverview.Presentation?
    private var workspaceFallbackSince: CFTimeInterval?
    private var restoreAfterOverview = false
    private let windows = WindowKeeper()
    private var tickCount = 0
    private var slowSeconds = 0
    private var screenChangeObserver: NSObjectProtocol?
    private var failedRepairs = 0
    private var lastNearView: [Int: TimeInterval] = [:]
    private var lastGazedAt: [Int: TimeInterval] = [:]
    private var lastRestoreAt: Date?
    private var lastStallRecovery: TimeInterval = 0
    private var lastResync: TimeInterval = 0
    private var lastWindowLook: TimeInterval = 0
    private var lastFrontPID: pid_t = 0
    /// Screen whose window should get keyboard focus once you've settled there and stopped typing.
    private var pendingFocus: (screen: Int, display: CGDirectDisplayID, since: CFTimeInterval)?
    /// Guided tracking session in progress (TrackingSession.swift).
    private var calibration: TrackingSession?
    /// Capture screens out of view at a trickle (`set capturethrottle=1`, or enabled by M1/Air Eco profile).
    private var captureThrottleOverride: Bool?
    private var effectiveCaptureThrottle: Bool {
        captureThrottleOverride ?? settings.captureThrottle || power.budget.look.forceCaptureThrottle
    }
    var hardware: HardwareInfo { settings.hardware }

    /// Adaptive main-thread polling rates (60/30/5/1 Hz) with timer coalescing tolerance so M1
    /// CPU cores sleep instead of waking 60x/s while reading or idle.
    private enum TickRate: Double {
        case fast = 60, active = 30, idle = 5, paused = 1
        var interval: Double { 1.0 / rawValue }
        var tolerance: Double { interval * (self == .fast ? 0.1 : self == .active ? 0.25 : 0.4) }
    }
    private struct Every {
        let interval: Double
        var next: Double = 0
        mutating func due(_ now: Double) -> Bool {
            guard now >= next else { return false }
            next = now + interval
            return true
        }
    }
    private var tickRate: TickRate = .active
    private var activeUntil: Double = 0
    private var lastTickAt: Double = 0
    private var wakeMonitors: [Any] = []
    private var axCheckGeneration: UInt64 = 0
    private enum AXKey {
        static let ever = "ax.everTrusted"
        static let hash = "ax.lastWorkingCDHash"
    }
    private var everyLive = Every(interval: 1.0 / 15)   // 15 Hz when UI visible
    private var everyStats = Every(interval: 1.0)       // 1 Hz telemetry
    private var everySize = Every(interval: 1.0)
    private var everyFPS = Every(interval: 1.0)
    private var everyMode = Every(interval: 2.0)
    private var everyHealth = Every(interval: 2.0)
    private var everyArrange = Every(interval: 2.0)
    private var everyTrust = Every(interval: 2.0)
    private var everySave = Every(interval: 30.0)
    private var everyWindowCheck = Every(interval: 0.25)
    private var lastCursorSeed: Int32?
    private var lastCursorCheck: Double = 0
    private static let cursorSeedFn: (@convention(c) () -> Int32)? =
        dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGSCurrentCursorSeed")
            .map { unsafeBitCast($0, to: (@convention(c) () -> Int32).self) }

    private var blindMapping: [HeadPredictor.Model] = []
    private var blindIndex = 0
    /// Blind A/B of the model in use against a newly trained one (when there is one).
    private var blindModels: [(name: String, model: HeadPredictor.Personal)] = []
    /// Scan-out compensation strength (`set scanscale=0.4`; see Compositor.Config.scanScale).
    private var scanScale: Float = 0.4

    private let hotkeys = Hotkeys()
    private var cancellables = Set<AnyCancellable>()

    // MARK: Spatial state

    private(set) var layout = ScreenLayout()
    /// Renders on its own thread; nil while there's no output window.
    private var compositor: Compositor? {
        didSet {
            compositor?.onPark = { [weak self] in self?.armWakeMonitors() }
            if compositor == nil { disarmWakeMonitor() }
        }
    }
    /// Focused screen (kept in front in smooth-follow / locked modes). Mirrors the compositor's.
    private var focusIndex = 0
    private var lastGaze: Int?
    private var trackingLostShown = false
    private var uiTimer: Timer?

    // MARK: Lifecycle bookkeeping

    private var glassesDisplayID: CGDirectDisplayID?
    private var arrangedKey: String?
    private var plannedDockEdge: Arrangement.DockEdge?
    private var arrangeAttempts = 0
    private var extendAttempts = 0
    private var teardownWork: DispatchWorkItem?
    private var reconcileWork: DispatchWorkItem?
    private var displayGeneration = 0
    private var restartCapturesAfterModes = false
    private var permissionTimer: Timer?
    private var lastSettingsSnapshot: [String: Double] = [:]

    init(preview: Bool) {
        self.preview = preview
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("XRealDesk", isDirectory: true)
        hid = GlassesHIDService(cacheDirectory: support, biasStore: biasStore)
        layout = settings.layout()
        lastSettingsSnapshot = settingsSnapshot()
    }

    func start() {
        Log.info("XRealDesk starting (preview: \(preview)) on \(hardware.summary) — profile: \(settings.performanceProfile.title)")
        live.thermalLabel = power.budget.look.label
        rawEco.thermal = power.budget.look.label
        rawEco.refreshHz = settings.refreshRate
        rawEco.captureCap = power.budget.gazedFPS
        power.onBudgetChange = { [weak self] budget in self?.powerBudgetChanged(budget) }
        hid.logger = { Log.info("[glasses] \($0)") }
        hid.onMotionWake = { [weak self] q, speed in self?.compositor?.wake(orientation: q, angularSpeed: speed) }
        hid.onStateChange = { [weak self] state in self?.glassesStateChanged(state) }
        hid.onDeviceInfo = { [weak self] info in
            self?.deviceInfo = info
            if let serial = info?.serial {
                self?.restoreRotation(for: serial)
                self?.loadPersonalModel(serial: serial)
            }
        }
        hid.onButton = { phys, virt, value in Log.info("Glasses button phys=\(phys) virt=\(virt) value=\(value)") }
        hid.onWornChange = { [weak self] worn in self?.wornChanged(worn) }
        hid.start()

        ensureRenderer()

        cursor.gazeFollowEnabled = settings.cursorFollowsGaze
        hotkeys.handler = { [weak self] in self?.handleHotkey($0) }
        if settings.hotkeysEnabled { hotkeys.register() }
        TypingLatency.start()
        lastHotkeys = settings.hotkeysEnabled

        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            DisplayBoundsCache.invalidate(changing: false)
            self?.lastDisplayChange = Date()
            self?.scheduleReconcile(after: 0.4)
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.refreshAccessibility()
        }
        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            DisplayBoundsCache.invalidate(changing: false)
            self?.systemDidWake()
        }
        ws.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            DisplayBoundsCache.invalidate(changing: false)
            self?.scheduleReconcile(after: 1.0)
        }
        let dnc = DistributedNotificationCenter.default()
        dnc.addObserver(forName: Notification.Name("com.xrealdesk.snapshot"), object: nil, queue: .main) { [weak self] _ in
            self?.requestSnapshot()
        }
        dnc.addObserver(forName: Notification.Name("com.xrealdesk.recenter"), object: nil, queue: .main) { [weak self] _ in
            self?.recenter()
        }

        // Test hook: end-to-end window memory check with one app's front window (object = bundle id).
        dnc.addObserver(forName: Notification.Name("com.xrealdesk.windowReport"), object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            self.windows.report(screens: self.virtualScreenList)
        }
        dnc.addObserver(forName: Notification.Name("com.xrealdesk.testWindowMemory"), object: nil, queue: .main) { [weak self] note in
            guard let self, let bundle = note.object as? String,
                  let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundle).first,
                  let wid = self.windows.frontWindowID(pid: app.processIdentifier),
                  let screen = self.virtualDisplays.screens.first else { Log.info("Test: setup failed"); return }
            let sb = CGDisplayBounds(screen.id)
            let onGlasses = CGRect(x: sb.minX + 200, y: sb.minY + 150, width: 700, height: 450)
            self.windows.debugPlace(pid: app.processIdentifier, windowID: wid, rect: onGlasses) { placed in
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    self.windows.suspended = false
                    self.windows.snapshot(screens: self.virtualScreenList, displaysStableFor: self.displaysStableFor)
                    let remembered = self.windows.entries[wid] != nil
                    self.windows.suspended = true
                    let home = CGDisplayBounds(DisplayConfigurator.homeDisplay(excluding: self.glassesDisplayID))
                    self.windows.debugPlace(pid: app.processIdentifier, windowID: wid, rect: CGRect(x: home.minX + 100, y: home.minY + 100, width: 700, height: 450)) { evicted in
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                            let mid = self.windows.currentFrame(of: wid)
                            self.restoreWindows()
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                                let end = self.windows.currentFrame(of: wid)
                                let moved = mid.map { abs($0.minX - onGlasses.minX) > 50 } ?? false
                                let ok = moved && (end.map { abs($0.minX - onGlasses.minX) < 2 && abs($0.minY - onGlasses.minY) < 2 } ?? false)
                                Log.info("Test window memory: placed \(placed), remembered \(remembered), evicted \(evicted) → \(mid.map { "\($0.origin)" } ?? "?"), restored to \(end.map { "\($0.origin)" } ?? "?") [expected \(onGlasses.origin)] → \(ok ? "PASS" : "FAIL")")
                            }
                        }
                    }
                }
            }
        }

        // Diagnostics: record raw head-motion data for offline tuning (object = seconds).
        dnc.addObserver(forName: Notification.Name("com.xrealdesk.recordIMU"), object: nil, queue: .main) { [weak self] note in
            let seconds = (note.object as? String).flatMap(Double.init) ?? 60
            let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/XRealDesk", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let stamp = ISO8601DateFormatter.string(from: Date(), timeZone: .current,
                                                    formatOptions: [.withYear, .withMonth, .withDay, .withTime])
            self?.hid.recordIMU(to: dir.appendingPathComponent("imu-\(stamp).csv"), seconds: seconds)
        }

        // Scripting hook: `com.xrealdesk.set` with object "key=value" (preset, screens, curve, size, height, mode).
        dnc.addObserver(forName: Notification.Name("com.xrealdesk.set"), object: nil, queue: .main) { [weak self] note in
            guard let self, let arg = note.object as? String else { return }
            let parts = arg.split(separator: "=", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { return }
            let v = parts[1]
            switch parts[0] {
            case "preset": if let p = LayoutPreset.all.first(where: { $0.id == v }) { self.settings.apply(p) }
            case "screens": if let n = Int(v) { self.settings.screenCount = min(max(n, 1), Settings.maxScreens) }
            case "curve": if let x = Double(v) { self.settings.curve = min(max(x, 0), 1) }
            case "size": if let x = Double(v) { self.settings.screenWidthDegrees = x }
            case "height": if let x = Double(v) { self.settings.tiltDegrees = x }
            case "mode": if let m = TrackingMode(rawValue: v) { self.setMode(m) }
            case "mcworkspace": if v == "0" || v == "1" { self.settings.keepMissionControlLayout = v == "1" }
            case "lens": self.settings.lensCorrection = v == "1"
            case "warmth": if let x = Double(v) { self.settings.warmth = min(max(x, -1), 1) }
            case "subpixelstrength": if let x = Double(v) { self.settings.subpixelStrength = min(max(x, 0), 1) }
            case "subpixel":   // experiment: 0 off, 1 RGB, 2 BGR (across), 3 RGB, 4 BGR (down)
                self.settings.subpixel = min(max(Int(v) ?? 0, 0), 4)
            case "presentdelay":   // refreshes after the display link's target to show each frame (0 or 1)
                if let x = Int(v), (0...2).contains(x) { self.presentDelay = x; self.pushConfig() }
            case "followpresent":   // predict for when frames are actually shown: 1 on (default), 0 off
                self.followPresentation = v != "0"; self.pushConfig()
            case "handoff":   // experiment: start frames at deadline + N ms ("off" = normal)
                self.handoffOffset = Double(v).map { $0 / 1000 }; self.pushConfig()
            case "hud":     // show a message in the glasses (test cues)
                self.hud(v)
            case "trace":   // record every frame for N seconds (frames.csv), to find stutters
                self.compositor?.send(.trace(Double(v) ?? 10))
            case "stall":   // test: freeze the render thread for N seconds (the watchdog should recover)
                self.compositor?.send(.stall(Double(v) ?? 3))
            case "diagnostics": self.settings.diagnosticLog = v == "1"
            case "stability": if let x = Double(v) { self.settings.stabilityDegrees = min(max(x, 0), 0.4) }
            case "refresh": if let x = Int(v), x == 60 || x == 120 { self.settings.refreshRate = x }
            case "direct":   // 1 = single-pass renderer (default), 0 = two-pass (supersample + warp)
                self.directRender = v != "0"
                self.pushConfig()
            case "filter":   // 1 = Catmull-Rom downsample of the supersampled image, 0 = one bilinear tap
                self.sharpDownsample = v != "0"
                self.pushConfig()
            case "quality": if let x = Double(v) { self.settings.renderScale = min(max(x, 1), 2) }
            case "hidpi": self.settings.hiDPI = v == "1"

            case "sharpen": if let x = Double(v) { self.settings.sharpen = x }
            case "pause":   // diagnostics: stop drawing and capturing (1) / resume (0)
                if v == "1" { self.compositor?.stop(); self.stopCaptures() } else {
                    if let w = self.window { self.compositor?.start(fps: w.screen?.maximumFramesPerSecond ?? 120) }
                    self.syncCaptures(restartAll: false)
                }
            case "distance": if let x = Double(v) { self.settings.screenDistance = min(max(x, 0.5), 10) }
            case "depth":   // side-by-side 3D: 1 = real depth, 0 = the same flat picture in both eyes (default)
                self.stereoDepth = v == "1"
                self.pushConfig()
            case "capturescale":   // capture at this fraction of the screen's pixel size (0.4…1)
                self.captureScale = CGFloat(min(max(Double(v) ?? 1, 0.4), 1))
                for c in self.captures {
                    if let px = VirtualDisplayManager.pixelSize(of: c.displayID) {
                        c.matchSize(CGSize(width: (px.width * self.captureScale).rounded(), height: (px.height * self.captureScale).rounded()))
                    }
                }
            case "worn":    // test hook: as if the glasses' wear sensor reported off (0) / on (1)
                self.wornChanged(v != "0")
            case "jit":     // just-in-time frame start: 1 on (default), 0 off
                self.lateStart = v != "0"
                self.pushConfig()
            case "scan":    // rolling scan-out compensation: 0 off, 1 rows lit top to bottom, -1 bottom to top
                if let x = Int(v), (-1...1).contains(x) { self.settings.scanOut = x }
                self.hud(["Scan compensation: bottom → top", "Scan compensation off", "Scan compensation: top → bottom"][self.settings.scanOut + 1])
            case "scanscale":   // scan-out compensation strength (0…2, default 0.4)
                if let x = Float(v), x.isFinite { self.scanScale = min(max(x, 0), 2); self.pushConfig() }
            case "capturethrottle":   // 1 = capture screens out of view at a trickle, 0 = all at full rate, auto = follow profile
                self.captureThrottleOverride = v == "auto" ? nil : (v == "1")
            case "profile":
                if let p = PerformanceProfile(rawValue: v) {
                    self.settings.apply(profile: p, includeScreenCount: false)
                    self.hud("Profile: \(p.title)")
                }
            case "thermalguard":
                self.settings.thermalGuard = v != "0"
                self.power.refresh()
            case "ecoshader":
                self.settings.ecoShader = v != "0"
                self.pushConfig()
            case "idlesave":
                self.settings.adaptiveIdleSave = v != "0"
                self.pushConfig()
            case "calibrate":   // guided tracking calibration: 1 start, 0 cancel
                // "screenN" starts it on glasses screen N (tests).
                if v == "0" { self.calibration?.cancel() }
                else if v == "autopilot" { self.startCalibration(); self.calibration?.autopilot = true }
                else if v == "fresh" { self.startCalibration(fresh: true) }
                else { self.startCalibration(screen: v.hasPrefix("screen") ? Int(v.dropFirst(6)).map { $0 - 1 } : nil) }
            case "predictor":   // head prediction: 3 = hybrid with neural net (default), 1 = blended linear, 2 = first fit, 0 = constant speed
                self.hid.predictionModel = Int(v).flatMap(HeadPredictor.Model.init(rawValue:))
            case "steady":  // steady tracking: 1 = on (default), 0 = the previous tracking, for comparing
                self.hid.steadyTracking = v != "0"
                self.hud(self.hid.steadyTracking ? "Steady tracking on" : "Steady tracking off (old)")
            case "neck":    // 2D neck model: 1 = on (default), 0 = rotation only
                self.settings.neckModel = v != "0"
                self.hud(self.settings.neckModel ? "Neck model on" : "Neck model off")
            default: Log.info("Unknown set command \(arg)")
            }
        }

        settings.objectWillChange
            .debounce(for: .milliseconds(60), scheduler: RunLoop.main)
            .sink { [weak self] in self?.settingsChanged() }
            .store(in: &cancellables)

        windows.suspended = true   // until the first restore after the screens come up
        windows.onAXDisabled = { [weak self] in self?.markAXLost(apiDisabled: true) }
        refreshAccessibility()
        cursor.onGazeSwitch = { [weak self] index, displayID in
            guard let self, self.settings.keyboardFollowsGaze else { return }
            // Don't hand the keyboard over immediately: see tick() for the settle/typing guards.
            self.pendingFocus = (index, displayID, CACurrentMediaTime())
        }
        if !accessibilityGranted, !UserDefaults.standard.bool(forKey: "askedAccessibility") {
            UserDefaults.standard.set(true, forKey: "askedAccessibility")
            WindowKeeper.requestTrust()
        }

        if !permissionGranted {
            // Triggers the system prompt the first time; afterwards the setup window guides the user.
            if !UserDefaults.standard.bool(forKey: "askedScreenRecording") {
                UserDefaults.standard.set(true, forKey: "askedScreenRecording")
                CGRequestScreenCaptureAccess()
            }
            startPermissionPolling()
        }
        reconcile()
    }

    func shutdown() {
        Log.info("Shutting down")
        // Leave the glasses mirroring the main screen (their normal state without XRealDesk),
        // even if something had set them to extended for the session.
        let glassesForMirror = glassesDisplayID

        rememberWindows()
        if keepScreensOnQuit {
            Log.info("Restarting: keeping the glasses screens for the next XRealDesk")
            hotkeys.unregister()
            return
        }
        stopEverything()
        virtualDisplays.quit()
        if settings.mirrorWhenQuitting, glassesForMirror != nil || DisplayConfigurator.findGlassesDisplay() != nil,
           let exe = Bundle.main.executablePath {
            // macOS undoes this app's "extended while running" change as the process exits, which
            // would override a mirror set now. So a short-lived helper (this binary, no UI) sets
            // mirroring once we're gone.
            let helper = Process()
            helper.executableURL = URL(fileURLWithPath: exe)
            helper.arguments = ["--mirror-glasses"]
            try? helper.run()
            Log.info("Glasses will be set to mirror the main screen after quitting")
        }
        hotkeys.unregister()
    }

    /// Saves the next rendered glasses frame as a PNG in ~/Library/Logs/XRealDesk.
    func requestSnapshot() {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/XRealDesk", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        compositor?.send(.snapshot(dir.appendingPathComponent("snapshot.png")))
    }

    // MARK: Reconcile

    func scheduleReconcile(after delay: TimeInterval = 0.2) {
        reconcileWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.reconcile() }
        reconcileWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func reconcile() {
        reconcileWork = nil
        let gid = preview ? nil : DisplayConfigurator.findGlassesDisplay(lastKnown: glassesDisplayID)

        if !preview {
            // Glasses taken off: leave everything paused (and, after a while, the glasses mirrored)
            // until they're put back on.
            if glassesOff, gid != nil { return }
            guard let gid else {
                if glassesDisplayID != nil {
                    Log.info("Glasses display went away")
                    noteDisplayDrop()
                }
                resetOverview()
                glassesDisplayID = nil
                glassesDisplayName = nil
                cursor.guardDisplay = nil
                // Hide immediately so a full-screen black window never lands on the laptop screen.
                compositor?.stop()
                window?.orderOut(nil)
                if !displaySlots.isEmpty && teardownWork == nil {
                    // Grace period: brief cable glitches and 2D↔3D switches (~10 s display absence)
                    // shouldn't shuffle all your windows around.
                    let stillConnected: Bool = { if case .tracking = glassesState { return true }; return false }()
                    let grace: TimeInterval = stillConnected ? 30 : 15
                    let work = DispatchWorkItem { [weak self] in
                        guard let self, self.glassesDisplayID == nil else { return }
                        Log.info("Glasses display absent for \(Int(grace))s; stopping virtual screens and captures")
                        self.stopEverything()
                    }
                    teardownWork = work
                    DispatchQueue.main.asyncAfter(deadline: .now() + grace, execute: work)
                }
                return
            }
            teardownWork?.cancel()
            teardownWork = nil
            if glassesDisplayID != gid {
                Log.info("Glasses display found: \(gid) '\(DisplayConfigurator.name(of: gid))' \(CGDisplayBounds(gid))")
                arrangedKey = nil
                arrangeAttempts = 0
                extendAttempts = 0
            }
            glassesDisplayID = gid
            glassesDisplayName = DisplayConfigurator.name(of: gid)

            if DisplayConfigurator.isMirrored(gid) {
                cursor.guardDisplay = nil   // mirrored bounds are the main screen's: never guard those
                guard settings.autoExtendDisplay else { return }
                if Date() < displayUnstableUntil {
                    Log.info("Glasses display is unstable; leaving it alone for now")
                    scheduleReconcile(after: 5)
                    return
                }
                if extendAttempts < 4 {
                    extendAttempts += 1
                    // Safe macOS 27 mirror escalation: appOnly -> session only (never auto-escalate
                    // to `.permanent`, so quitting always cleanly restores the user's Mac display setup).
                    let scope: DisplayConfigurator.ExtendScope = extendAttempts >= 3 ? .session : .appOnly
                    Log.info("Glasses display \(gid) is mirrored (attempt \(extendAttempts), scope=\(scope.rawValue)); topology: \(DisplayConfigurator.diagnosticSummary())")
                    DisplayConfigurator.extend(gid, scope: scope)
                    scheduleReconcile(after: 1.0)
                } else {
                    Log.error("Glasses display stays mirrored; set it to 'Extended' in System Settings > Displays")
                }
                return
            }
            extendAttempts = 0
            // Ensure glasses display runs native 1x resolution @ max Hz (avoids 3840x2160 HiDPI scaling).
            if DisplayConfigurator.useNativeMode(gid) {
                scheduleReconcile(after: 0.6)
                return
            }
        }

        ensureVirtualDisplays()

        let screen: NSScreen?
        if preview {
            screen = nil
        } else {
            screen = gid.flatMap { DisplayConfigurator.screen(for: $0) }
            if screen == nil { scheduleReconcile(after: 0.5); return }
        }
        ensureWindow(on: screen)
        cursor.guardDisplay = preview ? nil : gid
        arrangeIfNeeded(glasses: gid)
        // Captures that were paused (glasses off) or lost resume here once the displays are up.
        if !glassesOff, !displaySlots.isEmpty, captures.count < displaySlots.count,
           displaySlots.allSatisfy({ CGDisplayIsOnline($0.id) != 0 }) {
            syncCaptures(restartAll: false)
        }
        refreshCaptureExclusions()
    }

    private func dropCaptures(_ predicate: (DisplayCapture) -> Bool) {
        let dead = captures.filter(predicate)
        guard !dead.isEmpty else { return }
        dead.forEach { $0.stop(); forgetTextures($0.index) }
        captures.removeAll(where: predicate)
        pushCaptures()
    }

    private func applySlots(mac: CGDirectDisplayID?) {
        if let mac { settings.updateMacAspect(display: mac) }
        let next = DisplaySlot.build(
            total: settings.screenCount,
            rows: settings.rows,
            mac: mac,
            virtuals: virtualDisplays.screens.map { (index: $0.index, id: $0.id, point: $0.pointSize, pixel: $0.pixelSize) }
        )
        let newLayout = settings.layout(macIncluded: mac != nil)
        let slotsChanged = next != displaySlots
        let layoutChanged = newLayout != layout
        if slotsChanged {
            resetOverview()
            displaySlots = next
            activeScreenCount = next.count
            pendingFocus = nil
            windows.invalidateFocus()
            // Drop any capture whose display disappeared, moved slot index, or changed ecoBuiltIn cap.
            dropCaptures { c in
                guard let slot = next.first(where: { $0.id == c.displayID && $0.index == c.index }) else { return true }
                let wantEcoCap = slot.isMacMain && !settings.hiDPI && CGDisplayIsBuiltin(slot.id) != 0
                return c.ecoBuiltIn != wantEcoCap
            }
            cursor.reset()
        }
        if layoutChanged {
            layout = newLayout
            focusIndex = min(focusIndex, max(0, layout.panels.count - 1))
        }
        if slotsChanged || layoutChanged {
            pushConfig()
            pushCaptures()
        }
    }

    private func ensureVirtualDisplays() {
        let mac = settings.includeMacScreen ? DisplaySlot.physicalMac(excluding: glassesDisplayID) : nil
        if let mac { settings.updateMacAspect(display: mac) }
        let want = mac == nil ? settings.screenCount : settings.virtualCount
        let sig = settings.displaySignature(virtualCount: want)

        if want == 0 {
            if !virtualDisplays.screens.isEmpty {
                rememberWindows()
                displayGeneration += 1   // cancel any in-flight waitForDisplaysThenCapture
                virtualDisplays.destroyAll()
                arrangedKey = nil
                lastPlannedOrigins = [:]
                evacuatedFor = nil
            }
            windows.suspended = false
            applySlots(mac: mac)
            if !glassesOff { syncCaptures(restartAll: false) }
            return
        }

        if virtualDisplays.screens.isEmpty {
            windows.suspended = true   // 0 -> N: avoid empty snapshot before restore
        } else if virtualDisplays.signature != sig {
            // Fewer virtual screens: evacuate leaving windows onto remaining virtual screens first.
            if settings.windowMemory, want < virtualDisplays.screens.count, evacuatedFor != sig,
               WindowKeeper.isTrusted {
                rememberWindows()
                evacuatedFor = sig
                let list = virtualScreenList
                windows.evacuate(from: list.filter { $0.index >= want }, to: list.filter { $0.index < want }) { [weak self] moved in
                    self?.scheduleReconcile(after: moved > 0 ? 0.3 : 0)
                }
                return
            }
            rememberWindows()
        }

        let result = virtualDisplays.sync(count: want, resolution: settings.resolution,
                                          hiDPI: settings.hiDPI, refreshRate: settings.virtualRefreshRate,
                                          lowMemoryHeadroom: settings.lowMemoryHeadroom)
        if result != .unchanged { evacuatedFor = nil }
        switch result {
        case .unchanged:
            applySlots(mac: mac)
            return
        case .recreated:
            // Keep the Mac's capture alive if it's still in the same slot; drop virtual captures.
            dropCaptures { $0.displayID != mac }
            forgetTextures(nil)
            cursor.reset()
        case .remoded:
            restartCapturesAfterModes = true
            forgetTextures(nil)
        case .resized:
            break
        }
        applySlots(mac: mac)
        arrangedKey = nil
        arrangeAttempts = 0
        displayGeneration += 1
        waitForDisplaysThenCapture(generation: displayGeneration, attempt: 0)
    }

    /// New virtual displays come online asynchronously. Once they're up, pin the intended mode,
    /// arrange them, then start capturing.
    private func waitForDisplaysThenCapture(generation: Int, attempt: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self, generation == self.displayGeneration else { return }
            let online = self.virtualDisplays.screens.allSatisfy { CGDisplayIsOnline($0.id) != 0 }
            if !online && attempt < 20 {
                self.waitForDisplaysThenCapture(generation: generation, attempt: attempt + 1)
                return
            }
            let modesOK = self.virtualDisplays.enforceModes()
            if !modesOK && attempt < 8 {
                self.waitForDisplaysThenCapture(generation: generation, attempt: attempt + 1)
                return
            }
            self.arrangeIfNeeded(glasses: self.glassesDisplayID)
            if !online {
                // Never all online: still let window memory resume instead of staying off all session.
                Log.error("Not all glasses screens came online")
                self.restoreWindows()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                guard let self, generation == self.displayGeneration, !self.glassesOff else { return }
                self.syncCaptures(restartAll: self.restartCapturesAfterModes)
                self.restartCapturesAfterModes = false
            }
        }
    }

    private func arrangeIfNeeded(glasses: CGDirectDisplayID?) {
        let ids = virtualDisplays.screens.map(\.id)
        let mac = displaySlots.first(where: \.isMacMain)
        let dockEdge = DisplayConfigurator.dockEdge
        // Mac-only 1-screen mode: no virtual displays to arrange; only park glasses if needed.
        if ids.isEmpty {
            guard let glasses, mac != nil, CGDisplayIsOnline(glasses) != 0 else { return }
            let key = "maconly-\(mac!.id)-\(glasses)-\(Int(CGDisplayBounds(glasses).width))"
            guard arrangedKey != key, arrangeAttempts < 3 else { return }
            arrangeAttempts += 1
            let origins = DisplayConfigurator.plannedOrigins(
                virtualIDs: [], count: 1, rows: 1, pointSize: mac!.pointSize,
                glasses: glasses, mainIndex: nil, includeMacScreen: true, dockEdge: dockEdge
            )
            DisplayConfigurator.arrange(origins, protectBuiltIn: true)
            lastPlannedOrigins = origins
            plannedDockEdge = dockEdge
            arrangedKey = key
            return
        }
        guard ids.allSatisfy({ CGDisplayIsOnline($0) != 0 }) else { return }
        // macOS 27 guard: ensure none of the virtual displays were auto-mirrored by WindowServer.
        DisplayConfigurator.unmirrorVirtualDisplays(ids)
        let glassesWidth = glasses.map { Int(CGDisplayBounds($0).width) } ?? 0
        let custom = settings.customOffsets.sorted { $0.key < $1.key }.map { "\($0.key):\(Int($0.value.x)),\(Int($0.value.y))" }.joined(separator: ";")
        let macKey = mac.map { "\($0.id)@\($0.index)/\(Int($0.pointSize.width))x\(Int($0.pointSize.height))" } ?? "none"
        let key = "\(ids)-\(glasses ?? 0)-\(glassesWidth)-\(settings.rows)-\(settings.glassesIsMain)-\(settings.placement.rawValue)-\(custom)-\(macKey)"
        guard arrangedKey != key, arrangeAttempts < 6 else { return }
        arrangeAttempts += 1
        let includeMac = mac != nil && settings.placement != .custom
        let origins = DisplayConfigurator.plannedOrigins(
            virtualIDs: ids,
            count: includeMac ? displaySlots.count : ids.count,
            rows: settings.rows,
            pointSize: virtualDisplays.screens[0].pointSize,
            glasses: glasses,
            mainIndex: (settings.glassesIsMain && !includeMac) ? centerPanelIndex() : nil,
            placement: settings.placement,
            customOffsets: settings.customOffsets,
            includeMacScreen: includeMac, dockEdge: dockEdge
        )
        let allowMainPivot = settings.glassesIsMain && !includeMac
        DisplayConfigurator.arrange(origins, protectBuiltIn: !allowMainPivot)
        arrangedKey = key
        lastPlannedOrigins = origins
        plannedDockEdge = dockEdge
        // WindowServer places newly attached displays asynchronously and can override us; verify and retry.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            guard let self, self.arrangedKey == key else { return }
            if DisplayConfigurator.virtualArrangementMatches(origins, virtualIDs: ids, glasses: glasses) {
                Log.info("Display arrangement verified")
                self.restoreWindows()
                self.arrangeAttempts = 0
            } else {
                let actual = ids.map { "\($0)@\(CGDisplayBounds($0).origin)" }.joined(separator: " ")
                Log.info("Arrangement not applied yet (attempt \(self.arrangeAttempts)); actual: \(actual)")
                self.arrangedKey = nil
                if self.arrangeAttempts < 6 {
                    self.arrangeIfNeeded(glasses: self.glassesDisplayID)
                } else {
                    self.restoreWindows()   // positions won't settle; restore anyway rather than never
                }
            }
        }
    }

    private func refreshCaptureExclusions() {
        guard let w = window else { return }
        for c in captures {
            c.setExcludedWindows(w.captureExclusions(for: c.displayID))
        }
    }

    private func ensureRenderer() {
        guard renderer == nil else { return }
        if let device = MTLCreateSystemDefaultDevice() {
            renderer = Renderer(device: device, pixelFormat: .bgra8Unorm_srgb)
        }
        if renderer == nil { Log.error("Metal unavailable; cannot render") }
    }

    private func ensureWindow(on screen: NSScreen?) {
        ensureRenderer()
        guard let renderer else { return }
        if window == nil {
            let w = GlassesWindow(screen: screen, preview: preview)
            w.hostView.metalLayer.device = renderer.device
            window = w
            let c = Compositor(renderer: renderer, layer: w.hostView.metalLayer, hid: hid)
            c.onAttentionChange = { [weak self] in self?.wakeUI() }
            compositor = c
            // Seed a guaranteed arrow cursor immediately so the pointer is never invisible on launch.
            cursorSignature = ""
            if let arrow = CursorImage.arrow { c.setCursor(arrow) }
            c.setCursorMode(system: settings.useSystemCursor, visible: true)
            // The display link binds to whichever screen the window is on when it starts. After a
            // move (e.g. the glasses' display dropped and came back) restart it once the window has
            // really landed, or frames get paced by the wrong display (the laptop's, at 80 Hz).
            if let o = screenChangeObserver { NotificationCenter.default.removeObserver(o) }
            screenChangeObserver = NotificationCenter.default.addObserver(forName: NSWindow.didChangeScreenNotification, object: w, queue: .main) { [weak self, weak w] _ in
                guard let self, let w, let c = self.compositor, w.isVisible, !self.glassesOff else { return }
                Log.info("Output window moved to \(w.screen?.localizedName ?? "?"); re-syncing to its refresh rate")
                self.refreshCaptureExclusions()
                c.stop()
                c.start(fps: self.effectiveRenderFPS(for: w.screen))
            }
            pushConfig()
            pushCaptures()
            c.send(.recenter(panel: centerPanelIndex()))
            startUITimer()
            Log.info(preview ? "Opened preview window" : "Opened output window on \(screen?.localizedName ?? "?")")
        } else if let screen, window?.screen != screen || window?.frame != screen.frame {
            window?.move(to: screen)
            compositor?.stop()   // re-bind the display link to the new screen
        }
        if window?.isVisible == false {
            window?.orderFrontRegardless()
        }
        refreshCaptureExclusions()
        compositor?.start(fps: effectiveRenderFPS(for: screen ?? window?.screen))
    }

    /// Respects the user's selected glasses refresh rate (120 Hz in M1 120Hz Eco), the display's
    /// physical ceiling, and the PowerGovernor (only drops to 60 Hz on `.critical`).
    private func effectiveRenderFPS(for screen: NSScreen?) -> Int {
        let displayMax = screen?.maximumFramesPerSecond ?? 120
        var target = min(displayMax, power.budget.renderFPS)
        if let cap = power.budget.look.fpsCap { target = min(target, cap) }
        return max(30, target)
    }

    private func powerBudgetChanged(_ budget: PowerBudget) {
        let label = budget.look.label
        live.thermalLabel = label
        rawEco.thermal = label
        rawEco.lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        rawEco.captureCap = budget.gazedFPS
        Log.info("Power budget changed: \(label) (render \(budget.renderFPS)Hz, capture \(budget.gazedFPS)/\(budget.peripheralFPS)/\(budget.offscreenFPS)fps, ecoShader=\(budget.look.forceEcoShader))")
        if settings.thermalGuard, budget.tier == .hot || budget.tier == .critical {
            hud("Cooling guard active — \(label)")
        }
        pushConfig()
        if let w = window, !glassesOff, compositor?.isRunning == true {
            compositor?.start(fps: effectiveRenderFPS(for: w.screen))
        }
    }

    /// Make captures match the active `displaySlots` (Mac built-in + virtual displays).
    /// Only starts what's missing unless `restartAll`. Excludes `GlassesWindow` before start to prevent hall-of-mirrors.
    private func syncCaptures(restartAll: Bool) {
        guard let device = renderer?.device else { return }
        permissionGranted = CGPreflightScreenCaptureAccess()
        guard permissionGranted else {
            Log.info("Screen Recording permission not granted yet; screens will show placeholders")
            startPermissionPolling()
            return
        }
        if restartAll { stopCaptures() }
        for s in displaySlots where !captures.contains(where: { $0.displayID == s.id && $0.index == s.index }) {
            let c = DisplayCapture(
                displayID: s.id,
                index: s.index,
                device: device,
                refreshRate: settings.virtualRefreshRate,
                queueDepth: settings.captureQueueDepth,
                limitBuiltIn: s.isMacMain && !settings.hiDPI,
                showsCursor: settings.useSystemCursor
            )
            if let w = window { c.setExcludedWindows(w.captureExclusions(for: s.id)) }
            c.onFrameArrived = { [weak self] in self?.compositor?.wake() }
            captures.append(c)
            c.start()
        }
        pushCaptures()
    }

    private func stopCaptures() {
        captures.forEach { $0.stop() }
        captures.removeAll()
        pushCaptures()
    }

    /// Final snapshot of which windows are on which glasses screen, taken while the screens still
    /// exist, then pause recording until they're restored.
    private func rememberWindows() {
        guard settings.windowMemory, !virtualDisplays.screens.isEmpty else { return }
        // Right after the screens came (back), windows are still where macOS dropped them: saving now
        // would overwrite your layout with the shuffle. Keep the memory as it was.
        if overview != nil || lastRestoreAt.map({ Date().timeIntervalSince($0) < 30 }) == true {
            windows.save()
            windows.suspended = true
            return
        }
        windows.snapshot(screens: virtualScreenList, displaysStableFor: 0)   // never forget on the way out
        windows.save()
        windows.suspended = true
    }

    private var virtualScreenList: [(index: Int, id: CGDirectDisplayID)] {
        virtualDisplays.screens.map { (index: $0.index, id: $0.id) }
    }

    private var slotScreenList: [(index: Int, id: CGDirectDisplayID)] {
        displaySlots.map { (index: $0.index, id: $0.id) }
    }

    private func restoreWindows() {
        // Arrangement and permission callbacks can arrive while the Dock owns the screen.
        guard overview == nil else { restoreAfterOverview = true; return }
        restoreAfterOverview = false
        let vScreens = virtualScreenList
        guard settings.windowMemory, !vScreens.isEmpty else { windows.suspended = false; return }
        lastRestoreAt = Date()
        Log.info("Window memory: restore requested for \(vScreens.count) virtual screen(s)")
        windows.restore(screens: vScreens) { [weak self] moved in
            guard let self else { return }
            // Let moved windows settle before recording positions again.
            DispatchQueue.main.asyncAfter(deadline: .now() + (moved > 0 ? 1.0 : 0)) { self.windows.suspended = false }
            if moved > 0 { self.hud("Put back \(moved) window\(moved == 1 ? "" : "s")") }
        }
    }

    /// A fresh output window and compositor (its own frame lock and display link), keeping the
    /// virtual screens and captures. Used when the renderer stalls.
    private func recreateRenderer() {
        detachCompositor()
        if let o = screenChangeObserver { NotificationCenter.default.removeObserver(o); screenChangeObserver = nil }
        stopUITimer()
        window?.orderOut(nil)
        window = nil
        scheduleReconcile()
    }

    private func detachCompositor() {
        // A timed-out thread still owns its compositor, layer and renderer until
        // threadMain exits. Retire that renderer with it. The next window gets a
        // fresh one without waiting for a second stall or racing a cache clear.
        if compositor?.stop() == false { renderer = nil }
        compositor = nil
    }

    private func stopEverything() {
        rememberWindows()
        displayGeneration += 1
        stopCaptures()
        virtualDisplays.destroyAll()
        resetOverview()
        restoreAfterOverview = false
        displaySlots = []
        activeScreenCount = 0
        windows.invalidateFocus()
        detachCompositor()
        stopUITimer()
        renderer?.forgetAll()
        if let o = screenChangeObserver { NotificationCenter.default.removeObserver(o); screenChangeObserver = nil }
        window?.orderOut(nil)
        window = nil
        arrangedKey = nil
        cursor.guardDisplay = nil
        cursor.reset()
    }

    private func systemDidWake() {
        Log.info("System woke; re-establishing glasses and capture")
        hid.reconnect()
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self else { return }
            self.reconcile()
            if !self.displaySlots.isEmpty, !self.glassesOff { self.syncCaptures(restartAll: true) }
        }
    }

    // MARK: Wear sensor

    /// Glasses are off your face (wear sensor). Rendering and capture are paused meanwhile.
    private var glassesOff = false
    private var glassesOffWork: DispatchWorkItem?
    /// The glasses screens were removed because the glasses stayed off.
    private var screensParkedForGlassesOff = false

    private func wornChanged(_ worn: Bool) {
        guard !preview, worn == glassesOff else { return }
        if worn { glassesPutOn() } else { glassesTakenOff() }
    }

    private func glassesTakenOff() {
        Log.info("Glasses taken off: pausing")
        resetOverview()
        glassesOff = true
        glassesOffFace = true
        compositor?.stop()
        stopCaptures()
        glassesOffWork?.cancel()
        let delay = settings.glassesOffMoveDelay
        guard delay >= 0 else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.glassesOff, !self.virtualDisplays.screens.isEmpty else { return }
            Log.info("Glasses off for \(Int(delay)) s: moving windows to the Mac")
            self.screensParkedForGlassesOff = true
            // Removing the glasses screens hands their windows to the Mac's screen; mirroring the
            // glasses keeps the pointer from wandering onto a display nobody is looking at.
            self.stopEverything()
            if let g = self.glassesDisplayID ?? DisplayConfigurator.findGlassesDisplay() {
                DisplayConfigurator.mirror(g, of: DisplayConfigurator.homeDisplay(excluding: g))
            }
        }
        glassesOffWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func glassesPutOn() {
        Log.info("Glasses put on\(screensParkedForGlassesOff ? ": bringing the glasses screens back" : ": resuming")")
        glassesOff = false
        glassesOffFace = false
        glassesOffWork?.cancel()
        glassesOffWork = nil
        let parked = screensParkedForGlassesOff
        screensParkedForGlassesOff = false
        if parked {
            // Same path as plugging in: extend, recreate the screens, put the windows back.
            extendAttempts = 0
            scheduleReconcile()
        } else {
            if let w = window { compositor?.start(fps: w.screen?.maximumFramesPerSecond ?? 120) }
            syncCaptures(restartAll: false)
        }
        // Screens in front of you once your head has settled.
        DispatchQueue.main.asyncAfter(deadline: .now() + (parked ? 4 : 0.8)) { [weak self] in
            guard let self, !self.glassesOff else { return }
            self.focusIndex = self.centerPanelIndex()
            self.compositor?.send(.recenter(panel: self.focusIndex))
        }
    }

    private func glassesStateChanged(_ state: GlassesHIDService.State) {
        glassesState = state
        Log.info("Glasses state: \(state)")
        if case .tracking = state {} else if glassesOff {
            // Unplugged (or reconnecting) while off: the wear state is unknown now; plugging back in
            // goes through the normal path.
            glassesOff = false
            glassesOffFace = false
            screensParkedForGlassesOff = false
            glassesOffWork?.cancel()
            glassesOffWork = nil
            scheduleReconcile()   // restarts drawing and, if they were paused, the captures
        }
        if case .tracking = state {
            compositor?.send(.trackingRestarted)
        }
    }

    // MARK: Permission

    func requestAccessibilityPermission() {
        if !WindowKeeper.requestTrust() {
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
        }
        refreshAccessibility()
    }

    private func markAXLost(apiDisabled: Bool) {
        axCheckGeneration &+= 1
        let defaults = UserDefaults.standard
        let oldHash = defaults.data(forKey: AXKey.hash)
        let currentHash = AXIdentity.currentHash
        if let oldHash, let currentHash, oldHash != currentHash {
            axState = .signatureChanged
        } else if defaults.bool(forKey: AXKey.ever) || (apiDisabled && AXIsProcessTrusted()) {
            axState = .review
        } else {
            axState = .denied
        }
        if accessibilityGranted { accessibilityGranted = false }
    }

    /// Re-verifies Accessibility with both `AXIsProcessTrusted()` and a live `probeAX` read,
    /// detecting stale post-re-sign TCC grants where the app was rebuilt/re-signed.
    func refreshAccessibility() {
        axCheckGeneration &+= 1
        let gen = axCheckGeneration
        guard AXIsProcessTrusted() else {
            markAXLost(apiDisabled: false)
            return
        }
        UserDefaults.standard.set(true, forKey: AXKey.ever)
        windows.probeAX { [weak self] error in
            guard let self, self.axCheckGeneration == gen else { return }
            guard AXIsProcessTrusted() else {
                self.markAXLost(apiDisabled: false)
                return
            }
            switch error {
            case .success:
                let wasGranted = self.accessibilityGranted
                self.axState = .granted
                self.accessibilityGranted = true
                if let h = AXIdentity.currentHash {
                    UserDefaults.standard.set(h, forKey: AXKey.hash)
                }
                if !wasGranted {
                    Log.info("Accessibility verified (CDHash \(AXIdentity.currentHashHex.prefix(12)))")
                    self.restoreWindows()
                }
            case .apiDisabled:
                self.markAXLost(apiDisabled: true)
            default:
                // Some environments return `.noValue` when no app is focused yet; treat trust as valid
                // unless `.apiDisabled`, while keeping `.unavailable` only before first grant.
                let wasGranted = self.accessibilityGranted
                self.axState = .granted
                self.accessibilityGranted = true
                if let h = AXIdentity.currentHash {
                    UserDefaults.standard.set(h, forKey: AXKey.hash)
                }
                if !wasGranted { self.restoreWindows() }
            }
        }
    }

    func requestScreenRecordingPermission() {
        if !CGRequestScreenCaptureAccess() {
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
        }
        startPermissionPolling()
    }

    private func startPermissionPolling() {
        guard permissionTimer == nil else { return }
        permissionTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] t in
            guard let self else { t.invalidate(); return }
            if CGPreflightScreenCaptureAccess() {
                t.invalidate()
                self.permissionTimer = nil
                self.permissionGranted = true
                Log.info("Screen Recording permission granted")
                if !self.virtualDisplays.screens.isEmpty, !self.glassesOff { self.syncCaptures(restartAll: true) }
                // If capture still doesn't deliver after granting, macOS wants a relaunch: do it for you.
                DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
                    guard let self, !self.glassesOff else { return }
                    let failing = self.captures.contains { if case .failed = $0.status { return true }; return false }
                        || (!self.captures.isEmpty && self.captures.allSatisfy { $0.latestFrame == nil })
                    self.needsRelaunchForPermission = failing
                    if failing {
                        Log.info("Screen Recording needs a restart to take effect; restarting")
                        self.hud("Restarting XRealDesk to finish turning on Screen Recording…")
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self.relaunch() }
                    }
                }
            }
        }
    }

    func relaunch() {
        onBeforeRelaunch?()
        keepScreensOnQuit = true
        let path = Bundle.main.bundlePath
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", "sleep 1; exec /usr/bin/open \"$0\"", path]   // path as an argument: no quoting issues
        try? task.run()
        NSApp.terminate(nil)
    }

    // MARK: Settings

    private var lastHotkeys = true

    private func settingsSnapshot() -> [String: Double] {
        ["size": settings.screenWidthDegrees, "curve": settings.curve, "tilt": settings.tiltDegrees,
         "gap": settings.gapDegrees, "brightness": settings.brightness, "sharpen": settings.sharpen,
         "focusDim": settings.focusDim, "roll": settings.rollDegrees, "stability": settings.stabilityDegrees, "prediction": settings.predictionMs, "flick": settings.flickSensitivity]
    }

    // MARK: Rotation per headset

    /// Tilt correction is a property of the headset (its sensor sits slightly rotated relative to its
    /// displays), so it's remembered per serial number and comes back whenever those glasses connect.
    private var rotationSerial: String?

    private func restoreRotation(for serial: String) {
        rotationSerial = serial
        let key = "rollDegrees-\(serial)"
        if let saved = UserDefaults.standard.object(forKey: key) as? Double, saved.isFinite {
            if abs(saved - settings.rollDegrees) > 0.01 {
                Log.info(String(format: "Rotation for headset %@: %.1f°", serial, saved))
                settings.rollDegrees = min(max(saved, -15), 15)
            }
        } else {
            UserDefaults.standard.set(settings.rollDegrees, forKey: key)
        }
    }

    private func settingsChanged() {
        if let serial = rotationSerial {
            let key = "rollDegrees-\(serial)"
            if (UserDefaults.standard.object(forKey: key) as? Double) != settings.rollDegrees {
                UserDefaults.standard.set(settings.rollDegrees, forKey: key)
            }
        }
        let macIncluded = displaySlots.contains(where: \.isMacMain) || settings.includeMacScreen
        let newLayout = settings.layout(macIncluded: macIncluded)
        if newLayout != layout {
            layout = newLayout
            focusIndex = min(focusIndex, max(0, layout.panels.count - 1))
            arrangedKey = nil
            arrangeAttempts = 0
        }
        power.refresh()
        pushConfig()   // every change reaches the render thread
        compositor?.setCursorMode(system: settings.useSystemCursor, visible: !settings.useSystemCursor && cursorVisible)

        cursor.gazeFollowEnabled = settings.cursorFollowsGaze
        if settings.hotkeysEnabled != lastHotkeys {
            lastHotkeys = settings.hotkeysEnabled
            settings.hotkeysEnabled ? hotkeys.register() : hotkeys.unregister()
        }

        // Live readout in the glasses while you drag a slider.
        let snap = settingsSnapshot()
        for (key, value) in snap where lastSettingsSnapshot[key] != value {
            switch key {
            case "size": hud(String(format: "Size  %.0f°", value))
            case "curve": hud(String(format: "Curve  %.0f%%", value * 100))
            case "tilt": hud(String(format: "Height  %+.0f°", value))
            case "gap": hud(String(format: "Gap  %.1f°", value))
            case "brightness": hud(String(format: "Brightness  %.0f%%", value * 100))
            case "sharpen": hud(String(format: "Sharpen  %.0f%%", value * 100))
            case "focusDim": hud(String(format: "Focus dim  %.0f%%", value * 100))
            case "roll": hud(value == 0 ? "Tilt  level" : String(format: "Tilt  %.1f° %@", abs(value), value > 0 ? "clockwise" : "counter-clockwise"))
            case "prediction": hud(String(format: "Timing  %.0f ms (screens lag → more, overshoot → less)", value))
            case "stability": hud(value < 0.005 ? "Stability  off" : String(format: "Stability  %.2f°", value))
            case "flick": hud(String(format: "Flick sensitivity  %.0f%%", value * 100))
            default: break
            }
        }
        lastSettingsSnapshot = snap

        let slotsMismatch = displaySlots.count != settings.screenCount
            || displaySlots.contains(where: \.isMacMain) != settings.includeMacScreen
            || displaySlots.first(where: \.isMacMain)?.index != settings.macSlot
        let macEcoCapMismatch = captures.contains { c in
            guard let slot = displaySlots.first(where: { $0.id == c.displayID }), slot.isMacMain else { return false }
            return c.ecoBuiltIn != (!settings.hiDPI && CGDisplayIsBuiltin(slot.id) != 0)
        }
        if settings.displaySignature != virtualDisplays.signature || slotsMismatch || macEcoCapMismatch {
            scheduleReconcile(after: 0.25)   // debounce steppers so we don't rebuild displays per click
        } else {
            arrangeIfNeeded(glasses: glassesDisplayID)
            if let w = window, !glassesOff, compositor?.isRunning == true {
                compositor?.start(fps: effectiveRenderFPS(for: w.screen))
            }
        }
    }

    // MARK: Actions

    // MARK: Personal tracking model

    private func loadPersonalModel(serial: String) {
        let saved = PersonalModel.load(serial: serial)
        if let s = saved, let m = PersonalModel.model(s) {
            HeadPredictor.current = m
            Log.info("Using the personal tracking model for headset \(serial)")
        } else {
            HeadPredictor.current = HeadPredictor.shipped
        }
        refreshPersonalModelStatus()
    }

    func refreshPersonalModelStatus() {
        let serial = deviceInfo?.serial
        let saved = serial.flatMap(PersonalModel.load)
        let candidate = serial.flatMap(PersonalModel.loadCandidate)
        let sessions = PersonalModel.sessions().count
        live.recordedSessions = sessions
        live.sessionResumeLevel = TrackingSession.savedResume()?.level
        live.hasPersonalModel = saved != nil
        live.hasCandidateModel = candidate != nil
        live.personalModelStatus = PersonalModel.status(saved, candidate: candidate, sessions: sessions)
    }

    /// Trains a model from the recorded sessions and uses it only if it's clearly steadier than the
    /// shipped one on held-back parts of those sessions. A few seconds, off the main thread.
    func trainPersonalModel() {
        guard !live.trainingModel else { return }
        guard let serial = deviceInfo?.serial else { hud("Connect your glasses to train a tracking model"); return }
        let sessions = PersonalModel.sessions()
        guard !sessions.isEmpty else { hud("Record a tracking session first"); return }
        let cal = hid.calibration
        live.trainingModel = true
        window?.hostView.showHUD("Training your tracking model…", seconds: 0)
        var lastShown = -1
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = PersonalTrainer.train(sessions: sessions, calibration: cal) { p in
                let pct = Int(p * 10) * 10
                DispatchQueue.main.async {
                    guard pct != lastShown else { return }
                    lastShown = pct
                    self?.window?.hostView.showHUD("Training your tracking model… \(pct)%", seconds: 0)
                }
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.live.trainingModel = false
                self.window?.hostView.hideHUD()
                guard let r = result else {
                    self.hud("Not enough recorded motion to train a model yet")
                    return
                }
                Log.info(String(format: "Personal model: jitter while moving %.3f → %.3f px, still %.3f → %.3f px (%.0f min)",
                                r.shipped.moving, r.personal.moving, r.shipped.still, r.personal.still, r.minutes))
                self.blindModels = []
                if r.isBetter {
                    PersonalModel.save(r, serial: serial)
                    PersonalModel.removeCandidate(serial: serial)
                    HeadPredictor.current = r.model
                    let s = PersonalModel.load(serial: serial)?.summary ?? ""
                    self.window?.hostView.showHUD("Your tracking model is \(s): using it", seconds: 5)
                } else if r.isWorthTrying {
                    PersonalModel.save(r, serial: serial, candidate: true)
                    let s = PersonalModel.loadCandidate(serial: serial)?.summary ?? ""
                    self.window?.hostView.showHUD("Your model is \(s). Compare blind with ⌃⌥B, then choose in Settings", seconds: 8)
                } else {
                    PersonalModel.removeCandidate(serial: serial)
                    self.window?.hostView.showHUD("Your model wasn't clearly steadier than the current one: keeping it", seconds: 5)
                }
                self.refreshPersonalModelStatus()
            }
        }
    }

    /// Back to the shipped tracking model (the personal one is deleted).
    func useDefaultTrackingModel() {
        if let serial = deviceInfo?.serial { PersonalModel.remove(serial: serial); PersonalModel.removeCandidate(serial: serial) }
        HeadPredictor.current = HeadPredictor.shipped
        endBlindCompare()
        refreshPersonalModelStatus()
    }

    /// The newly trained model (the candidate) becomes the one in use.
    func useCandidateTrackingModel() {
        guard let serial = deviceInfo?.serial, let s = PersonalModel.adoptCandidate(serial: serial), let m = PersonalModel.model(s) else { return }
        HeadPredictor.current = m
        endBlindCompare()
        hud("Using your tracking model")
        refreshPersonalModelStatus()
    }

    /// Keeps the model in use and drops the candidate.
    func discardCandidateTrackingModel() {
        guard let serial = deviceInfo?.serial else { return }
        PersonalModel.removeCandidate(serial: serial)
        loadPersonalModel(serial: serial)
        endBlindCompare()
    }

    private func endBlindCompare() {
        blindModels = []
        hid.predictionModel = .hybrid
        hud("Using the default tracking model")
    }

    /// Starts a guided tracking session across the glasses screens (the one you face shows the text).
    /// - Parameter fresh: start from level 1 instead of picking up a stopped session.
    func startCalibration(screen requested: Int? = nil, fresh: Bool = false) {
        guard calibration == nil, let compositor, !glassesOff, let win = window else {
            Log.info("A tracking session needs the glasses on and the screens up")
            return
        }
        let out = compositor.output
        let homeIndex = requested ?? out.gazeIndex ?? displaySlots.first?.index ?? 0
        let width = Float(settings.screenWidthDegrees)
        var screens: [TrackingSession.Screen] = []
        for slot in displaySlots {
            guard let ns = DisplayConfigurator.screen(for: slot.id), let p = layout.panels.first(where: { $0.index == slot.index }) else { continue }
            let aspect = Float(ns.frame.height / max(ns.frame.width, 1))
            screens.append(TrackingSession.Screen(index: slot.index, yaw: SpatialMath.degrees(p.yaw), pitch: SpatialMath.degrees(p.pitch),
                                                  width: width, height: width * aspect, window: SessionWindow(screen: ns)))
        }
        guard !screens.isEmpty else { return }
        // The screen you face first: it shows the text and the start dots.
        screens.sort { a, b in a.index == homeIndex ? true : b.index == homeIndex ? false : a.index < b.index }
        let session = TrackingSession(screens: screens, hid: hid)
        session.showInstruction = { [weak win] text in
            if let text { win?.hostView.showHUD(text, seconds: 0) } else { win?.hostView.hideHUD() }
        }
        session.showAim = { [weak win] p, progress, color in
            if let p { win?.hostView.showAim(at: p, progress: progress, color: color) } else { win?.hostView.hideAim() }
        }
        let layoutNow = layout
        session.surface = { a in layoutNow.surface(yawDegrees: a.x, pitchDegrees: a.y) }
        session.metresPerDegree = layoutNow.distance * .pi / 180
        session.setOverlay = { [weak compositor] items, hide in compositor?.setOverlay(items, hideScreens: hide) }
        session.showProgress = { [weak win] fraction, text in win?.hostView.showProgress(fraction, text: text) }
        session.onTrainRequested = { [weak self] in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self?.trainPersonalModel() }
        }
        session.onFinish = { [weak self] folder, completed in
            self?.compositor?.setOverlay([], hideScreens: false)
            self?.calibration = nil
            self?.refreshPersonalModelStatus()
            if completed, folder != nil { self?.hud("Session saved: train your model in Settings") }
        }
        calibration = session
        pendingFocus = nil
        session.start(fresh: fresh)
    }

    func recenter() {
        focusIndex = centerPanelIndex()
        compositor?.send(.recenter(panel: focusIndex))
        hud("Recentered")
    }

    func cycleMode() {
        let all = TrackingMode.allCases
        let next = all[(all.firstIndex(of: settings.trackingMode)! + 1) % all.count]
        setMode(next)
    }

    func setMode(_ mode: TrackingMode) {
        let old = settings.trackingMode
        guard mode != old else { return }
        // Carry the screen you're on across modes: from anchored it's the one you're looking at.
        if old == .anchored || old == .smart { focusIndex = lastGaze ?? centerPanelIndex() }
        settings.trackingMode = mode
        pushConfig()
        // Leaving "locked to view": swing the anchored layout so the focused screen is where you look.
        compositor?.send(.focus(panel: focusIndex, moveAnchor: old == .headLocked))
        hud(mode.title)
    }

    func step(_ delta: Int) {
        guard !layout.panels.isEmpty else { return }
        let gazeBased = settings.trackingMode == .anchored || settings.trackingMode == .smart
        let current = gazeBased ? (lastGaze ?? centerPanelIndex()) : focusIndex
        selectScreen(min(max(current + delta, 0), layout.panels.count - 1))
    }

    /// Unified explicit screen selection (chips, LayoutMap tap, ⌃⌥1–3, ⌃⌥←/→):
    /// centers the panel, warps cursor onto it, wakes Idle-Save immediately, and transfers keyboard focus.
    func selectScreen(_ target: Int) {
        guard layout.panels.indices.contains(target) else {
            hud("Screen \(target + 1) isn't available")
            return
        }
        focusIndex = target
        compositor?.send(.focus(panel: target, moveAnchor: settings.trackingMode != .headLocked))
        if let slot = displaySlots.first(where: { $0.index == target }) {
            cursor.moveCursor(toScreen: slot.id, now: CACurrentMediaTime())
            cursorVisible = true
            compositor?.setCursorMode(system: settings.useSystemCursor, visible: !settings.useSystemCursor)
            compositor?.setCursorScreen(target)
            compositor?.wake()
            if overview == nil { windows.focus(screen: target, displayID: slot.id, explicit: true) }
            hud(slot.isMacMain ? "Screen \(target + 1) · Mac" : "Screen \(target + 1)")
        } else {
            compositor?.wake()
            hud("Screen \(target + 1)")
        }
    }

    /// Backwards-compatible alias for explicit screen selection.
    func focus(screen target: Int) {
        selectScreen(target)
    }

    func zoom(_ delta: Double) {
        settings.screenWidthDegrees = min(max(settings.screenWidthDegrees + delta, 16), 100)
    }

    /// Screen width (degrees) at which one screen point maps to one glasses pixel: the sharpest size.
    func pixelPerfectWidthDegrees() -> Double {
        let cal = hid.calibration
        let w = Float(settings.resolution.width)
        return Double(SpatialMath.degrees(2 * atan(w / 2 / cal.focalX)))
    }

    private func handleHotkey(_ a: Hotkeys.Action) {
        switch a {
        case .recenter: recenter()
        case .toggleMode: cycleMode()
        case .previousScreen: step(-1)
        case .nextScreen: step(1)
        case .zoomIn: zoom(2)
        case .zoomOut: zoom(-2)
        case .raise: settings.tiltDegrees = min(settings.tiltDegrees + 2, 30)
        case .lower: settings.tiltDegrees = max(settings.tiltDegrees - 2, -30)
        case .moreCurve: settings.curve = min(settings.curve + 0.1, 1)
        case .lessCurve: settings.curve = max(settings.curve - 0.1, 0)
        case .controlPanel: onShowControlPanel?()
        case .rollClockwise: settings.rollDegrees = min(settings.rollDegrees + 0.5, 15)
        case .rollCounterClockwise: settings.rollDegrees = max(settings.rollDegrees - 0.5, -15)
        case .morePrediction: settings.predictionMs = min(settings.predictionMs + 2, 40)
        case .lessPrediction: settings.predictionMs = max(settings.predictionMs - 2, 0)
        case .cycleSubpixel:
            settings.subpixel = (settings.subpixel + 1) % 5
            let names = ["Off", "RGB  (1)", "BGR  (2)", "RGB, vertical  (3)", "BGR, vertical  (4)"]
            hud("Subpixel text: \(names[settings.subpixel])")
        case .blindCompare:
            // Blind A/B of two head predictors: which is A and which is B is random per launch and
            // written to ab-mapping.txt only (read it after deciding). With a newly trained model
            // waiting, it's that one against the model in use.
            let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/XRealDesk")
            if blindModels.isEmpty, let serial = deviceInfo?.serial,
               let c = PersonalModel.loadCandidate(serial: serial).flatMap(PersonalModel.model) {
                let inUse = PersonalModel.load(serial: serial).flatMap(PersonalModel.model)
                blindModels = [(inUse == nil ? "default" : "your earlier model", inUse ?? HeadPredictor.shipped), ("newly trained", c)].shuffled()
                try? "A=\(blindModels[0].name) B=\(blindModels[1].name)\n".write(to: dir.appendingPathComponent("ab-mapping.txt"), atomically: true, encoding: .utf8)
                blindIndex = 1
            }
            if !blindModels.isEmpty {
                blindIndex = 1 - blindIndex
                hid.predictionModel = .hybrid
                HeadPredictor.current = blindModels[blindIndex].model
                window?.hostView.showHUD(blindIndex == 0 ? "Model A" : "Model B")
                return
            }
            if blindMapping.isEmpty {
                blindMapping = [HeadPredictor.Model.blended, .hybrid].shuffled()
                try? "A=\(blindMapping[0]) B=\(blindMapping[1])\n".write(to: dir.appendingPathComponent("ab-mapping.txt"), atomically: true, encoding: .utf8)
                blindIndex = 1
            }
            blindIndex = 1 - blindIndex
            hid.predictionModel = blindMapping[blindIndex]
            window?.hostView.showHUD(blindIndex == 0 ? "Model A" : "Model B")
        case .toggleGazeCursor:
            settings.cursorFollowsGaze.toggle()
            hud(settings.cursorFollowsGaze ? "Cursor follows gaze: on" : "Cursor follows gaze: off")
        case .selectScreen1, .selectScreen2, .selectScreen3:
            if let i = a.screenIndex { selectScreen(i) }
        }
    }

    private func centerPanelIndex() -> Int {
        if let mac = displaySlots.first(where: \.isMacMain) { return mac.index }
        return layout.nearest(direction: SIMD3(0, 0, -1)) ?? 0
    }

    private var cursorSignature = ""
    private var cursorVisible = true

    private func updateCursorImage(now: Double, moved: Bool) {
        guard let compositor, !settings.useSystemCursor else { return }
        let force = cursorSignature.isEmpty
        guard cursorVisible || force else { return }
        let seed = Self.cursorSeedFn?()
        let age = now - lastCursorCheck
        guard force || age > 5.0 || (seed != nil ? seed != lastCursorSeed : age > (moved ? 0.1 : 1.0)) else { return }
        lastCursorSeed = seed
        lastCursorCheck = now
        guard let c = CursorImage.current() else { return }
        cursorSignature = "\(c.size)-\(c.hotSpot)-\(c.image.width)x\(c.image.height)"
        compositor.setCursor(c)
    }

    // MARK: Display stability

    /// If the glasses' display keeps dropping right after we reconfigure it, back off for a minute
    /// instead of looping (seen after the glasses' mode was switched by software).
    private var recentDrops: [Date] = []
    private var displayUnstableUntil = Date.distantPast

    private func noteDisplayDrop() {
        let now = Date()
        recentDrops = recentDrops.filter { now.timeIntervalSince($0) < 60 } + [now]
        if recentDrops.count >= 3 {
            displayUnstableUntil = now.addingTimeInterval(60)
            recentDrops.removeAll()
            Log.error("Glasses display dropped 3× within a minute; pausing display changes for 60 s. Replugging the glasses resets them.")
        }
    }

    /// Custom arrangement: remember where the glasses screens are right now (as arranged in
    /// System Settings → Displays) and keep them there from now on.
    func saveCurrentArrangement() {
        let home = CGDisplayBounds(DisplayConfigurator.homeDisplay(excluding: glassesDisplayID))
        var offsets: [Int: CGPoint] = [:]
        for s in virtualDisplays.screens {
            let b = CGDisplayBounds(s.id)
            offsets[s.index] = CGPoint(x: b.minX - home.minX, y: b.minY - home.minY)
        }
        settings.customOffsets = offsets
        settings.placement = .custom
        Log.info("Saved custom screen arrangement: \(offsets)")
        hud("Arrangement saved")
    }

    func openDisplaySettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Displays-Settings.extension")!)
    }

    /// The arrangement we last applied, to notice when macOS rearranges screens on its own later.
    private var lastPlannedOrigins: [CGDirectDisplayID: CGPoint] = [:]
    private var arrangementRepairs: [Date] = []
    private var userRearranged = false

    /// macOS sometimes re-shuffles displays after the fact (e.g. after a display change). Put the
    /// glasses screens back where they belong so the mouse moves between them and the laptop as laid
    /// out. Limited to 3 repairs a minute so we never fight macOS in a loop.
    private func checkArrangement() {
        let ids = virtualDisplays.screens.map(\.id)
        guard !lastPlannedOrigins.isEmpty, arrangedKey != nil, displaysStableFor > 3,
              !glassesOff, glassesDisplayID.map({ CGDisplayIsActive($0) != 0 }) ?? !ids.isEmpty,
              ids.allSatisfy({ CGDisplayIsOnline($0) != 0 }) else { return }
        let arrangingInSystemSettings = NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.systempreferences"
        let matches = DisplayConfigurator.virtualArrangementMatches(
            lastPlannedOrigins, virtualIDs: ids, glasses: glassesDisplayID)
        if arrangingInSystemSettings {
            userRearranged = !matches
            return
        }
        if matches {
            userRearranged = false
            failedRepairs = 0
            // Dock changes need not trigger a display notification. Issue one output-only
            // request. The next stable check verifies it and uses the bounded repair path
            // below on failure, just like the initial arrangement.
            let edge = DisplayConfigurator.dockEdge
            if let g = glassesDisplayID, CGDisplayIsActive(g) != 0, !DisplayConfigurator.isMirrored(g),
               edge != plannedDockEdge {
                let home = DisplayConfigurator.homeDisplay(excluding: g)
                let used = DisplayConfigurator.onlineDisplays().filter { $0 != g && CGDisplayIsActive($0) != 0 }
                if let plannedHome = lastPlannedOrigins[home],
                   let position = Arrangement.outputOrigin(size: CGDisplayBounds(g).size,
                                                          beside: used.map { CGDisplayBounds($0) }, dock: edge) {
                    lastPlannedOrigins[g] = Arrangement.savedOrigin(position, home: CGDisplayBounds(home).origin,
                                                                  plannedHome: plannedHome)
                    plannedDockEdge = edge
                    DisplayConfigurator.arrange([g: position])
                }
            }
            return
        }
        // Keep a manual arrangement, including the output in Mac-only mode. Do not
        // change the user's virtual-screen settings when there are no virtual screens.
        if userRearranged {
            userRearranged = false
            let home = DisplayConfigurator.homeDisplay(excluding: glassesDisplayID)
            if let plannedHome = lastPlannedOrigins[home] {
                for id in ids + (glassesDisplayID.map { [$0] } ?? []) {
                    lastPlannedOrigins[id] = Arrangement.savedOrigin(CGDisplayBounds(id).origin,
                        home: CGDisplayBounds(home).origin, plannedHome: plannedHome)
                }
            }
            if !ids.isEmpty { saveCurrentArrangement() }
            hud("Kept your screen arrangement")
            return
        }
        let now = Date()
        arrangementRepairs = arrangementRepairs.filter { now.timeIntervalSince($0) < 60 }
        guard arrangementRepairs.count < 3 else { return }
        // Repairs that never stick (macOS keeps refusing the layout) would reshuffle displays forever.
        guard failedRepairs < 5 else { return }
        if failedRepairs == 4 { Log.error("macOS keeps refusing the planned arrangement; leaving the screens where macOS puts them") }
        failedRepairs += 1
        arrangementRepairs.append(now)
        // When only the output drifted, leave the virtual displays exactly where
        // the user put them. Translate the saved origin back to live coordinates.
        if let g = glassesDisplayID, let saved = lastPlannedOrigins[g],
           DisplayConfigurator.virtualArrangementMatches(lastPlannedOrigins, virtualIDs: ids,
                                                         glasses: g, checkOutput: false) {
            let home = DisplayConfigurator.homeDisplay(excluding: g)
            if let origin = lastPlannedOrigins[home] {
                let position = Arrangement.savedOrigin(saved, home: origin, plannedHome: CGDisplayBounds(home).origin)
                DisplayConfigurator.arrange([g: position])
                return
            }
        }
        let actual = ids.map { "\($0)@\(CGDisplayBounds($0).origin)" }.joined(separator: " ")
        Log.info("macOS moved the glasses screens (\(actual)); putting them back")
        arrangedKey = nil
        arrangeAttempts = 0
        arrangeIfNeeded(glasses: glassesDisplayID)
    }

    /// When the display setup last changed (screens appeared/disappeared/moved).
    private var lastDisplayChange = Date()
    private var displaysStableFor: TimeInterval { Date().timeIntervalSince(lastDisplayChange) }

    private func startUITimer() {
        guard uiTimer == nil else { return }
        activeUntil = CACurrentMediaTime() + 1.0
        setTickRate(.active)
    }

    private func stopUITimer() {
        uiTimer?.invalidate()
        uiTimer = nil
        disarmWakeMonitor()
    }

    private func disarmWakeMonitor() {
        wakeMonitors.forEach(NSEvent.removeMonitor)
        wakeMonitors.removeAll()
    }

    /// Arms BOTH Global + Local pointer monitors whenever the compositor parks OR the main timer
    /// drops to `.idle`/`.paused`. Disarmed on the very first event so continuous mouse movement
    /// never causes an event-monitor storm.
    private func armWakeMonitors() {
        if wakeMonitors.isEmpty {
            let mask: NSEvent.EventTypeMask = [
                .mouseMoved, .leftMouseDown, .leftMouseDragged,
                .rightMouseDown, .rightMouseDragged,
                .otherMouseDown, .otherMouseDragged, .scrollWheel,
            ]
            let fire: () -> Void = { [weak self] in
                self?.compositor?.wake()   // synchronous wake on the render runloop
                DispatchQueue.main.async { self?.pointerWoke() }
            }
            NSApp.keyWindow?.acceptsMouseMovedEvents = true
            wakeMonitors = [
                NSEvent.addGlobalMonitorForEvents(matching: mask) { _ in fire() },
                NSEvent.addLocalMonitorForEvents(matching: mask) { fire(); return $0 },
            ].compactMap { $0 }
        }
        compositor?.wakeIfPointerMoved()   // closes any race gap between park and monitor install
    }

    private func pointerWoke() {
        disarmWakeMonitor()
        guard uiTimer != nil else { return }
        if tickRate == .idle || tickRate == .paused { wakeUI() } else { tick() }
    }

    private func setTickRate(_ r: TickRate) {
        guard r != tickRate || uiTimer == nil else { return }
        tickRate = r
        uiTimer?.invalidate()
        let t = Timer(timeInterval: r.interval, repeats: true) { [weak self] _ in self?.tick() }
        t.tolerance = r.tolerance
        RunLoop.main.add(t, forMode: .common)
        uiTimer = t
        if r == .idle || r == .paused {
            armWakeMonitors()
        } else if compositor?.isParked != true {
            disarmWakeMonitor()
        }
    }

    func wakeUI() {
        guard uiTimer != nil else { return }
        activeUntil = CACurrentMediaTime() + 1.0
        if tickRate == .idle || tickRate == .paused {
            setTickRate(.active)
            tick()
        }
    }

    private func desiredTickRate(now: Double, moving: Bool, running: Bool) -> TickRate {
        if calibration != nil || (moving && cursor.nearGuard) { return .fast }
        if moving || cursor.isDwelling || uiVisible { activeUntil = now + 1.0 }
        return now < activeUntil ? .active : (running && !glassesOff ? .idle : .paused)
    }

    private func hud(_ text: String) {
        guard settings.showHUD else { return }
        window?.hostView.showHUD(text)
    }

    // MARK: Main-thread tick (adaptive 60/30/5/1 Hz — cursor, 3-tier capture, zero-cost UI when hidden)

    private func resetOverview() {
        overviewMonitor.reset()
        workspaceFallbackSince = nil
        if overview != nil {
            overview = nil
            pushConfig()
        }
    }

    /// Follow the actual system UI, including trackpad, F3 and hot-corner entry.
    /// Do not activate another app or save the transient shrunken window positions.
    private func updateOverview(_ state: OverviewMonitor.State) {
        guard !preview, !glassesOff, glassesDisplayID != nil, calibration == nil,
              let compositor, compositor.isRunning else { resetOverview(); return }
        defer {
            if state.surfaces.isEmpty, restoreAfterOverview { restoreWindows() }
        }
        guard overview != nil || !state.surfaces.isEmpty else { return }
        let pointer = CGEvent(source: nil).flatMap { event in
            displaySlots.first { CGDisplayBounds($0.id).contains(event.location) }?.index
        }
        let now = CACurrentMediaTime()
        let next = SystemOverview.presentation(
            surfaces: state.surfaces, populated: state.populated, pointer: pointer,
            preferred: centerPanelIndex(), current: overview, panels: Set(layout.panels.map(\.index)),
            keepLayout: settings.keepMissionControlLayout && displaySlots.count == layout.panels.count,
            headLocked: settings.trackingMode == .headLocked, tracking: compositor.output.tracking,
            now: now, fallbackSince: &workspaceFallbackSince,
            dragging: NSEvent.pressedMouseButtons != 0 || PointerActivity.buttonsDown
        ) { index in
            guard let slot = displaySlots.first(where: { $0.index == index }) else { return false }
            return cursor.moveCursor(toScreen: slot.id, now: now)
        }
        guard next != overview else { return }
        overview = next
        pendingFocus = nil
        windows.invalidateFocus()
        cursor.holdGaze(until: now + 0.6)
        switch next {
        case .workspace:
            Log.info("Overview: Mission Control workspace (\(displaySlots.count) panels)")
        case .centered(let target):
            Log.info("Overview: \(target.kind) on screen \(target.index + 1)")
        case .waiting:
            break
        case nil:
            Log.info("Overview closed")
        }
        pushConfig()
        wakeUI()
    }

    private func tick() {
        guard let compositor else { return }
        let out = compositor.output
        let now = CACurrentMediaTime()
        if now - lastTickAt > 0.6 { watchdogArmedAt = now }
        lastTickAt = now
        lastGaze = out.gaze
        if !preview, glassesDisplayID != nil, !glassesOff, calibration == nil, compositor.isRunning {
            overviewMonitor.check(now: now, slots: displaySlots) { [weak self] in self?.updateOverview($0) }
        } else if overview != nil { resetOverview() }
        let screens = slotScreenList
        let cursorIndex = cursor.tick(now: now, screens: screens,
                                      gazeIndex: compositor.isRunning && !glassesOff && calibration == nil && overview == nil ? out.gaze : nil)
        if let cal = calibration {
            if glassesOff { cal.cancel() } else {
                let g = SIMD2(SpatialMath.degrees(out.viewYawPitch.x), SpatialMath.degrees(out.viewYawPitch.y))
                cal.tick(now: now, gaze: out.tracking ? g : nil, headPitch: g.y, aim: out.aim)
            }
        }
        compositor.setCursorScreen(cursorIndex)
        if compositor.isParked { armWakeMonitors() }

        let sinceMove = PointerActivity.secondsSinceLast()
        let sinceKey = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown)
        let mouseMoving = sinceMove < 0.5 || NSEvent.pressedMouseButtons != 0 || PointerActivity.buttonsDown
        setTickRate(desiredTickRate(now: now, moving: mouseMoving, running: compositor.isRunning))

        // Update non-published raw telemetry at 1 Hz; publish to SwiftUI ONLY while UI is visible.
        let statsDue = everyStats.due(now)
        if statsDue {
            let gpuMs = renderer?.lastGPUMs ?? 0
            let budget = power.budget
            let panelHz = out.sideBySide ? 60 : effectiveRenderFPS(for: window?.screen)
            rawEco = EcoStats(
                refreshHz: panelHz,
                presentedFPS: out.presentedFPS,
                idlePercent: out.idlePercent,
                captureCap: budget.gazedFPS,
                gpuMs: (gpuMs * 20).rounded() / 20,
                lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled,
                thermal: budget.look.label
            )
            let capturing = captures.filter { $0.status == .running }.count
            if capturing != capturingCount { capturingCount = capturing }
            updateTrackingHealth(tracking: out.tracking)
            if live.sideBySide != out.sideBySide { live.sideBySide = out.sideBySide }
        }
        if uiVisible {
            if everyLive.due(now) {
                if live.gazeScreen != out.gaze { live.gazeScreen = out.gaze }
                if live.cursorScreen != cursorIndex { live.cursorScreen = cursorIndex }
                if simd_length(out.viewYawPitch - live.viewYawPitch) > SpatialMath.radians(0.3) { live.viewYawPitch = out.viewYawPitch }
            }
            if statsDue {
                if abs(out.fps - live.renderFPS) > 0.5 { live.renderFPS = out.fps }
                let rate = hid.sampleRate
                if abs(rate - live.imuRate) > 5 { live.imuRate = rate }
                if abs(rawEco.gpuMs - live.gpuFrameMs) > 0.04 { live.gpuFrameMs = rawEco.gpuMs }
                if eco.stats != rawEco { eco.stats = rawEco }
            }
        }

        if everyMode.due(now), displaysStableFor > 2, !virtualDisplays.screens.isEmpty,
           virtualDisplays.screens.contains(where: { s in
               VirtualDisplayManager.pixelSize(of: s.id).map { Int($0.width) != Int(s.pixelSize.width) } ?? false
           }) {
            Log.info("A glasses screen isn't in its intended mode; setting it again")
            virtualDisplays.enforceModes()
        }

        // 3-tier gaze-aware ScreenCaptureKit rate (gazed / peripheral / off-screen) + macOS 26/27 watchdog.
        let checkSize = everySize.due(now)
        let checkHealth = everyHealth.due(now)
        // Every workspace panel shows a live Dock surface, including the Spaces bar.
        let throttle = effectiveCaptureThrottle && overview != .workspace
        let budget = power.budget
        for c in captures {
            if checkSize, let px = VirtualDisplayManager.pixelSize(of: c.displayID) {
                c.matchSize(CGSize(width: (px.width * captureScale).rounded(), height: (px.height * captureScale).rounded()))
            }
            if checkHealth { c.checkHealth(now: now) }
            let isGazed = overview?.centeredTarget?.index == c.index || !out.tracking || out.gaze == c.index || cursorIndex == c.index || !throttle
            if isGazed { lastGazedAt[c.index] = now; lastNearView[c.index] = now }
            else if out.nearView.contains(c.index) { lastNearView[c.index] = now }

            let desiredFPS: Int
            if !throttle || now - (lastGazedAt[c.index] ?? 0) < 0.6 {
                desiredFPS = budget.gazedFPS
            } else if now - (lastNearView[c.index] ?? 0) < 0.8 {
                desiredFPS = budget.peripheralFPS
            } else {
                desiredFPS = budget.offscreenFPS
            }
            c.setTargetFPS(desiredFPS)
        }

        // Keyboard focus follows your eyes, once settled (0.5 s) and not mid-typing (1 s).
        if let pf = pendingFocus {
            if overview != nil || cursorIndex != pf.screen || !settings.keyboardFollowsGaze {
                pendingFocus = nil
            } else if now - pf.since >= 0.5, sinceKey >= 1.0 {
                windows.focus(screen: pf.screen, displayID: pf.display)
                pendingFocus = nil
            }
        }

        // Live 120 Hz cursor visibility (click/drag/scroll/warp aware) + OS cursor failsafe mode.
        let sysCursor = settings.useSystemCursor
        let visible = !sysCursor && (overview != nil || CursorPolicy.isVisible(lastWarp: cursor.lastWarpAt, now: now))
        if visible != cursorVisible { cursorVisible = visible }
        compositor.setCursorMode(system: sysCursor, visible: visible)
        updateCursorImage(now: now, moved: mouseMoving)

        // Watchdog: recover if renderer stops updating while visible.
        if glassesOff || !compositor.isRunning || window?.isVisible != true { watchdogArmedAt = now }
        if !glassesOff, let w = window, w.isVisible, compositor.isRunning, out.lastFrameAt > 0,
           let gid = glassesDisplayID, CGDisplayIsAsleep(gid) == 0,
           now - max(out.lastFrameAt, watchdogArmedAt) > 1.5, now - lastStallRecovery > 10 {
            lastStallRecovery = now
            Log.error(String(format: "Renderer stalled (no frame for %.1f s): sampling threads, then restarting it",
                             now - max(out.lastFrameAt, watchdogArmedAt)))
            let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/XRealDesk")
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let f = DateFormatter(); f.dateFormat = "yyyyMMdd-HHmmss"
            let sample = Process()
            sample.executableURL = URL(fileURLWithPath: "/usr/bin/sample")
            sample.arguments = ["\(getpid())", "1", "-mayDie", "-file", dir.appendingPathComponent("stall-\(f.string(from: Date())).txt").path]
            try? sample.run()
            let old = ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [])
                .filter { $0.hasPrefix("stall-") }.sorted().dropLast(3)
            old.forEach { try? FileManager.default.removeItem(at: dir.appendingPathComponent($0)) }
            let stalledAt = out.lastFrameAt
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self, weak compositor] in
                guard let self, let compositor, self.compositor === compositor,
                      compositor.isRunning, !self.glassesOff, self.window?.isVisible == true,
                      compositor.output.lastFrameAt == stalledAt,
                      CACurrentMediaTime() - self.watchdogArmedAt > 1.5 else { return }
                self.recreateRenderer()
            }
            return
        }
        if overview?.kind != .missionControl, out.needsResync, !glassesOff, let w = window, w.isVisible, now - lastResync > 3 {
            lastResync = now
            compositor.clearResyncRequest()
            compositor.stop()
            compositor.start(fps: effectiveRenderFPS(for: w.screen))
        }

        if everyFPS.due(now), !glassesOff, let w = window, w.isVisible {
            let target = effectiveRenderFPS(for: w.screen)
            // Ignore low fps when Adaptive Idle-Save is intentionally pausing frames.
            if overview?.kind != .missionControl, target > 0, out.fps > 0,
               out.idlePercent < 50, out.fps < Double(target) * 0.85 {
                slowSeconds += 1
                if slowSeconds >= 10, now - lastResync > 60 {
                    lastResync = now
                    Log.info(String(format: "Rendering at %.0f fps (target %d Hz); re-syncing", out.fps, target))
                    slowSeconds = 0
                    compositor.stop()
                    compositor.start(fps: target)
                }
            } else {
                slowSeconds = 0
            }
        }

        if everyArrange.due(now) { checkArrangement() }

        tickCount += 1
        let screensUp = !displaySlots.isEmpty && glassesDisplayID != nil || preview
        let typing = sinceKey < 1.5
        if screensUp, overview == nil, everyWindowCheck.due(now), !typing {
            let front = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
            let since = now - lastWindowLook
            let changed = front != lastFrontPID
                || CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .leftMouseUp) < since
            if changed || since > 60 {
                lastWindowLook = now
                lastFrontPID = front
                // Track keyboard focus across ALL slots (Mac + virtual), but snapshot/remember
                // window positions ONLY for virtual displays so Mac windows are never touched.
                let windowsChanged = windows.noteFocus(screens: screens)
                if settings.windowMemory, !virtualDisplays.screens.isEmpty,
                   windowsChanged || since > 60 || needsWindowSnapshot,
                   lastRestoreAt.map({ Date().timeIntervalSince($0) > 30 }) ?? true {
                    needsWindowSnapshot = false
                    windows.snapshot(screens: virtualScreenList, displaysStableFor: displaysStableFor)
                }
            }
        }
        if screensUp, settings.windowMemory, !virtualDisplays.screens.isEmpty, everySave.due(now) { windows.save() }
        if everyTrust.due(now) {
            let trusted = WindowKeeper.isTrusted
            if trusted != accessibilityGranted {
                refreshAccessibility()
            }
        }
    }

    private func updateTrackingHealth(tracking: Bool) {
        if tracking != trackingHealthy { trackingHealthy = tracking }
        guard settings.trackingMode != .headLocked, !preview else { return }
        if !tracking && !trackingLostShown && glassesDisplayID != nil {
            trackingLostShown = true
            window?.hostView.showHUD("Head tracking unavailable\nReconnecting to the glasses…", seconds: 0)
        } else if tracking && trackingLostShown {
            trackingLostShown = false
            window?.hostView.hideHUD()
        }
    }

    /// Snapshot of everything the render thread needs from settings (with PowerGovernor applied).
    private func compositorConfig() -> Compositor.Config {
        let thermal = power.budget.look
        let effectiveSupersample = min(Float(settings.renderScale), thermal.supersampleCap)
        let effectiveSubpixel = thermal.allowSubpixel ? settings.subpixel : 0
        let effectiveSharpen = min(Float(settings.sharpen), thermal.sharpenCap)
        let useEcoShader = settings.ecoShader || thermal.forceEcoShader
        var c = Compositor.Config()
        c.layout = layout
        if overview == .workspace {
            c.overviewKind = .missionControl
        } else if let target = overview?.centeredTarget, let slot = displaySlots.first(where: { $0.index == target.index }) {
            c.overviewLayout = SystemOverview.layout(index: slot.index, size: slot.pointSize,
                                                      calibration: hid.calibration)
            if c.overviewLayout != nil { c.overviewKind = target.kind }
        }
        c.style = Renderer.Style(sharpen: effectiveSharpen, cornerRadius: Float(settings.cornerRadius),
                                 supersample: effectiveSupersample, lensCorrection: settings.lensCorrection,
                                 sharpDownsample: sharpDownsample, subpixel: effectiveSubpixel,
                                 subpixelStrength: Float(settings.subpixelStrength), white: settings.whitePoint,
                                 scanDirection: Float(settings.scanOut), direct: directRender,
                                 ecoShader: useEcoShader)
        c.mode = settings.trackingMode
        c.predictionSeconds = settings.predictionMs / 1000
        c.stabilityRadians = SpatialMath.radians(Float(settings.stabilityDegrees))
        c.focusDim = Float(settings.focusDim)
        c.brightness = Float(settings.brightness)
        c.highlightCursor = settings.highlightCursorScreen
        c.followLag = Float(settings.followLag)
        c.flickSensitivity = Float(settings.flickSensitivity)
        c.smartFlick = settings.smartFlick
        c.rollRadians = SpatialMath.radians(Float(settings.rollDegrees))
        c.flat3D = !stereoDepth
        c.neckModel = settings.neckModel
        c.adaptiveIdleSave = settings.adaptiveIdleSave
        c.lateStart = lateStart
        c.scanScale = scanScale
        c.presentDelay = presentDelay
        c.handoffOffset = handoffOffset
        c.followPresentation = followPresentation
        c.preview = preview
        return c
    }

    private func pushConfig() { compositor?.update(compositorConfig()) }

    private func pushCaptures() {
        compositor?.setScreens(slotScreenList)
        compositor?.setCaptures(Dictionary(captures.map { ($0.index, $0) }, uniquingKeysWith: { _, b in b }))
    }

    private func forgetTextures(_ index: Int?) {
        if let compositor, compositor.isRunning {
            compositor.send(.forgetTextures(index))
        } else if let index {
            renderer?.forget(index: index)
        } else {
            renderer?.forgetAll()
        }
    }

    // MARK: Status text

    var statusSummary: String {
        switch glassesState {
        case .searching: return preview ? "Preview mode" : "Plug in your XREAL glasses"
        case .connecting(let n): return "Connecting to \(n)…"
        case .failed(let msg): return msg
        case .tracking(let n):
            if glassesDisplayName == nil && !preview { return "\(n): waiting for the display (USB-C video)" }
            return "\(n) · showing \(activeScreenCount) screen\(activeScreenCount == 1 ? "" : "s")"
        }
    }
}

import AppKit
import Metal
import QuartzCore
import XRCore
import os

// Keep deliberately injected timeout errors out of the installed app’s logs.
enum Log {
    static var diagnostics = false
    static func info(_ message: String) {}
    static func error(_ message: String) { print("Test renderer", message) }
}

// Exercise the production renderer with a changing synthetic scene. No screen
// recording, live HID feed, or changes to macOS preferences are required.
final class MeteredLayer: CAMetalLayer {
    let shown = OSAllocatedUnfairLock(initialState: 0)
    let deny = OSAllocatedUnfairLock(initialState: 0)
    let missed = OSAllocatedUnfairLock(initialState: 0)
    let simulatedWait = OSAllocatedUnfairLock(initialState: 0.0)
    let earliestRequest = OSAllocatedUnfairLock(initialState: 0.0)
    let waiting = DispatchSemaphore(value: 0)

    override func nextDrawable() -> CAMetalDrawable? {
        precondition(CACurrentMediaTime() >= earliestRequest.withLock { $0 }, "Drew during the Dock transition")
        let delay = simulatedWait.withLock { $0 }
        if delay > 0 {
            // Simulate the bounded wait for a drawable while the host stops.
            waiting.signal()
            Thread.sleep(forTimeInterval: delay)
            return nil
        }
        if deny.withLock({ remaining in
            guard remaining > 0 else { return false }
            remaining -= 1
            return true
        }) {
            missed.withLock { $0 += 1 }
            return nil
        }
        let result = super.nextDrawable()
        result?.addPresentedHandler { [weak self] d in
            if d.presentedTime > 0 { self?.shown.withLock { $0 += 1 } }
        }
        return result
    }
}

final class TestSurface: NSView {
    let metal = MeteredLayer()
    override func makeBackingLayer() -> CALayer { metal }
}

final class SyntheticTracking: CompositorTracking {
    let calibration = GlassesHIDService(cacheDirectory: nil).calibration
    let sampleRate = 120.0
    let yaw = OSAllocatedUnfairLock(initialState: Float.zero)
    var pose: GlassesHIDService.Pose? {
        // Start off axis so the test detects replacing the desktop anchor with identity.
        let heading = SpatialMath.radians(11) + yaw.withLock { $0 }
        return .init(orientation: SpatialMath.rotationY(heading), angularVelocity: .zero,
                     hostTime: CACurrentMediaTime(), isStill: true, warmedUp: true)
    }
}

// Check the inclusive view limit and strict gyro / recent-motion limits before opening a window.
do {
    var c = Compositor.Config()
    c.mode = .smart
    c.style.ecoShader = true
    func reuse(_ delta: Float = 0.008, fps: Float = 120, speed: Float = 0, recent: Float = 0) -> Bool {
        Compositor.canReuseStillView(c, fps: fps, deltaDegrees: delta, speed: speed, recentRotation: recent)
    }
    let speed = SpatialMath.radians(0.3), recent = SpatialMath.radians(0.003)
    precondition(reuse(speed: speed.nextDown, recent: recent.nextDown))
    precondition(!reuse(Float(0.008).nextUp) && !reuse(speed: speed) && !reuse(recent: recent))
    precondition(!reuse(fps: 60))
    c.overviewLayout = ScreenLayout()
    precondition(!reuse())
    c.overviewLayout = nil
    c.overviewKind = .missionControl
    precondition(c.workspaceOverview && !reuse())
    c.overviewKind = nil
    precondition(reuse())
    c.adaptiveIdleSave = false
    precondition(!reuse())
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
guard let device = MTLCreateSystemDefaultDevice() else { fatalError("This test needs a Mac with Metal") }
let rect = NSRect(x: 40, y: 40, width: 96, height: 54)
let win = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
let view = TestSurface(frame: NSRect(origin: .zero, size: rect.size))
view.wantsLayer = true
let layer = view.metal
layer.pixelFormat = .bgra8Unorm_srgb
layer.framebufferOnly = true
layer.maximumDrawableCount = 3
layer.allowsNextDrawableTimeout = true
layer.displaySyncEnabled = true
layer.presentsWithTransaction = false
layer.device = device
win.contentView = view
win.level = .floating
win.ignoresMouseEvents = true
win.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
win.hasShadow = false
win.isOpaque = true
win.backgroundColor = .black
win.orderFrontRegardless()
layer.drawableSize = rect.size

let renderer = Renderer(device: device, pixelFormat: .bgra8Unorm_srgb)!
let hid = SyntheticTracking()
let manual = MeteredLayer()
let compositor = Compositor(renderer: renderer, layer: layer, hid: hid) { manual }
var config = Compositor.Config()
config.style.direct = true
config.adaptiveIdleSave = true
config.smartFlick = true

func switchTo(_ kind: SystemOverview?, screen: Int, panels: Int = 1, mode: TrackingMode = .headLocked) {
    let workspace = kind == .missionControl && panels > 1
    let turning = workspace && config.workspaceOverview && config.layout.panels.count == panels && config.mode == mode
    if kind == .missionControl && config.overviewKind != .missionControl {
        manual.earliestRequest.withLock { $0 = CACurrentMediaTime() + 0.35 }
    }
    config.layout = ScreenLayout(count: panels, rows: 1, widthDegrees: 20, aspect: 1.6,
                                 gapDegrees: 2, curve: panels > 1 ? 0.7 : 0)
    config.style.ecoShader = panels == 3
    config.mode = mode
    hid.yaw.withLock { $0 = panels > 1 ? config.layout.panels[screen].yaw : 0 }
    config.overviewKind = kind
    config.overviewLayout = workspace ? nil : kind.flatMap { _ in
        SystemOverview.layout(index: screen, size: CGSize(width: 1440, height: 900), calibration: hid.calibration)
    }
    // Crossing between panels must work on pose input alone, with no config push.
    if !turning { compositor.update(config) }
    precondition(kind == .missionControl ? manual.superlayer === layer : manual.superlayer == nil)
}

func stopDuringWait() -> Bool {
    for _ in 0..<20 {
        switchTo(.missionControl, screen: 1)
        switchTo(nil, screen: 0)
    }
    manual.simulatedWait.withLock { $0 = 1 }
    switchTo(.missionControl, screen: 1)
    let didEnter = manual.waiting.wait(timeout: .now() + 1) == .success
    let before = CACurrentMediaTime()
    let ok = compositor.stop()
    let elapsed = CACurrentMediaTime() - before
    print("Stop while waiting for a drawable", didEnter, ok, Int(elapsed * 1000), "ms")
    guard didEnter && ok && elapsed < 2 else { return false }

    // Also exercise a late exit beyond the normal timeout. The old loop must
    // acknowledge shutdown before that renderer can be reused.
    manual.simulatedWait.withLock { $0 = 2.2 }
    switchTo(.missionControl, screen: 0)
    compositor.start(fps: 60)
    guard manual.waiting.wait(timeout: .now() + 1) == .success else { return false }
    let timedOut = !compositor.stop()
    manual.simulatedWait.withLock { $0 = 0 }
    manual.shown.withLock { $0 = 0 }
    switchTo(.missionControl, screen: 1)
    compositor.start(fps: 50)
    compositor.start(fps: 60)
    return timedOut
}

let phases: [(seconds: Double, kind: SystemOverview?, screen: Int, panels: Int, mode: TrackingMode)] = [
    (1.6, nil, 0, 1, .headLocked), (4.5, .missionControl, 1, 1, .headLocked),
    (3.5, .missionControl, 0, 1, .headLocked), (1.7, nil, 0, 1, .headLocked),
    (1.7, .launchpad, 1, 1, .headLocked), (1.7, .missionControl, 1, 1, .headLocked),
    (1.7, nil, 0, 1, .headLocked),
    // Follow must not pull the workspace back to screen 0 when looking right.
    (1.5, .missionControl, 0, 2, .smoothFollow), (1.5, .missionControl, 1, 2, .smoothFollow),
    (1.5, nil, 1, 2, .anchored),
    // Look across three screens, change presentation in place, then close on the right.
    (1.5, .missionControl, 0, 3, .smart), (1.5, .missionControl, 1, 3, .smart),
    (1.5, .missionControl, 2, 3, .smart), (1.5, .missionControl, 1, 1, .headLocked),
    (1.5, .missionControl, 2, 3, .smart), (1.5, nil, 2, 3, .smart)
]
var phase = 0
var entered = CACurrentMediaTime()
var failed = false
var samples = 0
var maxAge = 0.0
var minYaw = Float.infinity, maxYaw = -Float.infinity
switchTo(nil, screen: 0)
compositor.start(fps: 60)
let ticker = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { ticker in
    let now = CACurrentMediaTime()
    let current = phases[phase]
    let output = compositor.output
    if config.workspaceOverview {
        // Only a real change in the view can trigger new presentations here.
        let sway = SpatialMath.radians(2) * Float(sin((now - entered) * 4 * .pi))
        hid.yaw.withLock { $0 = config.layout.panels[current.screen].yaw + sway }
    } else {
        compositor.setOverlay([], hideScreens: false)
    }
    if now - entered > 0.45 {
        samples += 1
        maxAge = max(maxAge, now - output.lastFrameAt)
        if output.gaze != current.screen || output.needsResync { failed = true }
        if current.panels > 1 {
            let center = config.layout.panels[current.screen].yaw
            minYaw = min(minYaw, output.viewYawPitch.x)
            maxYaw = max(maxYaw, output.viewYawPitch.x)
            if !output.tracking || output.gazeIndex != current.screen || compositor.isParked ||
                abs(output.viewYawPitch.x - center) > SpatialMath.radians(2.1) ||
                abs(output.gazeUV.x - 0.5) > 0.13 || abs(output.gazeUV.y - 0.5) > 0.01 ||
                !config.layout.panels.allSatisfy({ output.nearView.contains($0.index) }) { failed = true }
        } else if current.kind != nil, output.gazeIndex != nil || output.viewYawPitch != .zero {
            failed = true
        }
    }
    guard now - entered >= current.seconds else { return }
    let count = manual.shown.withLock { value in
        defer { value = 0 }
        return value
    }
    print("Phase", phase, "samples", samples, "manual presentations", count,
          "max age", Int(maxAge * 1000), "ms", "render FPS", Int(output.fps.rounded()))
    if samples < 10 || maxAge > 0.45 || output.presentedFPS <= 0 { failed = true }
    if current.kind == .missionControl && count < 10 { failed = true }
    if config.workspaceOverview {
        let sweep = SpatialMath.degrees(maxYaw - minYaw)
        print("Workspace panels", current.panels, "gaze", output.gazeIndex ?? -1, "yaw sweep", sweep, "degrees")
        if sweep < 3 { failed = true }
    }
    phase += 1
    if phase == phases.count {
        if manual.missed.withLock({ $0 }) != 6 { failed = true }
        ticker.invalidate()
        if !stopDuringWait() { failed = true }
        let resumedAt = CACurrentMediaTime()
        // Feed the same changing scene after restarting. A static frame may be
        // coalesced by WindowServer and is not proof of sustained presentation.
        let changes = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { _ in
            compositor.setOverlay([], hideScreens: false)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
            changes.invalidate()
            let resumed = compositor.output
            let presented = manual.shown.withLock { $0 }
            let age = CACurrentMediaTime() - resumed.lastFrameAt
            if resumed.lastFrameAt <= resumedAt || age > 0.45 || resumed.gaze != 1 || presented < 10 { failed = true }
            print("Post-timeout presentations", presented, "age", Int(age * 1000), "ms", "screen", resumed.gaze ?? -1)
            if !compositor.stop() { failed = true }
            print(failed ? "FAIL" : "PASS", "overview transitions and display-link recovery")
            exit(failed ? 1 : 0)
        }
        return
    }
    entered = now
    samples = 0
    maxAge = 0
    minYaw = .infinity
    maxYaw = -.infinity
    if phase == 2 { manual.deny.withLock { $0 = 6 } }
    let next = phases[phase]
    switchTo(next.kind, screen: next.screen, panels: next.panels, mode: next.mode)
}
app.run()

import AppKit
import CoreMedia
import CoreVideo
import IOSurface
import Metal
import os
import ScreenCaptureKit

/// Streams one display into Metal textures with ScreenCaptureKit (IOSurface-backed, zero-copy).
/// Supports decoupled 3-tier gaze-aware capture FPS (focused / peripheral / off-screen),
/// direct IOSurface->MTLTexture caching (avoiding per-frame ObjC dictionary bridging & double views),
/// and a macOS 26/27 silent-wedge watchdog.
final class DisplayCapture: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {

    final class Frame: @unchecked Sendable {
        /// Gamma-encoded BGRA8 view used directly by `directFragment` and `directEcoFragment`.
        let gammaTexture: MTLTexture
        let width: Int
        let height: Int
        /// sRGB view created lazily only when two-pass / mipmap / snapshot paths need it.
        private(set) lazy var texture: MTLTexture =
            gammaTexture.makeTextureView(pixelFormat: .bgra8Unorm_srgb) ?? gammaTexture
        let seq: UInt64
        /// When the frame reached us (CACurrentMediaTime).
        let arrival: CFTimeInterval
        /// Eco built-in Retina capture: skip mipmap blits in Renderer to preserve M1 GPU budget.
        let skipPanelMips: Bool
        /// True when ScreenCaptureKit baked the OS cursor into this frame (suppress Metal overlay).
        let showsCursor: Bool
        // Keep the CoreVideo pixel buffer alive until GPU reads finish.
        private let pixelBuffer: CVPixelBuffer

        init(gammaTexture: MTLTexture, width: Int, height: Int, pixelBuffer: CVPixelBuffer,
             seq: UInt64, arrival: CFTimeInterval, skipPanelMips: Bool = false, showsCursor: Bool = false) {
            self.gammaTexture = gammaTexture
            self.width = width
            self.height = height
            self.pixelBuffer = pixelBuffer
            self.seq = seq
            self.arrival = arrival
            self.skipPanelMips = skipPanelMips
            self.showsCursor = showsCursor
        }
    }

    enum Status: Equatable { case starting, running, failed(String), stopped }

    let displayID: CGDirectDisplayID
    let index: Int
    let ecoBuiltIn: Bool
    private let maxRefreshRate: Int
    private let queueDepth: Int
    private let device: MTLDevice
    private let queue: DispatchQueue
    /// Direct IOSurfaceID → MTLTexture cache (capture queue only). Eliminates CVMetalTextureCache
    /// churn and double sRGB/gamma view allocation on every frame.
    private struct TextureEntry {
        let id: IOSurfaceID
        let texture: MTLTexture
        var lastWindow: UInt64
    }
    private var texCache: [TextureEntry] = []
    private var sampleSource: ObjectIdentifier?
    private var cachedSize = (0, 0)
    private let frameLock = OSAllocatedUnfairLock<Frame?>(initialState: nil)
    private var seq: UInt64 = 0   // sample-handler queue only

    /// Optional callback fired when a new frame arrives (for waking a paused compositor).
    var onFrameArrived: (@Sendable () -> Void)?

    private static let machToSec: Double = {
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        return Double(tb.numer) / Double(tb.denom) / 1e9
    }()
    nonisolated(unsafe) private static let statusKey = SCStreamFrameInfo.status.rawValue as CFString
    nonisolated(unsafe) private static let timeKey = SCStreamFrameInfo.displayTime.rawValue as CFString

    private static func cfInt64(_ dict: CFDictionary, _ key: CFString) -> Int64? {
        guard let ptr = CFDictionaryGetValue(dict, Unmanaged.passUnretained(key).toOpaque()) else { return nil }
        var val: Int64 = 0
        return CFNumberGetValue(Unmanaged<CFNumber>.fromOpaque(ptr).takeUnretainedValue(), .sInt64Type, &val) ? val : nil
    }

    private struct Control {
        var status: Status = .starting
        var stream: SCStream?
        // Set before startCapture() so the first callback can publish before stream is installed.
        var expectedSource: ObjectIdentifier?
        var wantRunning = false
        var generation = 0
        /// Armed only after SCK's initial display lookup retries run out.
        var retryDisplayAt: CFTimeInterval?
        var restartCount = 0
        var width = 0
        var height = 0
        var targetFPS: Int
        var showsCursor = false
        var excludedWindows: Set<CGWindowID> = []
        var appliedWindows: Set<CGWindowID> = []
        var filterSyncing = false
        /// macOS 26/27 ScreenCaptureKit silent-wedge watchdog timestamps.
        var startedAt: CFTimeInterval = 0
        var lastFrameAt: CFTimeInterval = 0
        var framesSinceStart: UInt64 = 0
        var lastWatchdogRestartAt: CFTimeInterval = 0
    }
    private let control: OSAllocatedUnfairLock<Control>

    private func isCurrent(_ generation: Int) -> Bool {
        control.withLock { $0.wantRunning && $0.generation == generation }
    }

    var latestFrame: Frame? { frameLock.withLock { $0 } }

    struct Stats { var frames = 0; var latencySum = 0.0; var latencyMax = 0.0; var gapMax = 0.0 }
    private let statsLock = OSAllocatedUnfairLock(initialState: Stats())
    private var lastArrival: CFTimeInterval = 0   // sample-handler queue only
    func takeStats() -> Stats { statsLock.withLock { s in defer { s = Stats() }; return s } }
    var status: Status { control.withLock { $0.status } }
    var currentTargetFPS: Int { control.withLock { $0.targetFPS } }

    init(displayID: CGDirectDisplayID, index: Int, device: MTLDevice, refreshRate: Int,
         queueDepth: Int = 3, limitBuiltIn: Bool = false, showsCursor: Bool = false) {
        self.displayID = displayID
        self.index = index
        let eco = limitBuiltIn && CGDisplayIsBuiltin(displayID) != 0
        self.ecoBuiltIn = eco
        let fps = max(30, eco ? min(60, refreshRate) : refreshRate)
        self.maxRefreshRate = fps
        // Apple ScreenCaptureKit requires >= 3 to avoid pool starvation when latestFrame is held by GPU.
        self.queueDepth = min(max(queueDepth, 3), 6)
        self.device = device
        self.queue = DispatchQueue(label: "XRealDesk.capture.\(index)", qos: .userInitiated,
                                   autoreleaseFrequency: .workItem)
        self.control = OSAllocatedUnfairLock(initialState: Control(targetFPS: fps, showsCursor: showsCursor))
        super.init()
    }

    func start() {
        let gen = control.withLock { c -> Int in
            c.wantRunning = true
            c.generation += 1
            c.retryDisplayAt = nil
            c.restartCount = 0
            c.startedAt = CACurrentMediaTime()
            c.framesSinceStart = 0
            return c.generation
        }
        Task { await self.startStream(generation: gen, attempt: 0) }
    }

    /// Backwards-compatible active toggle (delegates to `setTargetFPS`).
    func setActive(_ on: Bool) {
        setTargetFPS(on ? maxRefreshRate : 3)
    }

    /// Dynamically adjusts this screen's capture ceiling (e.g. 60 Hz gazed / 15 Hz peripheral / 2 Hz off-screen).
    func setTargetFPS(_ fps: Int) {
        let clamped = min(max(fps, 1), maxRefreshRate)
        reconfigure { c in
            guard c.targetFPS != clamped else { return false }
            c.targetFPS = clamped
            return true
        }
    }

    /// Dynamically toggles macOS system cursor baking (failsafe mode) without recreating the stream.
    func setShowsCursor(_ on: Bool) {
        reconfigure { c in
            guard c.showsCursor != on else { return false }
            c.showsCursor = on
            return true
        }
    }

    /// Excludes specified window IDs (e.g. XRealDesk's own preview window) to prevent hall-of-mirrors.
    /// Safe to call before `start()` or while running; retries briefly until the window appears in SCK.
    func setExcludedWindows(_ ids: Set<CGWindowID>) {
        control.withLock { $0.excludedWindows = ids }
        kickFilterSync()
    }

    private static func makeFilter(_ display: SCDisplay, _ content: SCShareableContent,
                                   _ ids: Set<CGWindowID>) -> (SCContentFilter, Set<CGWindowID>) {
        let hits = ids.isEmpty ? [] : content.windows.filter { ids.contains($0.windowID) }
        return (SCContentFilter(display: display, excludingWindows: hits), Set(hits.map(\.windowID)))
    }

    private func kickFilterSync() {
        let go = control.withLock { c -> Bool in
            guard c.stream != nil, !c.filterSyncing, c.excludedWindows != c.appliedWindows else { return false }
            c.filterSyncing = true
            return true
        }
        if go { Task { await self.syncFilter() } }
    }

    private func syncFilter() async {
        var attempts = 0
        while attempts < 20 {
            let job = control.withLock { c -> (SCStream, Set<CGWindowID>)? in
                guard c.wantRunning, let s = c.stream, c.excludedWindows != c.appliedWindows else {
                    c.filterSyncing = false
                    return nil
                }
                return (s, c.excludedWindows)
            }
            guard let (s, ids) = job else { return }
            attempts += 1
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
                if let d = content.displays.first(where: { $0.displayID == displayID }) {
                    let (filter, got) = Self.makeFilter(d, content, ids)
                    // Apply whenever empty or every requested window resolved (or partial hits changed).
                    if got == ids || !got.isEmpty {
                        try await s.updateContentFilter(filter)
                        control.withLock { if $0.stream === s { $0.appliedWindows = got } }
                    }
                    if got == ids {
                        // Reset attempts if a newer exclusion set arrived while we awaited.
                        attempts = 0
                        continue
                    }
                }
            } catch {
                Log.error("Screen \(index + 1): filter update failed: \(error.localizedDescription)")
            }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        let needMore = control.withLock { c -> Bool in
            c.filterSyncing = false
            return c.wantRunning && c.stream != nil && c.excludedWindows != c.appliedWindows
        }
        if needMore { Log.info("Screen \(index + 1): exclusion filter deferred until next health tick") }
    }

    /// Caps built-in Mac Retina capture to 1440px longest edge in Eco mode (-68% DRAM bandwidth)
    /// without altering the physical display's mode or resolution.
    private func captureSize(_ size: CGSize) -> (Int, Int) {
        let w = Int(size.width), h = Int(size.height)
        let longest = max(w, h)
        guard ecoBuiltIn, min(w, h) > 0, longest > 1440 else { return (w, h) }
        let sw = max(2, ((w * 1440 + longest / 2) / longest) & ~1)
        let sh = max(2, ((h * 1440 + longest / 2) / longest) & ~1)
        return (sw, sh)
    }

    /// Keeps capture at the display's intended capture pixel size.
    func matchSize(_ pixels: CGSize) {
        let (w, h) = captureSize(pixels)
        guard w > 0, h > 0 else { return }
        reconfigure { c in
            guard c.width > 0, c.width != w || c.height != h else { return false }
            c.width = w; c.height = h
            return true
        }
    }

    private func reconfigure(_ mutate: (inout Control) -> Bool) {
        let job = control.withLock { c -> (SCStream, SCStreamConfiguration)? in
            guard mutate(&c), let s = c.stream, c.width > 0, c.height > 0 else { return nil }
            return (s, makeConfig(width: c.width, height: c.height, fps: c.targetFPS, showsCursor: c.showsCursor))
        }
        guard let (stream, cfg) = job else { return }
        stream.updateConfiguration(cfg) { [index] error in
            if let error { Log.error("Screen \(index + 1): reconfigure failed: \(error.localizedDescription)") }
        }
    }

    private func makeConfig(width: Int, height: Int, fps: Int, showsCursor: Bool) -> SCStreamConfiguration {
        let cfg = SCStreamConfiguration()
        cfg.width = width
        cfg.height = height
        cfg.queueDepth = queueDepth
        // Subtract 2 ms headroom at >= 30 fps so vsync jitter never causes 60 fps to drop to 40 fps.
        let interval = fps >= 30 ? max(0.004, 1.0 / Double(fps) - 0.002) : 1.0 / Double(fps)
        cfg.minimumFrameInterval = CMTime(seconds: interval, preferredTimescale: 1_000_000)
        cfg.pixelFormat = kCVPixelFormatType_32BGRA
        cfg.colorSpaceName = CGColorSpace.sRGB
        cfg.showsCursor = showsCursor   // false: 120 Hz Metal overlay / true: OS cursor failsafe
        cfg.capturesAudio = false
        cfg.scalesToFit = ecoBuiltIn
        return cfg
    }

    /// macOS 26/27 ScreenCaptureKit watchdog: detects silent WindowServer detach (0 frames after 4 s)
    /// and retries any pending window-exclusion filter sync or missing display.
    @discardableResult
    func checkHealth(now: CFTimeInterval = CACurrentMediaTime()) -> Bool {
        kickFilterSync()
        enum Recovery { case probeDisplay(Int), restart }
        let recovery = control.withLock { c -> Recovery? in
            guard c.wantRunning else { return nil }
            guard c.stream != nil else {
                guard let deadline = c.retryDisplayAt, now >= deadline else { return nil }
                c.retryDisplayAt = nil  // No second probe while the lookup is in flight.
                return .probeDisplay(c.generation)
            }
            guard now - c.lastWatchdogRestartAt > 8.0 else { return nil }
            if c.framesSinceStart == 0, c.startedAt > 0, now - c.startedAt > 4.0 {
                c.lastWatchdogRestartAt = now
                return .restart
            }
            return nil
        }
        switch recovery {
        case nil: return true
        case .probeDisplay(let gen):
            Task { await self.startStream(generation: gen, attempt: 0, probe: true) }
        case .restart:
            Log.info("Screen \(index + 1): SCStream wedged with 0 frames (macOS 26/27 virtual display detach); rebuilding capture")
            restartStream()
        }
        return false
    }

    func restartStream() {
        let (oldStream, gen) = control.withLock { c -> (SCStream?, Int?) in
            guard c.wantRunning else { return (nil, nil) }
            let old = c.stream
            c.stream = nil
            switchSampleSource(to: nil, control: &c)
            c.generation += 1
            c.retryDisplayAt = nil
            c.startedAt = CACurrentMediaTime()
            c.framesSinceStart = 0
            return (old, c.generation)
        }
        guard let gen else { return }
        Task {
            try? await oldStream?.stopCapture()
            await self.startStream(generation: gen, attempt: 0)
        }
    }

    func stop() {
        let s = control.withLock { c -> SCStream? in
            c.wantRunning = false
            c.generation += 1
            c.retryDisplayAt = nil
            c.status = .stopped
            switchSampleSource(to: nil, control: &c)
            defer { c.stream = nil }
            return c.stream
        }
        frameLock.withLock { $0 = nil }
        Task { try? await s?.stopCapture() }
    }

    private func startStream(generation gen: Int, attempt: Int, probe: Bool = false) async {
        guard control.withLock({ c in
            guard c.wantRunning, c.generation == gen else { return false }
            if !probe { c.status = .starting }
            return true
        }) else { return }
        if probe {
            guard CGDisplayIsOnline(displayID) != 0, CGDisplayIsActive(displayID) != 0,
                  CGDisplayIsAsleep(displayID) == 0, CGPreflightScreenCaptureAccess() else {
                waitForDisplay(generation: gen, report: false)
                return
            }
            guard isCurrent(gen) else { return }
        }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            guard isCurrent(gen) else { return }
            guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
                if !probe, attempt < 40 {
                    try? await Task.sleep(nanoseconds: 250_000_000)
                    await startStream(generation: gen, attempt: attempt + 1)
                } else {
                    waitForDisplay(generation: gen, report: !probe)
                }
                return
            }
            let pixel = VirtualDisplayManager.pixelSize(of: displayID) ?? CGSize(width: display.width, height: display.height)
            let (w, h) = captureSize(pixel)
            let (initialFPS, initialCursor, initialExcluded) = control.withLock {
                ($0.targetFPS, $0.showsCursor, $0.excludedWindows)
            }
            let cfg = makeConfig(width: w, height: h, fps: initialFPS, showsCursor: initialCursor)
            let (filter, applied) = Self.makeFilter(display, content, initialExcluded)
            let s = SCStream(filter: filter, configuration: cfg, delegate: self)
            try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
            // Accept the first frame even if it arrives before startCapture() returns.
            guard control.withLock({ c in
                guard c.wantRunning, c.generation == gen else { return false }
                c.framesSinceStart = 0
                switchSampleSource(to: s, control: &c)
                return true
            }) else { return }
            try await s.startCapture()

            let installed = control.withLock { c -> Bool in
                guard c.wantRunning && c.generation == gen else { return false }
                c.stream = s
                c.status = .running
                c.width = w
                c.height = h
                c.appliedWindows = applied
                c.restartCount = 0
                c.startedAt = CACurrentMediaTime()
                return true
            }
            guard installed else { try? await s.stopCapture(); return }
            // Re-apply if targetFPS / showsCursor / excludedWindows changed while startCapture() was in flight.
            if control.withLock({ $0.targetFPS != initialFPS || $0.showsCursor != initialCursor }) {
                reconfigure { _ in true }
            }
            kickFilterSync()
            Log.info("Capturing screen \(index + 1) (display \(displayID)) at \(w)x\(h)\(ecoBuiltIn ? " eco-cap" : "") (target \(initialFPS) fps, queueDepth \(queueDepth), excluded \(applied.count) win)")
        } catch {
            guard control.withLock({ c in
                guard c.wantRunning, c.generation == gen else { return false }
                switchSampleSource(to: nil, control: &c)
                return true
            }) else { return }
            let ns = error as NSError
            Log.error("Capture start failed for screen \(index + 1): \(ns.domain) \(ns.code) \(ns.localizedDescription)")
            if !CGPreflightScreenCaptureAccess() {
                let msg = "Screen Recording permission is needed"
                control.withLock { c in
                    if c.wantRunning, c.generation == gen { c.status = .failed(msg) }
                }
                Log.error("Screen \(index + 1): \(msg)")
            } else if probe {
                // A transient SCK error during recovery must not restart the fast startup loop.
                waitForDisplay(generation: gen, report: false)
            } else {
                await scheduleRestart(generation: gen)
            }
        }
    }

    private func waitForDisplay(generation gen: Int, report: Bool) {
        let msg = "Display \(displayID) never became capturable"
        let current = control.withLock { c -> Bool in
            guard c.wantRunning, c.generation == gen, c.stream == nil else { return false }
            c.status = .failed(msg)
            c.retryDisplayAt = CACurrentMediaTime() + 8
            return true
        }
        if current && report { Log.error("Screen \(index + 1): \(msg)") }
    }

    private func scheduleRestart(generation gen: Int) async {
        let count = control.withLock { c -> Int? in
            guard c.wantRunning && c.generation == gen else { return nil }
            c.restartCount += 1
            return c.restartCount
        }
        guard let count else { return }
        let delay = min(5.0, 0.5 * Double(count))
        try? await Task.sleep(nanoseconds: UInt64(delay * 1e9))
        await startStream(generation: gen, attempt: 0)
    }

    // MARK: SCStreamDelegate

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        let gen = control.withLock { c -> Int? in
            guard c.wantRunning, c.stream === stream else { return nil }
            c.stream = nil
            switchSampleSource(to: nil, control: &c)
            return c.generation
        }
        guard let gen else { return }
        Log.error("Capture of screen \(index + 1) stopped: \(error.localizedDescription)")
        Task { await scheduleRestart(generation: gen) }
    }

    // MARK: SCStreamOutput

    /// Reject in-flight callbacks immediately under the control lock. Serialize
    /// cache resets with queued samples so late callbacks cannot repopulate it.
    private func switchSampleSource(to stream: SCStream?, control: inout Control) {
        let id = stream.map(ObjectIdentifier.init)
        control.expectedSource = id
        queue.async { [weak self] in
            self?.sampleSource = id
            self?.texCache.removeAll()
        }
    }

    @inline(__always)
    private func cachedTexture(for surface: IOSurfaceRef, width: Int, height: Int) -> MTLTexture? {
        let id = IOSurfaceGetID(surface)
        let windowLength: UInt64 = 32
        let window = seq / windowLength
        if cachedSize != (width, height) {
            texCache.removeAll(keepingCapacity: true)
            cachedSize = (width, height)
        } else if seq.isMultiple(of: windowLength) {
            // A same-size pool replacement leaves old IOSurfaces pinned by Metal.
            // Drop views unused for a full window. In-flight frames own their textures.
            texCache.removeAll { window &- $0.lastWindow > 1 }
        }
        if let index = texCache.firstIndex(where: { $0.id == id }) {
            if texCache[index].lastWindow != window { texCache[index].lastWindow = window }
            return texCache[index].texture
        }
        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        td.usage = [.shaderRead]
        td.storageMode = .shared
        guard let tex = device.makeTexture(descriptor: td, iosurface: surface, plane: 0) else { return nil }
        if texCache.count >= 10,
           let oldest = texCache.indices.min(by: { texCache[$0].lastWindow < texCache[$1].lastWindow }) {
            texCache.remove(at: oldest)
        }
        texCache.append(TextureEntry(id: id, texture: tex, lastWindow: window))
        return tex
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleSource == ObjectIdentifier(stream), sampleBuffer.isValid else { return }
        var displayTime: Double?
        if let arr = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false),
           CFArrayGetCount(arr) > 0, let rawPtr = CFArrayGetValueAtIndex(arr, 0) {
            let dict = Unmanaged<CFDictionary>.fromOpaque(rawPtr).takeUnretainedValue()
            if let s = Self.cfInt64(dict, Self.statusKey), s != Int64(SCFrameStatus.complete.rawValue) {
                return
            }
            displayTime = Self.cfInt64(dict, Self.timeKey).map { Double($0) * Self.machToSec }
        }
        let arrival = CACurrentMediaTime()
        guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer),
              let surf = CVPixelBufferGetIOSurface(pb)?.takeUnretainedValue() else { return }
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        guard let gammaTex = cachedTexture(for: surf, width: w, height: h) else { return }

        let gap = lastArrival > 0 ? arrival - lastArrival : 0
        lastArrival = arrival
        TypingLatency.frameArrived(arrival)
        statsLock.withLock { [displayTime] s in
            s.frames += 1
            if let displayTime, arrival - displayTime < 1 {
                s.latencySum += arrival - displayTime; s.latencyMax = max(s.latencyMax, arrival - displayTime)
            }
            if gap < 0.5 { s.gapMax = max(s.gapMax, gap) }
        }
        seq &+= 1
        // Publish atomically with the running check. The synchronous closure passes
        // the non-Sendable CVPixelBuffer only to Frame, which owns it until GPU completion.
        let stillRunning = control.withLockUnchecked { c -> Bool in
            guard c.wantRunning, c.expectedSource == ObjectIdentifier(stream) else { return false }
            c.lastFrameAt = arrival
            c.framesSinceStart &+= 1
            let frame = Frame(gammaTexture: gammaTex, width: w, height: h, pixelBuffer: pb,
                              seq: seq, arrival: arrival, skipPanelMips: ecoBuiltIn, showsCursor: c.showsCursor)
            frameLock.withLock { $0 = frame }
            return true
        }
        if stillRunning { onFrameArrived?() }
    }
}

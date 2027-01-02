// Run with bash scripts/check-capture-recovery.sh. All screens, streams, permission
// checks and time are simulated, including missing displays and startup errors.
struct Environment {
    var now = 100.0
    var online = true, active = true, asleep = false, permission = true
    var visible = false, throwsOnLookup = false
    var lookups = 0, permissionChecks = 0, displayChecks = 0, starts = 0
    var gate: DispatchSemaphore?
}

let env = OSAllocatedUnfairLock(initialState: Environment())

func FakeCGDisplayIsBuiltin(_ id: UInt32) -> UInt32 { 0 }
func FakeCGDisplayIsOnline(_ id: UInt32) -> UInt32 {
    env.withLock { state in
        state.displayChecks += 1
        return state.online ? 1 : 0
    }
}
func FakeCGDisplayIsActive(_ id: UInt32) -> UInt32 { env.withLock { $0.active ? 1 : 0 } }
func FakeCGDisplayIsAsleep(_ id: UInt32) -> UInt32 { env.withLock { $0.asleep ? 1 : 0 } }
func FakeCGPreflightScreenCaptureAccess() -> Bool {
    env.withLock { state in
        state.permissionChecks += 1
        return state.permission
    }
}
func FakeCACurrentMediaTime() -> Double { env.withLock { $0.now } }

final class FakeMTLDevice {
    func makeTexture(descriptor: MTLTextureDescriptor, iosurface: IOSurfaceRef, plane: Int) -> MTLTexture? {
        fatalError("Unexpected texture request in a lifecycle test")
    }
}

protocol FakeSCStreamOutput {}
protocol FakeSCStreamDelegate {}

struct FakeSCDisplay {
    let displayID: UInt32 = 20, width = 1280, height = 720
}

struct FakeSCShareableContent {
    let displays: [FakeSCDisplay]
    let windows: [SCWindow] = []

    static func excludingDesktopWindows(_ excluded: Bool, onScreenWindowsOnly: Bool) async throws -> Self {
        let snapshot = env.withLock { state -> Environment in
            state.lookups += 1
            defer { state.gate = nil }
            return state
        }
        if let gate = snapshot.gate { precondition(gate.wait(timeout: .now() + 4) == .success) }
        if snapshot.throwsOnLookup { throw NSError(domain: "mock", code: 99) }
        return Self(displays: snapshot.visible ? [FakeSCDisplay()] : [])
    }
}

struct FakeSCContentFilter {
    init(display: FakeSCDisplay, excludingWindows: [SCWindow]) {}
}

final class FakeSCStream {
    init(filter: FakeSCContentFilter, configuration: SCStreamConfiguration, delegate: FakeSCStreamDelegate) {}
    func updateContentFilter(_ filter: FakeSCContentFilter) async throws {}
    func updateConfiguration(_ cfg: SCStreamConfiguration, completion: (Error?) -> Void) {}
    func addStreamOutput(_ output: FakeSCStreamOutput, type: SCStreamOutputType,
                         sampleHandlerQueue: DispatchQueue) throws {}
    func startCapture() async throws { env.withLock { $0.starts += 1 } }
    func stopCapture() async throws {}
}

func eventually(_ condition: () -> Bool, line: Int = #line) async {
    for _ in 0..<500 {
        if condition() { return }
        try? await Task.sleep(nanoseconds: 2_000_000)
    }
    fatalError("Timeout at fixtures.swift line \(line)")
}

extension DisplayCapture {
    static func fixture() -> DisplayCapture {
        env.withLock { $0 = Environment() }
        let c = DisplayCapture(displayID: 20, index: 1, device: FakeMTLDevice(), refreshRate: 60)
        c.control.withLock { state in
            state.wantRunning = true
            state.generation = 1
        }
        return c
    }

    var deadline: Double? { control.withLock { $0.retryDisplayAt } }

    // Start at the last fast attempt so no real retry delays are needed.
    func exhaust() async { await startStream(generation: 1, attempt: 40) }

    static func testRecovery() async {
        let c = fixture()
        precondition(c.checkHealth(now: 9999) && c.deadline == nil)
        await c.exhaust()
        precondition(c.status == .failed("Display 20 never became capturable") && c.deadline == 108)
        precondition(c.checkHealth(now: 107.999))
        precondition(env.withLock { $0.lookups == 1 && $0.displayChecks == 0 && $0.permissionChecks == 0 })

        for issue in ["offline", "inactive", "asleep", "denied", "still missing"] {
            let now = c.deadline!
            env.withLock { state in
                state.now = now
                state.online = issue != "offline"
                state.active = issue != "inactive"
                state.asleep = issue == "asleep"
                state.permission = issue != "denied"
            }
            precondition(!c.checkHealth(now: now))
            await eventually { c.deadline == now + 8 }
            precondition(c.checkHealth(now: now + 7.99))
            precondition(env.withLock { $0.lookups == (issue == "still missing" ? 2 : 1) && $0.starts == 0 })
            print("PASS", issue)
        }

        // Hold the lookup open while multiple health ticks compete to claim it.
        let gate = DispatchSemaphore(value: 0)
        let due = c.deadline!
        env.withLock { state in
            state.visible = true
            state.gate = gate
            state.now = due
        }
        let claims = OSAllocatedUnfairLock(initialState: 0)
        DispatchQueue.concurrentPerform(iterations: 32) { _ in
            if !c.checkHealth(now: due) { claims.withLock { $0 += 1 } }
        }
        precondition(claims.withLock { $0 == 1 })
        await eventually { env.withLock { $0.lookups == 3 } }
        precondition(c.deadline == nil && c.checkHealth(now: due + 20))
        gate.signal()
        await eventually { c.status == .running }
        precondition(c.deadline == nil)

        let before = env.withLock { $0 }
        precondition(before.lookups == 3 && before.starts == 1)
        c.control.withLock { $0.framesSinceStart = 1 }
        for _ in 0..<50 { precondition(c.checkHealth(now: due + 100)) }
        precondition(env.withLock {
            $0.displayChecks == before.displayChecks && $0.permissionChecks == before.permissionChecks
                && $0.lookups == before.lookups
        })
        print("PASS one in-flight lookup, returned display, zero healthy-path queries")

        c.control.withLock { $0.framesSinceStart = 0 }
        precondition(!c.checkHealth(now: due + 5))
        await eventually { c.status == .running && env.withLock { $0.starts == 2 } }
        precondition(c.checkHealth(now: due + 10))
        print("PASS existing zero-frame watchdog still recovers, then cools down")
        c.stop()
    }

    static func testLookupErrors() async {
        let transient = fixture()
        await transient.exhaust()
        env.withLock { state in
            state.now = 108
            state.throwsOnLookup = true
        }
        precondition(!transient.checkHealth(now: 108))
        await eventually { transient.deadline == 116 }
        precondition(transient.checkHealth(now: 115))
        precondition(env.withLock { $0.lookups == 2 && $0.starts == 0 })
        print("PASS transient lookup error respects recovery cooldown")
        transient.stop()

        let denied = fixture()
        env.withLock { state in
            state.permission = false
            state.throwsOnLookup = true
        }
        await denied.exhaust()
        precondition(denied.status == .failed("Screen Recording permission is needed"))
        precondition(denied.deadline == nil && denied.checkHealth(now: 1000))
        print("PASS permission failure is terminal")
    }

    static func testCancellation() async {
        let stopped = fixture()
        await stopped.exhaust()
        stopped.stop()
        precondition(stopped.deadline == nil && stopped.checkHealth(now: 1000))
        stopped.waitForDisplay(generation: 1, report: false)
        precondition(stopped.status == .stopped && stopped.deadline == nil)
        print("PASS stop disarms pending recovery")

        // Simulate a new session starting before the previous lookup returns.
        let stale = fixture()
        await stale.exhaust()
        let blocked = DispatchSemaphore(value: 0)
        env.withLock { state in
            state.visible = true
            state.gate = blocked
        }
        let pending = Task { await stale.startStream(generation: 1, attempt: 0, probe: true) }
        await eventually { env.withLock { $0.lookups == 2 } }
        stale.stop()
        stale.control.withLock { state in
            state.wantRunning = true
            state.generation += 1
            state.status = .starting
        }
        blocked.signal()
        await pending.value
        stale.waitForDisplay(generation: 1, report: false)
        precondition(stale.deadline == nil && stale.status == .starting && stale.checkHealth(now: 1000))
        precondition(env.withLock { $0.starts == 0 })
        print("PASS earlier generation can neither install nor rearm")
    }
}

@main struct TestRecovery {
    static func main() async {
        await DisplayCapture.testRecovery()
        await DisplayCapture.testLookupErrors()
        await DisplayCapture.testCancellation()
    }
}

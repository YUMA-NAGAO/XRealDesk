import AppKit
import CoreGraphics
import os

/// Generation-tracked cache of active CG display bounds (CG coordinates, y down).
/// Prevents stale or empty/zero bounds after rearrange, sleep/wake, or virtual display changes
/// without asking WindowServer on every 120 Hz / 60 Hz tick.
enum DisplayBoundsCache {
    typealias ID = CGDirectDisplayID

    struct Snapshot: Equatable, Sendable {
        let generation: UInt64
        let all: [ID: CGRect]
        /// Non-mirrored, non-overlapping displays safe for cursor placement / wall guarding.
        let safe: [ID: CGRect]
        /// Built-in / main displays that must never be mutated or wall-guarded.
        let protected: Set<ID>
    }

    private struct State: Sendable {
        var generation: UInt64 = 0
        var changing = false
        var cached: Snapshot?
    }

    private static let state = OSAllocatedUnfairLock(initialState: State())

    private static let registered: Bool = {
        let r = CGDisplayRegisterReconfigurationCallback({ _, flags, _ in
            DisplayBoundsCache.invalidate(changing: flags.contains(.beginConfigurationFlag))
        }, nil)
        if r != .success {
            Log.error("Display reconfiguration callback registration failed: \(r.rawValue)")
        }
        return r == .success
    }()

    static func invalidate(changing: Bool? = nil) {
        state.withLock {
            $0.generation &+= 1
            $0.cached = nil
            if let changing { $0.changing = changing }
        }
    }

    static let installObservers: Void = {
        _ = registered
        let ws = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification] {
            _ = ws.addObserver(forName: name, object: nil, queue: nil) { _ in
                DisplayBoundsCache.invalidate()
            }
        }
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification] {
            _ = ws.addObserver(forName: name, object: nil, queue: nil) { _ in
                DisplayBoundsCache.invalidate(changing: false)
            }
        }
        _ = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil, queue: nil
        ) { _ in
            DisplayBoundsCache.invalidate(changing: false)
        }
    }()

    private static func capture(_ generation: UInt64) -> Snapshot? {
        var n: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &n) == .success, n > 0 else { return nil }
        var ids = [ID](repeating: 0, count: Int(n) + 1)
        var actual: UInt32 = 0
        guard CGGetActiveDisplayList(n + 1, &ids, &actual) == .success, actual == n else { return nil }

        var all: [ID: CGRect] = [:]
        var mirrored = Set<ID>()
        var protected: Set<ID> = [CGMainDisplayID()]

        for id in ids.prefix(Int(actual)) {
            guard id != 0, CGDisplayIsActive(id) != 0, CGDisplayIsAsleep(id) == 0 else { continue }
            let b = CGDisplayBounds(id)
            guard !b.isNull, !b.isInfinite,
                  b.size.width > 0, b.size.height > 0,
                  b.minX.isFinite, b.minY.isFinite, b.maxX.isFinite, b.maxY.isFinite else {
                continue
            }
            all[id] = b
            if CGDisplayIsBuiltin(id) != 0 { protected.insert(id) }
            if CGDisplayIsInMirrorSet(id) != 0 { mirrored.insert(id) }
        }
        guard !all.isEmpty else { return nil }

        let safe = all.filter { id, b in
            !mirrored.contains(id) &&
            !all.contains { $0.key != id && !$0.value.intersection(b).isEmpty }
        }
        return Snapshot(generation: generation, all: all, safe: safe, protected: protected)
    }

    static func snapshot() -> Snapshot? {
        let cacheable = registered
        let (generation, changing, cached) = state.withLock { ($0.generation, $0.changing, $0.cached) }
        guard !changing else { return nil }
        if let cached { return cached }
        guard let fresh = capture(generation) else { return nil }
        return state.withLock { s in
            guard s.generation == generation, !s.changing else { return nil }
            if cacheable { s.cached = fresh }
            return fresh
        }
    }

    /// Re-verifies that the live display topology still matches `snapshot` right before a warp/arrange.
    static func confirm(_ snapshot: Snapshot) -> Bool {
        guard capture(snapshot.generation) == snapshot else {
            invalidate()
            return false
        }
        return state.withLock { !$0.changing && $0.generation == snapshot.generation }
    }

    static func bounds(_ id: ID) -> CGRect? {
        snapshot()?.all[id]
    }
}

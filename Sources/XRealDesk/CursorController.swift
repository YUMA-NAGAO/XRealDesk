import AppKit
import CoreGraphics
import QuartzCore

/// Two jobs, serialized on the main thread:
///  1. Guard: the glasses' physical display is our render surface, so keep the mouse off it
///     (latching per entry so pushing into the wall never warp-loops).
///  2. Gaze follow: when you look at another glasses screen (Mac or virtual) and dwell there,
///     the cursor jumps to where you last left it on that display (`CGDirectDisplayID`-keyed).
///     Priority: explicit selection -> wall guard -> gaze follow.
final class CursorController {
    typealias Screen = (index: Int, id: CGDirectDisplayID)

    var guardDisplay: CGDirectDisplayID? {
        didSet {
            if oldValue != guardDisplay { wallCooldownUntil = 0; nearGuard = false }
        }
    }
    var gazeFollowEnabled = true
    var dwellSeconds: Double = 0.22
    /// Called after the cursor jumps to a screen because you looked at it (slot index, display ID).
    var onGazeSwitch: ((Int, CGDirectDisplayID) -> Void)?
    /// Timestamp of the last intentional warp (used by `CursorPolicy` so warps keep the cursor visible).
    private(set) var lastWarpAt: CFTimeInterval = CACurrentMediaTime()
    /// True when the pointer is within 150 pt of the guarded glasses display (triggers 60 Hz guard tick).
    private(set) var nearGuard = false
    /// True while a gaze-follow dwell timer is counting down.
    var isDwelling: Bool { candidate != nil }

    private var generation: UInt64?
    private var guardWarps = 0
    private var guardWindowStart: TimeInterval = 0
    private var lastPos: CGPoint?
    private var lastMouseMove: TimeInterval = 0
    private var suppressUntil: TimeInterval = 0
    private var wallCooldownUntil: TimeInterval = 0
    private var gazeHoldUntil: TimeInterval = 0
    private var lastGaze: Int?
    private var gazeSince: TimeInterval = 0
    private var candidate: (from: CGDirectDisplayID?, to: CGDirectDisplayID, since: TimeInterval)?
    private var savedPositions: [CGDirectDisplayID: CGPoint] = [:]   // relative 0...1 per display ID

    init() {
        _ = DisplayBoundsCache.installObservers
    }

    private static func inside(_ p: CGPoint, _ b: CGRect) -> Bool {
        p.x >= b.minX && p.x < b.maxX && p.y >= b.minY && p.y < b.maxY
    }

    private static func clamp(_ p: CGPoint, to b: CGRect) -> CGPoint? {
        guard b.width > 8, b.height > 8 else { return nil }
        let r = b.insetBy(dx: 4, dy: 4)
        return CGPoint(x: min(max(p.x, r.minX), r.maxX), y: min(max(p.y, r.minY), r.maxY))
    }

    func holdGaze(until t: TimeInterval) {
        gazeHoldUntil = max(gazeHoldUntil, t)
        candidate = nil
    }

    /// - Returns: slot index of the glasses screen currently containing the cursor, if any.
    @discardableResult
    func tick(now: TimeInterval, screens: [Screen], gazeIndex: Int?) -> Int? {
        guard let map = DisplayBoundsCache.snapshot(),
              let loc = CGEvent(source: nil)?.location else {
            nearGuard = false
            candidate = nil
            return nil
        }

        if generation != map.generation {
            generation = map.generation
            wallCooldownUntil = 0
            lastPos = nil
            savedPositions = savedPositions.filter { map.all[$0.key] != nil }
            holdGaze(until: now + 0.15)
        }

        let wall: CGRect? = guardDisplay.flatMap { id in
            guard !map.protected.contains(id), !screens.contains(where: { $0.id == id }) else { return nil }
            return map.safe[id]
        }
        nearGuard = wall?.insetBy(dx: -150, dy: -150).contains(loc) ?? false

        if let last = lastPos, hypot(last.x - loc.x, last.y - loc.y) > 0.5, now > suppressUntil {
            lastMouseMove = now
        }
        lastPos = loc

        // 1. Guard the glasses' own physical display (strictly inside its bounds, never bleeding 0.5pt
        //    into adjacent displays; rate-limited by `wallCooldownUntil` so pushing into the wall
        //    never warp-loops, yet fast re-entry always recovers instead of stranding the cursor).
        let inWall = wall.map { Self.inside(loc, $0) } ?? false
        if !inWall { wallCooldownUntil = 0 }
        if inWall, let g = guardDisplay, now >= wallCooldownUntil, now >= suppressUntil,
           let target = Self.nearestPoint(to: loc, excluding: g, in: map) {
            if warp(to: target, now: now, verifying: map) {
                wallCooldownUntil = now + 0.12
                holdGaze(until: now + 0.35)
                guardWarps += 1
                if now - guardWindowStart >= 1 {
                    if guardWarps > 20 {
                        Log.error("Cursor guard acted \(guardWarps)× in 1 s: pointer \(loc), glasses \(wall ?? .zero), sent to \(target)")
                    }
                    guardWarps = 0
                    guardWindowStart = now
                }
            }
            return nil
        }

        // Prefer non-overlapping `map.safe` bounds so mirrored/overlapping displays never ping-pong.
        let currentSlot = screens.first { s in
            guard s.id != guardDisplay, let b = map.safe[s.id] else { return false }
            return Self.inside(loc, b)
        }
        let cursorIndex = currentSlot?.index

        // 2. Gaze follow across all non-overlapping glasses screens (Mac <-> virtual), AND from
        //    outside slots (e.g., Mac screen in Legacy mode) once gaze enters after the last mouse move.
        if gazeIndex != lastGaze {
            lastGaze = gazeIndex
            gazeSince = now
        }
        let armed = cursorIndex != nil || (lastMouseMove > 0 && gazeSince > lastMouseMove)
        guard gazeFollowEnabled, armed, now >= gazeHoldUntil, now >= suppressUntil,
              let gazeIndex, gazeIndex != cursorIndex,
              NSEvent.pressedMouseButtons == 0, !PointerActivity.buttonsDown,
              now - lastMouseMove > 0.15,
              let to = screens.first(where: { $0.index == gazeIndex }),
              to.id != guardDisplay,
              let tb = map.safe[to.id], tb.width > 8, tb.height > 8 else {
            candidate = nil
            return cursorIndex
        }

        let dwell = cursorIndex == nil ? max(dwellSeconds, 0.45) : dwellSeconds
        if candidate?.to != to.id || candidate?.from != currentSlot?.id {
            candidate = (currentSlot?.id, to.id, now)
            return cursorIndex
        }
        guard let c = candidate, now - c.since >= dwell else { return cursorIndex }

        if let from = currentSlot, let fb = map.all[from.id], fb.width > 0, fb.height > 0 {
            savedPositions[from.id] = CGPoint(
                x: min(max((loc.x - fb.minX) / fb.width, 0.02), 0.98),
                y: min(max((loc.y - fb.minY) / fb.height, 0.02), 0.98)
            )
        }
        let rel = savedPositions[to.id] ?? CGPoint(x: 0.5, y: 0.5)
        let rawTarget = CGPoint(x: tb.minX + rel.x * tb.width, y: tb.minY + rel.y * tb.height)
        guard let target = Self.clamp(rawTarget, to: tb),
              wall.map({ !Self.inside(target, $0) }) ?? true else {
            candidate = nil
            return cursorIndex
        }
        candidate = nil
        guard warp(to: target, now: now, verifying: map) else { return cursorIndex }
        holdGaze(until: now + 0.18)
        onGazeSwitch?(gazeIndex, to.id)
        return gazeIndex
    }

    /// Closest safe point to `p` on any active display other than `excluded` (4 pt inside edge).
    private static func nearestPoint(to p: CGPoint, excluding excluded: CGDirectDisplayID,
                                     in map: DisplayBoundsCache.Snapshot) -> CGPoint? {
        var best: (CGPoint, CGFloat)?
        for (id, b) in map.all where id != excluded {
            guard let q = clamp(p, to: b) else { continue }
            let d = hypot(q.x - p.x, q.y - p.y)
            if best == nil || d < best!.1 { best = (q, d) }
        }
        return best?.0
    }

    /// Explicit screen selection warp: requires a confirmed live snapshot (never warps mid-reconfig)
    /// and suppresses gaze follow for 0.8 s so the layout can swing in without snapping back.
    @discardableResult
    func moveCursor(toScreen id: CGDirectDisplayID, now: TimeInterval) -> Bool {
        guard id != guardDisplay,
              let snap = DisplayBoundsCache.snapshot(),
              let b = snap.safe[id] ?? snap.all[id],
              let target = Self.clamp(CGPoint(x: b.midX, y: b.midY), to: b) else { return false }
        candidate = nil
        wallCooldownUntil = 0
        holdGaze(until: now + 0.8)
        return warp(to: target, now: now, verifying: snap)
    }

    func reset() {
        savedPositions.removeAll()
        candidate = nil
        wallCooldownUntil = 0
        generation = nil
    }

    @discardableResult
    private func warp(to p: CGPoint, now: TimeInterval, verifying snap: DisplayBoundsCache.Snapshot?) -> Bool {
        if let snap, !DisplayBoundsCache.confirm(snap) { return false }
        let r = CGWarpMouseCursorPosition(p)
        guard r == .success else {
            Log.error("CGWarpMouseCursorPosition(\(p)) failed: \(r.rawValue)")
            return false
        }
        // Re-associate immediately so macOS does not freeze pointer motion for ~250 ms after warp.
        CGAssociateMouseAndMouseCursorPosition(1)
        lastPos = p
        lastWarpAt = now
        suppressUntil = now + 0.05
        return true
    }
}

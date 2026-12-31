import CoreGraphics

/// Pure, unit-testable cursor visibility state machine shared with `xrcheck`.
public struct CursorVisibilityPolicy: Sendable {
    public enum Event: Equatable, Sendable {
        case typing, move, click, drag, scroll, warp
    }

    private var lastPointer: Double?

    public init(now: Double) {
        lastPointer = now
    }

    public mutating func note(_ event: Event, at now: Double) {
        lastPointer = event == .typing ? nil : now
    }

    public func visible(at now: Double, pressedMouseButtons: UInt = 0, timeout: Double = 10.0) -> Bool {
        if pressedMouseButtons != 0 { return true }
        guard let t = lastPointer else { return false }
        return now >= t && now - t < timeout
    }
}

/// Pure, unit-testable Adaptive Idle-Save wake decision logic (handles coordinate delta,
/// stationary click/scroll event age, and park/wake `wakeSeq` race protection).
public enum IdleWakePolicy {
    public static func shouldWake(
        from: CGPoint, to: CGPoint,
        elapsed: Double, eventAge: Double,
        parkedSeq: UInt64, wakeSeq: UInt64
    ) -> Bool {
        if from != to || parkedSeq != wakeSeq { return true }
        return elapsed.isFinite && eventAge.isFinite && eventAge >= 0 && eventAge < elapsed
    }
}

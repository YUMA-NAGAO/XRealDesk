import AppKit
import XRCore

/// Observes the Dock's actual surfaces instead of intercepting keys or gestures.
/// WindowServer queries are serialized off the render and main threads. No titles
/// or screen contents are needed. Main-thread calls use the existing adaptive timer.
final class OverviewMonitor {
    struct State {
        var surfaces: [Int: SystemOverview] = [:]
        var populated: Set<Int> = []
    }

    private let queue = DispatchQueue(label: "XRealDesk.overviews", qos: .utility)
    private var busy = false
    private var nextCheck = 0.0
    private var generation = 0

    func reset() {
        generation &+= 1
        nextCheck = 0
    }

    func check(now: Double, slots: [DisplaySlot], receive: @escaping (State) -> Void) {
        guard !busy, now >= nextCheck, !slots.isEmpty else { return }
        nextCheck = now + 0.15
        busy = true
        let request = generation
        queue.async {
            let state = Self.read(slots)
            DispatchQueue.main.async {
                self.busy = false
                guard request == self.generation, let state else { return }
                receive(state)
            }
        }
    }

    private static func read(_ slots: [DisplaySlot]) -> State? {
        var state = State()
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID)
            as? [NSDictionary] else { return nil }  // A failed query is not a dismissal.
        var layers: [Int: Set<Int>] = [:]
        let screens = slots.map { ($0.index, CGDisplayBounds($0.id)) }
        for row in list {
            guard let level = row[kCGWindowLayer] as? Int,
                  level == 18 || level == 20 || level == 27 || level == 29,
                  row[kCGWindowOwnerName] as? String == "Dock",
                  let frame = bounds(row) else { continue }
            for (index, rect) in screens where !rect.isEmpty && rect.equalTo(frame) {
                layers[index, default: []].insert(level)
            }
        }
        state.surfaces = layers.compactMapValues { SystemOverview.detect(dockLayers: $0) }
        guard state.surfaces.values.contains(.missionControl) else { return state }
        for row in list {
            guard row[kCGWindowLayer] as? Int == 0, let frame = bounds(row),
                  frame.width > 30, frame.height > 20 else { continue }
            let midpoint = CGPoint(x: frame.midX, y: frame.midY)
            for (index, rect) in screens where rect.contains(midpoint) { state.populated.insert(index) }
        }
        return state
    }

    private static func bounds(_ row: NSDictionary) -> CGRect? {
        guard let box = row[kCGWindowBounds] as? NSDictionary else { return nil }
        return CGRect(dictionaryRepresentation: box)
    }
}

import Foundation

/// macOS draws its system overviews separately on each display. Keep the original
/// capture index so the texture and pointer use the same display in the temporary view.
public enum SystemOverview: Equatable, Sendable {
    case missionControl, launchpad

    /// Mission Control can stop Metal display-link callbacks on the glasses.
    /// Both Mission Control views use the desktop refresh rate. Launchpad
    /// and normal head tracking continue to use the display link.
    public static func manualFrameInterval(for kind: Self?, displayFPS: Float) -> TimeInterval? {
        guard kind == .missionControl, displayFPS > 0, displayFPS.isFinite else { return nil }
        return 1 / Double(min(displayFPS, 60))
    }

    // Observed on macOS 15. Only match pairs of full-display Dock surfaces.
    // A menu, the Dock strip, or a normal window at the same level must not qualify.
    public static func detect(dockLayers: Set<Int>) -> Self? {
        if dockLayers.contains(27) && dockLayers.contains(29) { return .launchpad }
        if dockLayers.contains(18) && dockLayers.contains(20) { return .missionControl }
        return nil
    }

    public struct Target: Equatable, Sendable {
        public let kind: SystemOverview
        public let index: Int
        public init(_ kind: SystemOverview, index: Int) {
            self.kind = kind
            self.index = index
        }
    }

    public enum Presentation: Equatable, Sendable {
        case centered(Target)
        case workspace
        /// Keep gaze and window automation suspended while Dock surfaces settle or a drag ends.
        case waiting(SystemOverview)

        public var kind: SystemOverview {
            switch self {
            case .centered(let target): return target.kind
            case .workspace: return .missionControl
            case .waiting(let kind): return kind
            }
        }

        public var centeredTarget: Target? {
            if case .centered(let target) = self { return target }
            return nil
        }
    }

    /// A workspace has no selected display. Entering from an empty Space and
    /// crossing a panel boundary must leave the pointer and layout alone.
    public static func presentation(surfaces: [Int: Self], populated: Set<Int>, pointer: Int?,
                                    preferred: Int?, current: Presentation?, panels: Set<Int>,
                                    keepLayout: Bool, headLocked: Bool, tracking: Bool,
                                    now: TimeInterval, fallbackSince: inout TimeInterval?,
                                    dragging: Bool, move: (Int) -> Bool) -> Presentation? {
        let launchpad = surfaces.values.contains(.launchpad)
        if surfaces.isEmpty || launchpad || current?.kind != .missionControl { fallbackSince = nil }
        guard !surfaces.isEmpty else { return nil }
        let canKeepLayout = keepLayout && !headLocked && tracking && panels.count > 1 && !launchpad
        if canKeepLayout, surfaces.count == panels.count, panels.allSatisfy({ surfaces[$0] == .missionControl }) {
            fallbackSince = nil
            return .workspace
        }
        if !launchpad, current == .workspace || fallbackSince != nil {
            // Dock removes the surfaces one by one after a click. Keep the same
            // layout and Metal layer through the animation, even across several polls.
            let since = fallbackSince ?? now
            fallbackSince = since
            if canKeepLayout, now - since < 0.55 { return .workspace }
            // A disappearing display must never drag the cursor to another one.
            // Fit a surviving surface only when it is actually under the pointer.
            if let pointer, surfaces[pointer] == .missionControl {
                return .centered(Target(.missionControl, index: pointer))
            }
            return canKeepLayout ? .workspace : .waiting(.missionControl)
        }
        if canKeepLayout, current?.kind != .missionControl {
            // On entry allow one observation for the remaining surfaces to appear.
            return .waiting(.missionControl)
        }
        // Losing tracking or turning off the option mid-overview is not a fresh
        // entry. Keep the pointer on its own screen even if that Space is empty.
        let entering = current?.kind != .missionControl
        guard let requested = target(surfaces: surfaces, populated: entering ? populated : [],
                                     pointer: pointer, preferred: preferred, current: current?.centeredTarget)
        else { return nil }
        if requested == current?.centeredTarget { return current }
        guard let active = interactiveTarget(requested, pointer: pointer, surfaces: surfaces,
                                             dragging: dragging, move: { move(requested.index) })
        else { return .waiting(requested.kind) }
        return .centered(active)
    }

    /// Never show a different Mission Control display from the one the user can click.
    /// Launchpad has just one surface, even if the pointer is on another display.
    public static func interactiveTarget(_ requested: Target, pointer: Int?, surfaces: [Int: Self],
                                         dragging: Bool, move: () -> Bool) -> Target? {
        guard pointer != requested.index else { return requested }
        if !dragging && move() { return requested }
        if requested.kind == .missionControl, let pointer, surfaces[pointer] == .missionControl {
            return Target(.missionControl, index: pointer)
        }
        // Launchpad can only be clicked on its own display. Retry on the next
        // observation once the drag ends or WindowServer accepts cursor moves.
        return nil
    }

    public static func target(surfaces: [Int: Self], populated: Set<Int>, pointer: Int?,
                              preferred: Int?, current: Target?) -> Target? {
        if let screen = surfaces.first(where: { $0.value == .launchpad })?.key {
            return Target(.launchpad, index: screen)
        }
        // On entry, avoid centering an empty desktop if another screen has windows.
        // Once open, follow deliberate pointer crossings, including an empty Space.
        let choices = [pointer, current?.index, preferred].compactMap { $0 } + surfaces.keys.sorted()
        let available = choices.filter { surfaces[$0] == .missionControl }
        let best = current?.kind == .missionControl ? available.first :
            (available.first(where: populated.contains) ?? available.first)
        return best.map { Target(.missionControl, index: $0) }
    }

    /// Fit the whole display (including the Spaces bar) inside both optical axes.
    public static func layout(index: Int, size: CGSize, calibration c: GlassesCalibration) -> ScreenLayout? {
        guard size.width > 0, size.height > 0 else { return nil }
        let aspect = Float(size.width / size.height)
        let halfX = min(c.centerX, c.resolution.x - c.centerX) / c.focalX
        let halfY = min(c.centerY, c.resolution.y - c.centerY) / c.focalY
        let extent = min(halfX, halfY * aspect) * 0.90
        guard extent > 0, extent.isFinite, aspect.isFinite else { return nil }
        var view = ScreenLayout(count: 1, rows: 1, widthDegrees: SpatialMath.degrees(2 * atan(extent)),
                                aspect: aspect, gapDegrees: 0, curve: 0)
        view.panels[0].index = index
        return view
    }
}

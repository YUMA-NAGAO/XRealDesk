import Foundation

/// macOS draws its system overviews separately on each display. Keep the original
/// capture index so the texture and pointer use the same display in the temporary view.
public enum SystemOverview: Equatable, Sendable {
    case missionControl, launchpad

    /// Mission Control can stop Metal display-link callbacks on the glasses.
    /// The head-locked screen only needs the desktop refresh rate. Launchpad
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

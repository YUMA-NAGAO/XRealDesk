import AppKit
import CoreGraphics
import QuartzCore

/// Lightweight, permission-free pointer activity queries.
/// Called only at park decisions, the 4 Hz idle heartbeat, and the main tick (never per 120 Hz frame).
enum PointerActivity {
    private static let types: [CGEventType] = [
        .mouseMoved, .leftMouseDown, .leftMouseDragged,
        .rightMouseDown, .rightMouseDragged,
        .otherMouseDown, .otherMouseDragged, .scrollWheel,
    ]

    static func secondsSinceLast() -> Double {
        types.reduce(.infinity) {
            min($0, CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $1))
        }
    }

    static var buttonsDown: Bool {
        [CGMouseButton.left, .right, .center].contains {
            CGEventSource.buttonState(.combinedSessionState, button: $0)
        }
    }
}

/// Decides whether the custom 120 Hz overlay cursor should be visible.
/// Fixes hiding after clicks, drags, scrolls, or hotkey/gaze warps (which emit no mouseMoved event).
enum CursorPolicy {
    private static let pointer: [CGEventType] = [
        .mouseMoved, .leftMouseDragged, .scrollWheel,
        .leftMouseDown, .leftMouseUp,
        .rightMouseDown, .rightMouseUp, .rightMouseDragged,
        .otherMouseDown, .otherMouseDragged,
    ]

    static func isVisible(lastWarp: CFTimeInterval, now: CFTimeInterval = CACurrentMediaTime()) -> Bool {
        if NSEvent.pressedMouseButtons != 0 || PointerActivity.buttonsDown { return true }
        func since(_ t: CGEventType) -> Double {
            CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: t)
        }
        let key = since(.keyDown)
        if !key.isFinite || key > 10.0 || now - lastWarp <= key { return true }
        return pointer.contains { since($0) <= key }
    }
}

/// Captures the active macOS cursor image with a guaranteed `NSCursor.arrow` and bitmap-draw fallback.
struct CursorImage {
    let image: CGImage
    let hotSpot: CGPoint
    let size: CGSize

    static var arrow: CursorImage? { make(NSCursor.arrow) }
    static func current() -> CursorImage? { NSCursor.currentSystem.flatMap(make) ?? arrow }

    private static func make(_ c: NSCursor) -> CursorImage? {
        let size = c.image.size
        guard size.width >= 1, size.height >= 1 else { return nil }
        var r = CGRect(x: 0, y: 0, width: size.width * 2, height: size.height * 2)
        guard let cg = c.image.cgImage(forProposedRect: &r, context: nil, hints: nil) ?? draw(c.image, size) else {
            return nil
        }
        return CursorImage(image: cg, hotSpot: c.hotSpot, size: size)
    }

    private static func draw(_ img: NSImage, _ size: CGSize) -> CGImage? {
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: max(1, Int(ceil(size.width * 2))),
            pixelsHigh: max(1, Int(ceil(size.height * 2))),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
            isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ) else { return nil }
        rep.size = size   // 2x backing scale before creating the graphics context
        guard let ctx = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = ctx
        img.draw(in: CGRect(origin: .zero, size: size))
        return rep.cgImage
    }
}

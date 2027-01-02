import AppKit

// Keep simulated errors out of the app's logs and skip real display and latency queries.
enum Log {
    static func info(_ message: String) {}
    static func error(_ message: String) { print("[simulated]", message) }
}

enum VirtualDisplayManager {
    static func pixelSize(of id: CGDirectDisplayID) -> CGSize? { nil }
}

enum TypingLatency {
    static func frameArrived(_ time: CFTimeInterval) {}
}

import Foundation
import simd
import os

/// Predicts where the head will be a few tens of milliseconds ahead from its recent motion, with
/// weights fitted to recorded head motion (typing, talking, turning: HeadPredictorWeights.swift).
///
/// The constant-speed guess only knows how fast the head turns right now. This also knows how that
/// speed has been changing over the last ~0.1 s, and what the accelerometer felt: a head movement
/// starts with a push (neck muscles, the jaw while talking) that the accelerometer feels before the
/// rotation builds up. On recordings it wasn't fitted to: ~15% less error while working or talking,
/// ~60% less while turning.
///
/// Fed every 1 kHz sample. Features: the mean rotation rate over windows 0–2, 2–4, 4–8 … 64–128 ms
/// back (head frame, rad/s), then the accelerometer's mean over 0–2 … 32–64 ms back minus its
/// 300 ms mean (head frame, g): 39 numbers.
public struct HeadPredictor: Sendable {
    public static let featureCount = 39
    static let gyroEdges = [2, 4, 8, 16, 32, 64, 128]
    static let accelEdges = [2, 4, 8, 16, 32, 64]
    static let slowWindow = 300
    static let ringSize = 512

    public struct Features: Sendable {
        public var values = SIMD64<Float>(repeating: 0)
    }

    /// O(1) prefix-sum ring (512 power-of-2 entries): `add` does 2 SIMD adds + 1 store instead of
    /// 14 sliding-window array updates, and `features` is computed lazily only when the compositor reads a pose.
    private struct Cum: Sendable { var g = SIMD3<Double>.zero; var a = SIMD3<Double>.zero }
    private var ring = ContiguousArray<Cum>(repeating: Cum(), count: ringSize)
    private var cum = Cum()
    private var head = 0
    private var count = 0

    public init() {}

    public mutating func reset() {
        cum = Cum()
        head = 0
        count = 0
    }

    public mutating func add(gyro: SIMD3<Float>, accel: SIMD3<Float>) {
        guard gyro.x.isFinite, gyro.y.isFinite, gyro.z.isFinite,
              accel.x.isFinite, accel.y.isFinite, accel.z.isFinite else { reset(); return }
        cum.g += SIMD3<Double>(gyro)
        cum.a += SIMD3<Double>(accel)
        ring[head & 511] = cum
        head &+= 1
        if count < HeadPredictor.ringSize { count += 1 }
    }

    /// nil until there's enough history.
    public var features: Features? {
        guard count > HeadPredictor.slowWindow else { return nil }
        var f = Features()
        let n = head &- 1
        let p0 = ring[n & 511]
        let slow = (p0.a - ring[(n &- HeadPredictor.slowWindow) & 511].a) / Double(HeadPredictor.slowWindow)
        var prev = p0
        var prevK = 0
        var k = 2   // window edges: 2, 4, 8, 16, 32, 64, 128
        for j in 0..<7 {
            let c = ring[(n &- k) & 511]
            let inv = 1.0 / Double(k - prevK)
            let g = (prev.g - c.g) * inv
            let i = 3 * j
            f.values[i] = Float(g.x); f.values[i + 1] = Float(g.y); f.values[i + 2] = Float(g.z)
            if j < 6 {
                let a = (prev.a - c.a) * inv - slow
                f.values[21 + i] = Float(a.x); f.values[22 + i] = Float(a.y); f.values[23 + i] = Float(a.z)
            }
            prev = c
            prevK = k
            k <<= 1
        }
        return f
    }

    public enum Model: Int, Sendable {
        /// Two fits blended by head speed: a very smooth one while (nearly) still, a sharp one
        /// while moving. Fitted with the wearer's own tracking calibration.
        case blended = 1
        /// The first single fit, kept for comparing.
        case previous = 2
        /// The still-head linear fit while (nearly) still, a small neural net while moving: on
        /// held-out calibration sessions the net cut eye-visible jitter while panning by ~15%.
        case hybrid = 3
    }

    /// A small neural net: standardise the 39 features, two tanh layers, a linear output with the
    /// rotation (degrees) at every horizon. Weights row-major [in][out].
    public struct Net: Sendable, Codable {
        public var sizes: [Int]
        public var mean: [Float], scale: [Float]
        public var w1: [Float], b1: [Float], w2: [Float], b2: [Float], w3: [Float], b3: [Float]
        public init(sizes: [Int], mean: [Float], scale: [Float], w1: [Float], b1: [Float], w2: [Float], b2: [Float], w3: [Float], b3: [Float]) {
            self.sizes = sizes; self.mean = mean; self.scale = scale
            self.w1 = w1; self.b1 = b1; self.w2 = w2; self.b2 = b2; self.w3 = w3; self.b3 = b3
        }
        public var hasValidShape: Bool {
            sizes.count == 4 && sizes[0] == featureCount && sizes[1] > 0 && sizes[2] > 0
                && sizes[3] == 3 * horizonsMs.count
                && mean.count == sizes[0] && scale.count == sizes[0]
                && w1.count == sizes[0] * sizes[1] && b1.count == sizes[1]
                && w2.count == sizes[1] * sizes[2] && b2.count == sizes[2]
                && w3.count == sizes[2] * sizes[3] && b3.count == sizes[3]
        }
        public var isUsable: Bool {
            hasValidShape && [mean, scale, w1, b1, w2, b2, w3, b3].allSatisfy { $0.allSatisfy(\.isFinite) }
        }
    }

    /// Everything the hybrid predictor uses: the still-head linear fit and the net. Starts as the
    /// shipped model; a personal model (trained from the wearer's own session) can replace it.
    public struct Personal: Sendable {
        public var still: [[SIMD3<Float>]]
        public var net: Net
        /// Head speeds (°/s) over which this net takes over from the shipped one; nil: this net at
        /// every speed. (A personal net can be steadier when moving but not in slow drifts.)
        public var handover: SIMD2<Float>?
        public init(still: [[SIMD3<Float>]], net: Net, handover: SIMD2<Float>? = nil) {
            self.still = still; self.net = net; self.handover = handover
        }
        public var isUsable: Bool {
            still.count == horizonsMs.count && still.allSatisfy { $0.count == featureCount }
                && still.allSatisfy { $0.allSatisfy { $0.x.isFinite && $0.y.isFinite && $0.z.isFinite } } && net.isUsable
        }
    }
    public static let shippedNet = Net(sizes: netSizes, mean: netMean, scale: netScale, w1: netW1, b1: netB1,
                                       w2: netW2, b2: netB2, w3: netW3, b3: netB3)
    public static let shipped = Personal(still: weightsStill, net: shippedNet)
    private static let modelLock = OSAllocatedUnfairLock(initialState: shipped)
    /// What the hybrid predictor uses right now (thread-safe). Unusable models are refused.
    public static var current: Personal {
        get { modelLock.withLock { $0 } }
        set { if newValue.isUsable { modelLock.withLock { $0 = newValue } } }
    }

    /// Head speed (°/s) over which the neural net takes over from the still-head fit (hybrid).
    /// Held-out sessions: 2–8°/s beat 5–20°/s (slow movement 0.73 vs 0.77 px jitter).
    static let hybridDegreesPerSecond: (start: Float, full: Float) = (2, 8)

    /// Head speed (°/s) over the last ~32 ms, from the features (unrolled, zero heap alloc).
    static func speed(_ f: Features) -> Float {
        let b0 = SIMD3(f.values[0], f.values[1], f.values[2]) * 2
        let b1 = SIMD3(f.values[3], f.values[4], f.values[5]) * 2
        let b2 = SIMD3(f.values[6], f.values[7], f.values[8]) * 4
        let b3 = SIMD3(f.values[9], f.values[10], f.values[11]) * 8
        let b4 = SIMD3(f.values[12], f.values[13], f.values[14]) * 16
        return simd_length((b0 + b1 + b2 + b3 + b4) / 32) * 180 / .pi
    }

    /// Head-frame rotation vector (radians) expected over the next `seconds`.
    public static func rotation(_ f: Features, seconds: Double, model: Model = .blended) -> SIMD3<Float> {
        switch model {
        case .previous:
            return rotation(f, seconds: seconds, weights: weightsPrevious)
        case .hybrid:
            return hybridRotation(f, seconds: seconds, model: current)
        case .blended:
            let (lo, hi) = blendDegreesPerSecond
            let x = min(max((speed(f) - lo) / max(hi - lo, 1e-3), 0), 1)
            let t = x * x * (3 - 2 * x)
            if t <= 0 { return rotation(f, seconds: seconds, weights: weightsStill) }
            if t >= 1 { return rotation(f, seconds: seconds, weights: weightsMoving) }
            return rotation(f, seconds: seconds, weights: weightsStill) * (1 - t)
                 + rotation(f, seconds: seconds, weights: weightsMoving) * t
        }
    }

    /// The hybrid prediction with a given model (the shipped one or a personal one).
    public static func hybridRotation(_ f: Features, seconds: Double, model p: Personal) -> SIMD3<Float> {
        let (lo, hi) = hybridDegreesPerSecond
        let x = min(max((speed(f) - lo) / max(hi - lo, 1e-3), 0), 1)
        let t = x * x * (3 - 2 * x)
        let still = rotation(f, seconds: seconds, weights: p.still)
        func output(_ n: Net) -> SIMD3<Float>? {
            netRotationFast(f, seconds: seconds, net: n)
        }
        guard t > 0 else { return still }
        var u: Float = 1
        if let hv = p.handover {
            let y = min(max((speed(f) - hv.x) / max(hv.y - hv.x, 1e-3), 0), 1)
            u = y * y * (3 - 2 * y)
        }
        let mine = u > 0 ? output(p.net) : nil, base = u < 1 ? output(shippedNet) : nil
        guard let net = u >= 1 ? mine : u <= 0 ? base : mine.flatMap({ m in base.map { m * u + $0 * (1 - u) } })
        else { return still }
        return still * (1 - t) + net * t
    }

    private static func denseTanh(_ x: UnsafeMutablePointer<Float>, _ ni: Int,
                                  _ w: [Float], _ b: [Float], _ o: UnsafeMutablePointer<Float>) {
        let no = b.count
        for j in 0..<no { o[j] = b[j] }
        w.withUnsafeBufferPointer { wb in
            for i in 0..<ni {
                let v = x[i]
                if v == 0 { continue }
                let row = i * no
                for j in 0..<no { o[j] += v * wb[row + j] }
            }
        }
        for j in 0..<no { o[j] = tanhf(o[j]) }
    }

    /// Zero-heap-allocation neural net inference for the 120 Hz render thread (evaluates only the
    /// 1–2 needed horizons instead of allocating 4 arrays + scanning all weights every frame).
    public static func netRotationFast(_ f: Features, seconds: Double, net n: Net) -> SIMD3<Float>? {
        guard n.hasValidShape, let first = horizonsMs.first, let last = horizonsMs.last else { return nil }
        let ms = Float(seconds * 1000)
        guard ms > 0 else { return .zero }
        let hs = horizonsMs, n1 = n.sizes[1], n2 = n.sizes[2], n3 = n.sizes[3]
        return withUnsafeTemporaryAllocation(of: Float.self, capacity: featureCount) { x in
            withUnsafeTemporaryAllocation(of: Float.self, capacity: n1) { h1 in
                withUnsafeTemporaryAllocation(of: Float.self, capacity: n2) { h2 -> SIMD3<Float>? in
                    for i in 0..<featureCount { x[i] = (f.values[i] - n.mean[i]) / max(n.scale[i], 1e-12) }
                    denseTanh(x.baseAddress!, featureCount, n.w1, n.b1, h1.baseAddress!)
                    denseTanh(h1.baseAddress!, n1, n.w2, n.b2, h2.baseAddress!)
                    func at(_ k: Int) -> SIMD3<Float> {
                        var s = SIMD3(n.b3[3 * k], n.b3[3 * k + 1], n.b3[3 * k + 2])
                        n.w3.withUnsafeBufferPointer { w3 in
                            for i in 0..<n2 {
                                let r = i * n3 + 3 * k
                                s += h2[i] * SIMD3(w3[r], w3[r + 1], w3[r + 2])
                            }
                        }
                        return s * (.pi / 180)
                    }
                    let r: SIMD3<Float>
                    if ms <= first { r = at(0) * (ms / first) }
                    else if ms >= last { r = at(hs.count - 1) * (ms / last) }
                    else {
                        var k = 0
                        while k + 1 < hs.count && hs[k + 1] < ms { k += 1 }
                        let t = (ms - hs[k]) / (hs[k + 1] - hs[k])
                        r = at(k) * (1 - t) + at(k + 1) * t
                    }
                    return r.x.isFinite && r.y.isFinite && r.z.isFinite ? r : nil
                }
            }
        }
    }

    /// The neural net's last hidden layer for these features (what its output layer reads).
    public static func netHidden(_ f: Features, net: Net) -> [Float]? {
        let sizes = net.sizes
        guard net.hasValidShape else { return nil }
        var x = [Float](repeating: 0, count: sizes[0])
        for i in 0..<sizes[0] { x[i] = (f.values[i] - net.mean[i]) / max(net.scale[i], 1e-12) }
        func layer(_ input: [Float], _ w: [Float], _ b: [Float], _ n: Int, tanh apply: Bool) -> [Float] {
            var out = b
            for i in 0..<input.count {
                let v = input[i]
                if v == 0 { continue }
                let row = i * n
                for j in 0..<n { out[j] += v * w[row + j] }
            }
            if apply { for j in 0..<n { out[j] = tanhf(out[j]) } }
            return out
        }
        let h1 = layer(x, net.w1, net.b1, sizes[1], tanh: true)
        return layer(h1, net.w2, net.b2, sizes[2], tanh: true)
    }

    /// All net outputs (degrees; 3 per horizon) from the last hidden layer and an output layer.
    public static func netOutputs(hidden h: [Float], w3: [Float], b3: [Float]) -> [Float] {
        let n = b3.count
        var out = b3
        guard w3.count == h.count * n else { return out }
        for i in 0..<h.count {
            let v = h[i], row = i * n
            for j in 0..<n { out[j] += v * w3[row + j] }
        }
        return out
    }

    /// The neural net's rotation (radians, head frame) over `seconds`, or nil if it isn't usable.
    static func netRotation(hidden: [Float], seconds: Double, w3: [Float], b3: [Float]) -> SIMD3<Float>? {
        let hs = horizonsMs
        guard b3.count == 3 * hs.count, w3.count == hidden.count * b3.count, let first = hs.first, let last = hs.last else { return nil }
        let ms = Float(seconds * 1000)
        guard ms > 0 else { return .zero }
        let o = netOutputs(hidden: hidden, w3: w3, b3: b3)
        func at(_ k: Int) -> SIMD3<Float> { SIMD3(o[3 * k], o[3 * k + 1], o[3 * k + 2]) * (.pi / 180) }
        let r: SIMD3<Float>
        if ms <= first { r = at(0) * (ms / first) }
        else if ms >= last { r = at(hs.count - 1) * (ms / last) }
        else {
            var k = 0
            while k + 1 < hs.count && hs[k + 1] < ms { k += 1 }
            let t = (ms - hs[k]) / (hs[k + 1] - hs[k])
            r = at(k) * (1 - t) + at(k + 1) * t
        }
        return r.x.isFinite && r.y.isFinite && r.z.isFinite ? r : nil
    }

    /// The linear fit's rotation over `seconds` with the given per-horizon weights.
    static func rotation(_ f: Features, seconds: Double, stillWeights: [[SIMD3<Float>]]) -> SIMD3<Float> {
        rotation(f, seconds: seconds, weights: stillWeights)
    }

    private static func rotation(_ f: Features, seconds: Double, weights: [[SIMD3<Float>]]) -> SIMD3<Float> {
        let ms = Float(seconds * 1000)
        let hs = horizonsMs
        guard ms > 0, let first = hs.first, let last = hs.last, weights.count == hs.count else { return .zero }
        func at(_ k: Int) -> SIMD3<Float> {
            var r = SIMD3<Float>(repeating: 0)
            let w = weights[k]
            for i in 0..<min(w.count, featureCount) { r += w[i] * f.values[i] }
            return r
        }
        if ms <= first { return at(0) * (ms / first) }
        if ms >= last { return at(hs.count - 1) * (ms / last) }
        var k = 0
        while k + 1 < hs.count && hs[k + 1] < ms { k += 1 }
        let t = (ms - hs[k]) / (hs[k + 1] - hs[k])
        return at(k) * (1 - t) + at(k + 1) * t
    }
}

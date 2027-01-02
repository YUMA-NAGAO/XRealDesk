import Foundation
import simd
import XRCore

typealias Pose = GlassesHIDService.Pose
let radians = SpatialMath.radians, degrees = SpatialMath.degrees
let identity = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)

struct Sample { let pose: Pose? }

struct Replay {
    // Supply the frame locals referenced by the extracted Compositor code.
    var cfg = Config()
    let targetFPS: Float = 120
    let now = 0.0, manualInterval: Double? = nil
    let pendingSnapshot: Bool? = nil, cursorGlide: Float? = nil
    let stereo = false, needsRecenter = false, anchorAnimStart = 0
    let gaze = 1, prevGaze = 1, ov = (items: [Int](), hide: false)
    var lastDrawnView: simd_quatf? = identity
    var keyDrawn = [0.0]
    var draws = 0
    var maxHeld: Float = 0

    init() {
        cfg.mode = .smart
        cfg.style.direct = true
        cfg.style.ecoShader = true
        cfg.adaptiveIdleSave = true
    }

    mutating func record(skip: Bool, view: simd_quatf, key: [Double]) {
        if skip {
            precondition(key == keyDrawn, "Skipped a changed screen")
            maxHeld = max(maxHeld, degrees((lastDrawnView!.inverse * view).angle))
        } else {
            draws += 1
            lastDrawnView = view
            keyDrawn = key
        }
    }
}

func compare(_ label: String, updates: Int, frame: (Int) -> (Pose, simd_quatf)) {
    var a = Replay(), b = Replay()
    var maxGap: Float = 0
    var changed = 0
    for i in 0..<1200 {
        let (pose, view) = frame(i)
        let key = [updates == 0 ? 0.0 : Double(1 + i * updates / 120)]
        if key != a.keyDrawn { changed += 1 }
        let skipA = a.baseline(view, key)
        let skipB = b.candidate(view, key, Sample(pose: pose))
        a.record(skip: skipA, view: view, key: key)
        b.record(skip: skipB, view: view, key: key)
        let left = a.lastDrawnView!, right = b.lastDrawnView!
        if left.vector != right.vector {
            maxGap = max(maxGap, degrees((left.inverse * right).angle))
        }
    }
    precondition(changed == 10 * updates)
    precondition(b.maxHeld <= 0.008, "Exceeded the held-view limit")
    print(label.padding(toLength: 12, withPad: " ", startingAt: 0),
          String(format: "%4d %4d %4d %8.6f %8.6f %8.6f",
                 changed, a.draws, b.draws, a.maxHeld, b.maxHeld, maxGap))
}

struct Noise {
    var seed: UInt64 = 0x91684822
    mutating func scalar() -> Float {
        var sum: Float = 0
        for _ in 0..<12 {
            seed = 6364136223846793005 &* seed &+ 1442695040888963407
            sum += Float(seed >> 40) / 16777216
        }
        return sum - 6
    }
    mutating func vector() -> SIMD3<Float> { SIMD3(scalar(), scalar(), scalar()) }
}

func stationary(_ updates: Int) {
    var noise = Noise(), filter = OrientationFilter(), predictor = HeadPredictor()
    var history = [simd_quatf](repeating: identity, count: 64)
    var rate = SIMD3<Float>.zero
    var tick = 0
    let window = Int((Pose.recentWindow * 1000).rounded())
    compare("still \(updates)/s", updates: updates) { i in
        while tick < 1500 + i * 1000 / 120 {
            tick += 1
            let gyro = noise.vector() * radians(0.096)
            let accel = SIMD3<Float>(0, 1, 0) + noise.vector() * 0.0015
            filter.update(gyro: gyro, accel: accel, dt: 0.001)
            predictor.add(gyro: filter.angularVelocity, accel: accel)
            rate += (filter.angularVelocity - rate) * 0.125
            history[tick & 63] = filter.presented
        }
        let recent = Pose.rotationAngle(history[(tick - window) & 63].inverse * filter.presented)
        var pose = Pose(orientation: filter.presented, angularVelocity: rate, hostTime: 0,
                        isStill: filter.isStill, warmedUp: true, recentRotation: recent)
        pose.learned = true
        pose.learnedModel = .hybrid
        pose.features = predictor.features
        return (pose, pose.predicted(to: 0.039).inverse)
    }
}

print("Trial        keys base test heldBase heldTest  viewGap  (angles in degrees)")
stationary(38)
stationary(120)
for speed: Float in [0.02, 0.05, 0.1, 1] {
    compare("pan \(speed)°/s", updates: 0) { i in
        let q = SpatialMath.rotationY(radians(speed * Float(i + 1) / 120))
        let pose = Pose(orientation: q, angularVelocity: SIMD3(0, radians(speed), 0),
                        hostTime: 0, isStill: true, warmedUp: true,
                        recentRotation: radians(speed * Float(Pose.recentWindow)))
        return (pose, q.inverse)
    }
}

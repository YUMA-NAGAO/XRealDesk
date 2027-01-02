// Synthetic offscreen replay of Renderer.encodeDirectEco. No capture, display or IMU required.
import Foundation
import Metal
import simd

let smoke = CommandLine.arguments.contains("--smoke")
let device = MTLCreateSystemDefaultDevice()!, queue = device.makeCommandQueue()!
let fmt: MTLPixelFormat = .bgra8Unorm_srgb
let W = 1920, H = 1080
typealias Uniforms = RendererShaders.DirectUniforms
typealias Panel = RendererShaders.DirectPanel
typealias Grid = RendererShaders.EcoGrid
precondition(MemoryLayout<Uniforms>.stride == MemoryLayout<BaselineShaders.DirectUniforms>.stride &&
             MemoryLayout<Panel>.stride == MemoryLayout<BaselineShaders.DirectPanel>.stride &&
             MemoryLayout<Grid>.stride == MemoryLayout<BaselineShaders.EcoGrid>.stride)

func standard(_ source: String) throws -> MTLRenderPipelineState {
    let lib = try device.makeLibrary(source: source, options: nil)
    let desc = MTLRenderPipelineDescriptor()
    desc.vertexFunction = lib.makeFunction(name: "directEcoVertex")
    desc.fragmentFunction = lib.makeFunction(name: "directEcoFragment")
    desc.colorAttachments[0].pixelFormat = fmt
    return try device.makeRenderPipelineState(descriptor: desc)
}
let baseline = try standard(BaselineShaders.source)
#if SHARPEN
let candidate = try RendererShaders.EcoPipelines(library: device.makeLibrary(source: RendererShaders.source, options: nil),
                                                pixelFormat: fmt)
precondition(candidate.sharpened != nil, "Fixed CAS pipeline unavailable")
precondition(candidate.select(subpixel: 0, sharpen: 0.2, motion: 0) === candidate.sharpened &&
             candidate.select(subpixel: 0, sharpen: 0.2, motion: 1) === candidate.standard)
let patch = "sharpen"
#else
let candidate = try standard(RendererShaders.source)
let patch = "color"
#endif
func pipeline(_ id: Int, _ u: Uniforms) -> MTLRenderPipelineState {
    if id == 0 { return baseline }
    #if SHARPEN
    return candidate.select(subpixel: Int(u.subpixel), sharpen: u.sharpen, motion: u.motion)
    #else
    return candidate
    #endif
}

let layout = ScreenLayout(aspects: [Float(16)/10, Float(16)/9], referenceAspect: Float(16)/9, rows: 1,
                          widthDegrees: 33, gapDegrees: 1.5, curve: 0.55, tiltDegrees: 0, distance: 1.5)
var rng = SplitMix(seed: 3)
func texture(_ w: Int, _ h: Int, cursor: Bool = false, color: Bool = false) -> MTLTexture {
    let row = ((4*w + 255)/256)*256
    let buf = device.makeBuffer(length: row*h, options: .storageModeShared)!
    let px = buf.contents().bindMemory(to: UInt8.self, capacity: row*h)
    for y in 0..<h { for x in 0..<w {
        let i = y*row + 4*x
        let ink = (y/24)%2 == 0 && rng.uniform() < 0.3
        let v: UInt8 = cursor ? 0 : (ink ? 20 : 240)
        px[i] = color ? UInt8(truncatingIfNeeded: rng.next()) : v
        px[i+1] = color ? UInt8(truncatingIfNeeded: rng.next()) : v
        px[i+2] = v
        px[i+3] = !cursor || (x <= y/2 && y < h*3/4) ? 255 : 0
    } }
    let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
    td.storageMode = .shared; td.usage = .shaderRead
    return buf.makeTexture(descriptor: td, offset: 0, bytesPerRow: row)!
}
let text = [texture(1440, 900), texture(1600, 900)]
let cursor = texture(24, 32, cursor: true)
let ld = MTLSamplerDescriptor()
ld.minFilter = .linear; ld.magFilter = .linear; ld.sAddressMode = .clampToZero; ld.tAddressMode = .clampToZero
let lin = device.makeSamplerState(descriptor: ld)!
let mw = 241, mh = 136
let map = device.makeTexture(descriptor: .texture2DDescriptor(pixelFormat: .rg32Float, width: mw, height: mh, mipmapped: false))!
let gridData = (0..<(mw*mh)).map { SIMD2(Float(($0%mw)*8), Float(($0/mw)*8)) }
map.replace(region: MTLRegionMake2D(0,0,mw,mh), mipmapLevel: 0, withBytes: gridData, bytesPerRow: mw*8)
let od = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: fmt, width: W, height: H, mipmapped: false)
od.usage = .renderTarget; od.storageMode = .private
let out = device.makeTexture(descriptor: od)!
let rp = MTLRenderPassDescriptor()
rp.colorAttachments[0].texture = out; rp.colorAttachments[0].loadAction = .clear
rp.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
rp.colorAttachments[0].storeAction = .store

struct Scene {
    let name: String, yaw: Float, motion: Float, focus: Int
}
let left = layout.panels[0], right = layout.panels[1]
let seam = layout.point(arc: (left.arcCenter + left.size.x/2 + right.arcCenter - right.size.x/2)/2, height: 0)
let seamYaw = atan2f(-seam.x, -seam.z)
let scenes = [Scene(name: "Mac-still", yaw: left.yaw, motion: 0, focus: 0),
              Scene(name: "virtual-still", yaw: right.yaw, motion: 0, focus: 1),
              Scene(name: "seam-still", yaw: seamYaw, motion: 0, focus: 0),
              Scene(name: "turning", yaw: seamYaw, motion: 1, focus: 0)]

func finish(_ cb: MTLCommandBuffer) {
    cb.commit(); cb.waitUntilCompleted()
    precondition(cb.status == .completed && cb.error == nil, "Metal failed: \(String(describing: cb.error))")
}

func render(_ id: Int, _ scene: Scene, _ frame: Int, sweep: Float = 0, colors: [MTLTexture]? = nil) -> Double {
    autoreleasepool {
        let input = colors ?? text
        let yaw = scene.yaw + sweep + scene.motion * SpatialMath.radians((Float(frame) - 49.5)*30/120)
        let pitch = colors == nil ? 0 : SpatialMath.radians(Float(frame%21 - 10))
        let view = simd_float4x4(SpatialMath.orientation(yaw: yaw, pitch: pitch).inverse) * simd_float4x4(layout.tiltRotation)
        var u = Uniforms(invView: view.inverse, focal: SIMD2(2697,2711), center: SIMD2(960,547), toCalibrated: SIMD2(1,1),
                         mapSize: SIMD2(Float(mw), Float(mh)), mapStep: 8, lensOn: 1, originX: 0, radius: layout.radius,
                         distance: layout.distance, cornerRadius: 0.018, sharpen: 0.2, quality: 1, panelCount: 2,
                         subpixel: 0, subpixelStrength: 1, frame: Float(frame%64), motion: scene.motion, dither: 1)
        u.scanRows = 1080; u.scanDir = 1; u.scan = SIMD4(0, scene.motion * SpatialMath.radians(30)/120, 0, 0)
        if colors != nil {
            u.motion = [Float(0), 0.5, 0.95, Float(0.95).nextUp, 0.98, 1][frame%6]
            u.sharpen = [Float(0.2), 0, 0.001, Float(0.001).nextUp, 0.5, 1][(frame/6)%6]
            u.subpixel = [Float(0), 0, 1, 2, 3, 4][(frame/36)%6]
            u.white = SIMD4(1, 1 - Float(frame%67)/100, 1 - Float(frame%87)/100, 1)
            u.cornerRadius = Float(frame%25)/1000; u.dither = Float(frame%2)
        }
        var grid = Grid(eyeSize: SIMD2(1920,1080), cell: 24)
        let cb = queue.makeCommandBuffer()!, enc = cb.makeRenderCommandEncoder(descriptor: rp)!
        enc.setRenderPipelineState(pipeline(id, u))
        enc.setVertexSamplerState(lin, index: 1)
        enc.setVertexBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 0)
        enc.setFragmentBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 0)
        enc.setVertexBytes(&grid, length: MemoryLayout<Grid>.stride, index: 3)
        enc.setVertexTexture(map, index: 0); enc.setFragmentTexture(cursor, index: 1)
        for p in layout.panels.reversed() {
            let focus = p.index == scene.focus
            let dim = colors == nil ? (focus ? 0 : Float(0.25)) : Float((frame*17 + p.index*29)%101)/100
            var gp = Panel(arcCenter: p.arcCenter, height: p.height, width: p.size.x, panelHeight: p.size.y,
                           highlight: focus ? 0.9 : 0, dim: dim, hasTexture: colors == nil || frame%13 != 0 || focus ? 1 : 0,
                           hasCursor: focus ? 1 : 0, cursorRect: SIMD4(0.5, 0.5, 0.5 + 24/Float(input[p.index].width), 0.5 + 32/900))
            enc.setVertexBytes(&gp, length: MemoryLayout<Panel>.stride, index: 1)
            enc.setFragmentBytes(&gp, length: MemoryLayout<Panel>.stride, index: 1)
            enc.setFragmentTexture(input[p.index], index: 2)
            enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 162, instanceCount: 45)
        }
        enc.endEncoding(); finish(cb)
        let start = cb.gpuStartTime, end = cb.gpuEndTime
        precondition(start.isFinite && end.isFinite && start > 0 && end > start, "Invalid GPU timestamps")
        return (end - start)*1000
    }
}

func checkPixels(colors: [MTLTexture]? = nil) {
    let bytes = W*H*4
    let buffers = (0...1).map { _ in device.makeBuffer(length: bytes, options: .storageModeShared)! }
    let count = smoke ? 1 : (colors == nil ? 12 : 54)
    for (j, scene) in scenes.enumerated() {
        for i in 0..<count {
            let sweep = SpatialMath.radians(Float((i*7)%13 - 6))
            let frame = colors == nil ? i*5 : j*54 + i
            for id in 0...1 {
                _ = render(id, scene, frame, sweep: sweep, colors: colors)
                autoreleasepool {
                    let cb = queue.makeCommandBuffer()!, blit = cb.makeBlitCommandEncoder()!
                    blit.copy(from: out, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(),
                              sourceSize: MTLSize(width: W, height: H, depth: 1), to: buffers[id], destinationOffset: 0,
                              destinationBytesPerRow: W*4, destinationBytesPerImage: bytes)
                    blit.endEncoding(); finish(cb)
                }
            }
            let a = buffers[0].contents(), b = buffers[1].contents()
            precondition(stride(from: 0, to: bytes, by: 4096).contains { a.load(fromByteOffset: $0, as: UInt8.self) > 25 },
                         "Black output")
            if memcmp(a, b, bytes) != 0 {
                print("FAIL \(scene.name) frame \(frame): different pixels")
                exit(1)
            }
        }
    }
    let n = count * scenes.count
    print("PASS \(colors == nil ? "text" : "color") — \(n) byte-identical pairs, \(n*bytes) bytes")
}

func median(_ values: [Double]) -> Double {
    let s = values.sorted(), n = s.count
    return (s[(n-1)/2] + s[n/2])/2
}

print("\(device.name), A = v1.2.4, B = \(patch), 1920x1080 BGRA8 sRGB offscreen")
checkPixels()
checkPixels(colors: [texture(1440, 900, color: true), texture(1600, 900, color: true)])
if smoke { print("Smoke check only. No timing results."); exit(0) }
print("10 rounds, 100 paired frames per scene per round, GPU timestamps in ms. Negative B-A favors B.")
for scene in scenes {
    var rounds = [[Double]]()
    for r in -1..<10 {
        var times = [[Double](), [Double]()]
        for frame in 0..<(r < 0 ? 20 : 100) {
            let first = [0, 1, 1, 0][frame%4] ^ (r & 1)
            for id in [first, 1-first] { times[id].append(render(id, scene, frame)) }
        }
        if r < 0 { continue }
        let a = times[0].sorted(), b = times[1].sorted()
        rounds.append([a[50], b[50], a[90], b[90]])
        print(String(format: "\(scene.name) %02d p50 %.6f -> %.6f p90 %.6f -> %.6f", r+1, a[50], b[50], a[90], b[90]))
    }
    for k in [0, 2] {
        let delta = rounds.map { $0[k+1] - $0[k] }
        print(String(format: "SUMMARY \(scene.name) \(k == 0 ? "p50" : "p90") %.6f -> %.6f ms, median B-A %.3f us, B faster %d/10",
                     median(rounds.map { $0[k] }), median(rounds.map { $0[k+1] }), median(delta)*1000, delta.filter { $0 < 0 }.count))
    }
}

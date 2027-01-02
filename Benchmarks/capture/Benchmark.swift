// App dependencies outside the sample path. No display is resolved or stream started.
enum Log {
    static func info(_ s: String) {}
    static func error(_ s: String) { fatalError(s) }
}
enum VirtualDisplayManager {
    static func pixelSize(of id: CGDirectDisplayID) -> CGSize? { fatalError("Unexpected display access") }
}

private func footprint() -> Int {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / MemoryLayout<integer_t>.size)
    let status = withUnsafeMutablePointer(to: &info) { ptr in
        ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    precondition(status == KERN_SUCCESS)
    return Int(info.phys_footprint)
}

private func sample(width: Int, fill: Int32) -> CMSampleBuffer {
    var buffer: CVPixelBuffer?
    let attrs = [kCVPixelBufferMetalCompatibilityKey: true, kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
    precondition(CVPixelBufferCreate(nil, width, 900, kCVPixelFormatType_32BGRA, attrs, &buffer) == kCVReturnSuccess)
    let pb = buffer!
    precondition(CVPixelBufferLockBaseAddress(pb, []) == kCVReturnSuccess)
    memset(CVPixelBufferGetBaseAddress(pb), fill, CVPixelBufferGetBytesPerRow(pb) * 900)
    precondition(CVPixelBufferUnlockBaseAddress(pb, []) == kCVReturnSuccess)
    var format: CMVideoFormatDescription?
    precondition(CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pb,
                                                              formatDescriptionOut: &format) == noErr)
    var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 120),
                                    presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
    var out: CMSampleBuffer?
    precondition(CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: pb,
                    formatDescription: format!, sampleTiming: &timing, sampleBufferOut: &out) == noErr)
    return out!
}

private extension DisplayCapture {
    func prepare(_ source: SCStream) {
        control.withLock { c in
            c.wantRunning = true
            #if CANDIDATE
            switchSampleSource(to: source, control: &c)
            #endif
        }
    }

    // Execute on the production sample queue, including any pending reset from stop().
    func replay(_ source: SCStream, width: Int, count: Int, frames: Int, stopped: Bool = false) -> Int {
        queue.sync {
            autoreleasepool {
                let pool = (0..<count).map { sample(width: width, fill: Int32($0 + 1)) }
                var hits = 0
                for i in 0..<frames {
                    let buffer = pool[i % count]
                    let pb = CMSampleBufferGetImageBuffer(buffer)!
                    let id = IOSurfaceGetID(CVPixelBufferGetIOSurface(pb)!.takeUnretainedValue())
                    #if CANDIDATE
                    let previous = texCache.first { $0.id == id }?.texture
                    #else
                    let previous = texCache[id]
                    #endif
                    stream(source, didOutputSampleBuffer: buffer, of: .screen)
                    precondition(texCache.count <= 10)
                    if stopped {
                        precondition(latestFrame == nil)
                    } else {
                        let texture = latestFrame!.gammaTexture
                        precondition(IOSurfaceGetID(texture.iosurface!) == id && texture.width == width)
                        if texture === previous { hits += 1 }
                    }
                }
                return hits
            }
        }
    }

    var retained: (slots: Int, bytes: Int) {
        queue.sync {
            #if CANDIDATE
            let textures = texCache.map { $0.texture }
            #else
            let textures = texCache.values
            #endif
            return (textures.count, textures.reduce(0) { $0 + IOSurfaceGetAllocSize($1.iosurface!) })
        }
    }
}

@main
private enum Benchmark {
    static func main() {
        #if CANDIDATE
        let candidate = true
        #else
        let candidate = false
        #endif
        guard let device = MTLCreateSystemDefaultDevice() else { fatalError("Metal device required") }
        let source = SCStream(filter: SCContentFilter(), configuration: SCStreamConfiguration(), delegate: nil)
        let captures = [0, 1].map { index in
            let c = DisplayCapture(displayID: 0, index: index, device: device, refreshRate: 120, queueDepth: 3)
            c.prepare(source)
            return c
        }
        let initial = footprint()
        func report(_ stage: String, slots: Int, hits: Int, samples: Int) {
            let values = captures.map { $0.retained }
            let total = values[0].slots + values[1].slots
            precondition(total == slots, "Unexpected retained surface count at " + stage)
            let bytes = values[0].bytes + values[1].bytes
            usleep(5_000)
            print("\(candidate ? "candidate" : "base"),\(stage),\(total),\(bytes),\(footprint() - initial),\(hits),\(samples)")
        }
        for (round, stage) in ["steady", "replacement_1", "replacement_2"].enumerated() {
            let hits = captures[0].replay(source, width: 1440, count: 3, frames: 120)
                     + captures[1].replay(source, width: 1600, count: 3, frames: 120)
            precondition(hits == 234)
            report(stage, slots: candidate ? 6 : 6 * (round + 1), hits: hits, samples: 240)
        }
        captures.forEach { $0.stop() }
        report("stopped", slots: 0, hits: 0, samples: 0)
        for (index, width) in [1440, 1600].enumerated() {
            _ = captures[index].replay(source, width: width, count: 3, frames: 3, stopped: true)
        }
        report("late_after_stop", slots: candidate ? 0 : 6, hits: 0, samples: 6)

        // Start each limit test with empty caches. The other display stays stopped.
        captures.forEach { $0.stop() }
        for count in [10, 11] {
            let c = captures[0]
            c.prepare(source)
            let hits = c.replay(source, width: 1440, count: count, frames: 1200)
            precondition(hits == (candidate && count == 10 ? 1190 : 0))
            report("cycle_\(count)", slots: 10, hits: hits, samples: 1200)
            c.stop()
        }
    }
}

# Capture cache replay

Run on macOS 14 or later with a Metal device and a Swift toolchain that can build XRealDesk. Use a v1.2.4 checkout first and a checkout with the capture-cache patch second. To isolate the change, keep other files identical. Use a separate output directory outside both checkouts.

```sh
bash Benchmarks/capture/run.sh ./v1.2.4 ./capture-change ./capture-output
```

The script appends the test extension to a copy of each checkout's `ScreenCapturer.swift` and compiles it with that checkout's `TypingLatency.swift` using `swiftc -O -whole-module-optimization`. Build files and `results.csv` stay in the output directory. The benchmark calls the actual sample callback on its serial queue with synthetic BGRA buffers backed by real IOSurfaces. It never starts a stream, reads a display or launches the app.

| Scenario | v1.2.4 | Capture change |
| --- | ---: | ---: |
| Stable pools, two displays | 6 surfaces | 6 surfaces |
| One same-size replacement per display | 12 | 6 |
| Two same-size replacements per display | 18 | 6 |
| Normal stop | 0 | 0 |
| Three late samples per display after stop | 6 | 0 |
| Ten surfaces cycling on one display | 0/1200 hits | 1190/1200 hits |
| Eleven surfaces cycling on one display | 0/1200 hits | 0/1200 hits |

The first three stages each deliver 120 samples per display at 1440×900 and 1600×900, with a fresh pool of three surfaces each. Both variants must reuse the same Metal texture on 234 of 240 samples per stage. The limit tests start with empty caches and check that no callback leaves more than ten entries per display.

`retained_bytes` sums `IOSurfaceGetAllocSize` for cached textures after releasing the synthetic pool. `footprint_delta_bytes` measures each process's physical footprint relative to its own starting value. Allocator overhead and OS accounting can vary. The slot counts and hit counts are checked, while the byte measurements are reported. These scenarios measure retained storage after each stage. They do not establish how often live pools change or how much memory a running desktop will save.

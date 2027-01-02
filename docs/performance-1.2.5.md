# What changed in XRealDesk 1.2.5

[Version 1.2.5](https://github.com/YUMA-NAGAO/XRealDesk/releases/tag/v1.2.5) already contains these optimizations. The four branches below each start at [v1.2.4](https://github.com/YUMA-NAGAO/XRealDesk/tree/v1.2.4) and contain one change with its measurements in the commit message. Use them for review. There is no need to merge them into 1.2.5.

| Change against v1.2.4 | Isolated test on Apple M1 | Result | Review branch |
| --- | --- | --- | --- |
| [Release stale capture textures](https://github.com/YUMA-NAGAO/XRealDesk/commit/d6ee8771e58a80854ae5c189ea48b721d785c4fe) | Two displays after two same-size buffer pool replacements | 94.35 → 31.45 MiB of cached surfaces | [`perf/125-capture-cache`](https://github.com/YUMA-NAGAO/XRealDesk/tree/perf/125-capture-cache) |
| [Derive Eco color gains from draw uniforms](https://github.com/YUMA-NAGAO/XRealDesk/commit/4345e715f34850db7f4ffee4e3cde1cbe076aae8) | Offscreen GPU time across three stationary views and one turn | Median p50 change −9.93%, faster in 79/80 rounds | [`perf/125-eco-color`](https://github.com/YUMA-NAGAO/XRealDesk/tree/perf/125-eco-color) |
| [Specialize Eco sharpening](https://github.com/YUMA-NAGAO/XRealDesk/commit/c9aa19b12e4aa6e877093f2e2be5f9e851b958eb) | Offscreen GPU time with sharpening active, three stationary views | Median p50 change −2.51%, faster in 55/60 rounds | [`perf/125-eco-sharpen`](https://github.com/YUMA-NAGAO/XRealDesk/tree/perf/125-eco-sharpen) |
| [Reuse the still view in 120 Hz Eco](https://github.com/YUMA-NAGAO/XRealDesk/commit/b4c6877e00f5a4be20498050800594cb0aa330ab) | 10 seconds with 38 screen changes per second | 1,119 → 415 requested draws, all 380 updates drawn | [`perf/125-still-view`](https://github.com/YUMA-NAGAO/XRealDesk/tree/perf/125-still-view) |

[Reproduce the benchmarks](https://github.com/YUMA-NAGAO/XRealDesk/tree/5b682d7352e66a21ec9876735dfe7b54d82945dc/Benchmarks) · [View the individual runs](https://github.com/YUMA-NAGAO/XRealDesk/tree/5b682d7352e66a21ec9876735dfe7b54d82945dc/Benchmarks/results)

## Interpreting the results

- **Capture memory** measures the storage behind cached textures. With stable pools, both versions retained six surfaces totaling 31.45 MiB. The difference appeared after replacements, when the original cache retained 18 surfaces and the new one retained six. Expiration runs every 32 samples. Both caches can still miss every frame with 11 rotating surfaces on one display. The test cannot predict total app memory or how often the pools will change in use.
- **GPU time** comes from 1920×1080 Metal renders of synthetic content. Each round used 100 matched frame pairs with alternating order. We computed the percentage change in median GPU time within each round, then took the median of those changes across two runs. Each run compared 264 frame pairs byte for byte per patch. All matched. The sharpening patch uses the standard shader during the turn. Turning showed no consistent benefit and p90 increased by 3.26%. The virtual display also showed a 1.60% increase in stationary p90 with sharpening.
- **Draw count** comes from replaying a stationary pose with sensor noise and Adaptive Idle-Save enabled. The change allows a difference of up to 0.008° from the last successful draw. With 120 screen changes per second, both versions requested 1,200 draws. Skipping redraws saves work only when the view and content allow it.

These tests isolate different costs. Their results cannot be added together or read as changes in overall GPU utilization, frame rate or power draw.

## Scope and validation

The existing upstream pull requests cover [prediction horizons](https://github.com/PlunderStruck/XRealDesk/pull/1), [predictor scratch arrays](https://github.com/PlunderStruck/XRealDesk/pull/2), [gamma texture storage](https://github.com/PlunderStruck/XRealDesk/pull/3) and [nearby screen indices](https://github.com/PlunderStruck/XRealDesk/pull/4). None of those changes appear in these four diffs. The Eco renderer and direct IOSurface cache belong to this fork. The diffs also exclude Mission Control fixes, packaging and version changes.

Each branch passed a release build and `xrcheck` (831 checks each, 836 for sharpening). The four patches applied in all 24 orders with the same result. The combined build passed 836 checks. Adding the fork equivalents of upstream PRs 3 and 4 reproduced `Sources` and `Tests` in [the last performance commit before the Mission Control fixes](https://github.com/YUMA-NAGAO/XRealDesk/commit/c61c82f).

# XRealDesk 1.2.5 isolated benchmarks

Each test compares the fork's `v1.2.4` code with exactly one change. The capture and GPU tests provide their own image buffers. The still-view replay supplies synthetic head poses and screen updates. The tests do not start XRealDesk, connect to a headset or record the desktop.

## Set up

Use an Apple silicon Mac with macOS 14 or later, Swift and the macOS SDK. The GPU and capture tests need Metal. Run the following commands in a new working directory. Each source checkout is pinned to the commit that was measured.

```sh
git clone --branch bench/125-reproduction https://github.com/YUMA-NAGAO/XRealDesk.git review
cd review
git worktree add --detach ../base 29f2cf7c58df2a0a23b43b3b03f74682517af875
git worktree add --detach ../capture d6ee8771e58a80854ae5c189ea48b721d785c4fe
git worktree add --detach ../sharpen c9aa19b12e4aa6e877093f2e2be5f9e851b958eb
git worktree add --detach ../color 4345e715f34850db7f4ffee4e3cde1cbe076aae8
git worktree add --detach ../still b4c6877e00f5a4be20498050800594cb0aa330ab
```

## Reproduce the checks

Run each test separately with other GPU workloads as quiet as possible. Run the scripts from the root of `review`. Give each run a fresh output directory.

```sh
bash Benchmarks/capture/run.sh ../base ../capture .build/replay/capture
swift build --package-path ../still -c release --target XRCore -j 3
bash Benchmarks/still/run.sh ../base ../still .build/replay/still
bash Benchmarks/gpu/run.sh ../base ../color .build/replay/color
bash Benchmarks/gpu/run.sh ../base ../sharpen .build/replay/sharpen
.build/replay/sharpen/eco > .build/replay/sharpen/repeat.txt
.build/replay/color/eco > .build/replay/color/repeat.txt
```

The last two commands repeat the GPU comparisons in reverse order with the same binaries. Each GPU launch checks for identical output before timing. Pass `--smoke` to a GPU script for a shorter check without timings.

## Recorded results

These runs used an Apple M1, macOS 15.8.3 and Swift 6.2.4. Each patch has its own baseline measurement. Expect timings and process memory to vary.

| Test and method | What changed in this replay | Output |
| --- | --- | --- |
| [Capture cache](capture/) | After two buffer pool replacements, the number of cached surfaces fell from 18 to 6. Steady pools held six either way. | [CSV](results/capture.csv) |
| [Still view](still/) | With 380 screen changes in 10 seconds, requested draws fell from 1,119 to 415. Both versions drew every changed screen. | [All six traces](results/still.txt) |
| [Eco color](gpu/) | GPU p50 was lower in 79 of 80 rounds across four scenes. | [Run 1](results/color-1.txt) · [Run 2](results/color-2.txt) |
| [Eco sharpening](gpu/) | GPU p50 was lower in 55 of 60 stationary rounds. Turning used the standard shader. | [Run 1](results/sharpen-1.txt) · [Run 2](results/sharpen-2.txt) |

### GPU results by scene

Each run has ten rounds per scene with 100 matched frame pairs per round. For each percentile, compute `100 × (B / A − 1)` separately for every round using the times in the linked logs. The table reports the median of those percentages across both runs. Negative values mean shorter GPU times. The stationary summary pools all 60 rounds across the first three scenes. The overall summary pools all 80. These are paired comparisons because the GPU clock and other workloads can vary between rounds.

| Patch | Scene | p50 change | p90 change | Rounds with lower p50 |
| --- | --- | ---: | ---: | ---: |
| Color | Mac panel, still | -8.54% | -17.54% | 20/20 |
| Color | Virtual panel, still | -9.07% | -12.59% | 19/20 |
| Color | Between panels, still | -13.90% | -10.99% | 20/20 |
| Color | Turning | -10.04% | -14.42% | 20/20 |
| Color | All stationary | -9.55% | -13.47% | 59/60 |
| Color | All scenes | -9.93% | -13.47% | 79/80 |
| Sharpening | Mac panel, still | -2.26% | -1.60% | 19/20 |
| Sharpening | Virtual panel, still | -4.14% | 1.60% | 19/20 |
| Sharpening | Between panels, still | -2.50% | -2.65% | 17/20 |
| Sharpening | Turning | -0.14% | 3.26% | 12/20 |
| Sharpening | All stationary | -2.51% | -1.33% | 55/60 |
| Sharpening | All scenes | -2.37% | -0.15% | 67/80 |

The sharpening result applies to the stationary, active-filter path. Its virtual-panel p90 increased by 1.60%. The turning control increased by 3.26% at p90 and showed little difference at p50. Both changes produced byte-identical results for the 48 text and 216 color frames tested in each run. This offscreen comparison does not measure end-to-end latency or power.

### Build and check an individual change

Use the same commands for each of `../base`, `../capture`, `../still`, `../color` and `../sharpen`.

```sh
(cd ../sharpen && swift build -c release -j 3 && .build/release/xrcheck testdata/air2pro-calibration.json)
```

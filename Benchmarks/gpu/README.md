# Eco GPU comparison

Compare one independent shader patch with XRealDesk v1.2.4 on a Mac with Metal and the Swift command-line tools. Supply two trusted source checkouts and a separate scratch directory for each run. The script compiles their Swift sources, including local edits, and writes the binary, generated files, caches and `results.txt` to the output directory.

```sh
bash Benchmarks/gpu/run.sh ../v1.2.4 ../eco-color .build/eco-color
bash Benchmarks/gpu/run.sh ../v1.2.4 ../eco-sharpen .build/eco-sharpen
```

Append `--smoke` for eight frame comparisons without timing. Run the full comparisons separately with other GPU workloads idle.

Both versions render the same synthetic 1440×900 and 1600×900 linear textures into a 1920×1080 BGRA8 sRGB target. The scene uses a 33° reference width, 1.5° gap, 0.55 curve, identity lens map, cursor, dithering and scan compensation. The timing pass uses 0.2 sharpening, no subpixel rendering and 0.25 background dimming. The sharpening candidate uses its own pipeline selector, including the fallback when turning.

A full run compares 48 text frames and 216 color frames byte for byte before timing. The color sweep varies motion, pitch, sharpening, subpixel mode, white balance, dimming, corner radius, dithering and texture availability. A mismatch stops the run.

Each scene gets 20 warm-up pairs and 10 rounds of 100 matched pairs. Order cycles through AB BA BA AB and reverses each round. The first three scenes are stationary. The fourth turns across the seam at 30°/s in steps of 1/120 s. Timings use Metal command-buffer timestamps and exclude readback. They measure offscreen GPU time, without display pacing, live capture or tracking.

Each summary reports the medians of the two series of round percentiles (sorted indices 50 and 90, zero based) and the median of the 10 paired differences. Negative B−A means the patch was faster. These measurements do not establish power consumption or displayed frame rate.

# Still-view replay

Compare the 120 Hz Eco redraw decision in v1.2.4 with the same checkout plus
the still-view change. Run from the benchmarks checkout on macOS 14+ with
Swift 5.10+ and two local source trees.

```sh
base=../v1.2.4
still=../still
out=.build/still-replay
swift build --package-path "$still" -c release --target XRCore
bash Benchmarks/still/run.sh "$base" "$still" "$out"
```

To reuse an existing XRCore release build, skip the build command and pass its
directory (containing `Modules/` and `XRCore.build/`) as the fourth argument.
Both sides link the same XRCore. The script extracts both redraw decisions
from `Compositor.swift` into `$out/decisions.swift`, compiles them with `-O`,
and writes `$out/results.txt`. No glasses or screen recording are needed.

Each row covers 1,200 callbacks over 10 seconds in Smart mode. A changed screen
increments one key. All other key fields stay fixed and every requested draw
succeeds. The replay checks that every changed key draws and that the candidate
holds a view at most 0.008° from the requested orientation.

- **Still** feeds seeded 1 kHz noise through XRCore's orientation filter and
  hybrid predictor after 1.5 seconds of warmup. Gyro noise is 0.096°/s per axis,
  acceleration noise is 0.0015 g, and prediction looks ahead 39 ms. The same
  trace runs with 38 and 120 screen updates per second.
- **Pan** supplies constant yaw directly with a static screen and the still
  flag set to exercise slow motion. Each run starts with the identity view drawn.

`keys` counts screen changes. `base` and `test` count draws. `heldBase` and
`heldTest` are the largest angular errors against the current target. `viewGap`
is the largest angle between the two displayed orientations. These synthetic
counts isolate redraw decisions. They do not measure GPU time, power or actual
presentation on a headset.

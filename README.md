<p align="center"><img src="docs/readme-banner.png" width="100%" alt="XRealDesk · Your Mac screens, in your glasses."></p>

## XRealDesk 1.2.6

**[Download the macOS app](https://github.com/YUMA-NAGAO/XRealDesk/releases/download/v1.2.6/XRealDesk-1.2.6-macOS-arm64.dmg)** · Apple silicon, macOS 14 or later · [Release notes and SHA-256](https://github.com/YUMA-NAGAO/XRealDesk/releases/tag/v1.2.6)

Quit XRealDesk, open the disk image, drag XRealDesk to Applications and launch it from there. Allow Screen Recording to show the displays in your glasses. Accessibility enables window restoration and focus changes.

The download is ad-hoc signed and has no Apple notarization. macOS may block it on first launch. See [Apple’s guidance](https://support.apple.com/102445). If you use your own signing key, [update from source](#install-from-source) on the same Mac to keep that identity.

This fork of [PlunderStruck/XRealDesk](https://github.com/PlunderStruck/XRealDesk) includes the Mac display in the workspace by default. It also includes the M1 Eco rendering changes and a fix for Mission Control and Launchpad.

Version 1.2.6 adds an optional Mission Control layout that preserves the position of every screen. If ScreenCaptureKit temporarily loses a display and the initial retries run out, XRealDesk also checks for its return at intervals of at least eight seconds while capture is requested.

Version 1.2.5 makes fewer temporary memory allocations per frame when checking screen positions and preparing textures. **120Hz Eco** settings and image quality are unchanged.
With Adaptive Idle-Save, 120Hz Eco can reuse the last frame while your head is still and the view has shifted by at most 0.008°, but always redraws when screen content changes.
Eco can use a dedicated GPU shader when sharpening is guaranteed to run, with the standard shader as a fallback.
When capture buffers change at the same resolution, the texture cache releases its references to unused surfaces from the old buffers.

[Review four isolated 1.2.5 changes and reproduce the benchmarks](docs/performance-1.2.5.md)

Version 1.2.4 speeds up **Subpixel text** at maximum **Strength**. The standard renderer samples three positions per pixel instead of five because the outer two have zero weight. Lower strengths, Eco rendering and default settings are unchanged.

### Mission Control and Launchpad

- Leave the Dock where you like it. XRealDesk places its glasses output on the opposite side of the desktop without changing macOS preferences.
- Open Mission Control with **Control + ↑** or your usual gesture. By default, the glasses center one display, including the Spaces bar. Move the pointer to another display to change which one you see.
- To keep your usual arrangement, enable **Settings → Screens → Layout → Keep screen layout in Mission Control**. Each display shows its own overview. Turn your head to look around and move the pointer to select a window. The screens keep their usual size, so some can be outside your current field of view. **Control + Option + 1**, **2** or **3** brings a specific screen forward.
- While this option is active, turning your head leaves the pointer alone. Smart and Follow stop automatically shifting the workspace until you close the overview. A single screen, Locked mode, missing head tracking or incomplete Mission Control coverage uses the centered view.
- On macOS versions with Launchpad, open it as usual. The glasses center the display containing the app grid. Close either overview to return to the normal layout.

Mission Control uses an independent render timer at up to 60 Hz while the overview is visible. Closing the overview reconnects the renderer to the glasses’ refresh rate.

Detection uses full-screen Dock window layers observed on macOS 15. It depends on how macOS draws these views and may need updates on other versions. The placement tests cover all four edges, including a simulated top Dock.

## Install from source

Use Xcode with the macOS SDK. Run these commands from the root of the source checkout.

```sh
bash scripts/make-signing-cert.sh  # once, on the Mac you build on
swift build -c release
.build/release/xrcheck testdata/air2pro-calibration.json
bash scripts/build-app.sh --install
```

For updates, run `bash scripts/build-app.sh --install` from the trusted, updated source on the same Mac. This verifies the signature before replacing XRealDesk, then opens the app. A kit built on that Mac with `--zip` uses the same check.

The optional one-time setup creates a non-exportable code-signing key in your login keychain. Switching from an ad-hoc build to this identity may require one new Screen Recording and Accessibility approval. Keep the key and bundle identifier unchanged across updates. If a build would change a certificate-signed installation’s identity, the installer stops. It does not sign downloaded binaries or change system trust. macOS can still request confirmation under its own privacy policies.

Use kits only for your own local builds. An initial install without a local identity can verify bundle integrity but cannot authenticate the publisher. These local kits are not Developer ID releases. If macOS blocks a downloaded kit, build from trusted source locally. The installer preserves Gatekeeper protections and moves replaced versions to the Trash for recovery.

> [!TIP]
> Plug in your glasses. Keep the Mac as the main display. If the Mac is mirroring the glasses, quit and reopen XRealDesk. If the screens still mirror each other, choose **Extended display** for the glasses in System Settings → Displays.
>
> Allow **Screen Recording** when prompted so XRealDesk can display your windows.

## Your first workspace

- **Move a window between displays.** With **Include Mac screen** enabled, one screen shows your Mac and two screens add a virtual display. Check the arrangement under **Settings → Screens**.
- **Accessibility (optional).** Allow it during setup if you want XRealDesk to restore window positions and focus the window you look at.
- **Choose a layout.** Click the glasses icon in the menu bar or press **Control + Option + X**. Pick a single wide display, a row of screens, or a grid. Click a screen in the 3D view to bring it in front of you.
- **Recenter.** Look straight ahead and press **Control + Option + R**. Reopen the setup assistant from the wand in the control panel to adjust alignment.
- **Disconnect.** When you quit or unplug the glasses, macOS moves the windows back to your Mac. XRealDesk restores mirroring when it quits.

### How the screens move

| Mode | What you see when you turn your head |
| --- | --- |
| Anchored | Screens stay where you placed them. Look left or right to read another display. |
| Smart | Screens stay put while you look around. Look past the outer edge and the group glides after you. |
| Follow | The selected screen follows you. Press **Control + Option + ← / →** to switch screens. |
| Locked | The workspace moves with your head, like a mirrored display. |

<details>
<summary><strong>More control panel settings</strong></summary>

- **3D view** of your setup: the screens on their curve around you, the one you're looking at glowing, and
  what the glasses show right now (the dashed frame). Click a screen to bring it in front of you.
- **Presets:** Single, Dual, Triple, Wide (one 32:9 curved screen), Quad (2×2), Six (3×2)
- **Screens / rows**, **Size**, **Curve** (flat wall to wrapped around you), **Height**, **Brightness**
- **Stability:** screens ignore head wobble smaller than this (typing, breathing, pulse), so they're rock-steady while you work. Real head turns are never slowed down.
- **Tilt:** rotates the picture clockwise or counter-clockwise if the glasses sit crooked on your face.
- **Cursor follows gaze:** look at another screen and the cursor jumps there, back to where you left it on that screen. **The keyboard follows too:** once you've settled on the screen (about half a second) and aren't mid-typing, the window you last used there gets focus, so you can look and start typing.
- **Windows stay put:** XRealDesk remembers which windows are on which glasses screen and puts them back after a restart, unplugging, sleep or a resolution change. Windows you drag off the glasses yourself are forgotten.
- **Taking the glasses off:** the glasses' wear sensor tells XRealDesk. It pauses right away (no GPU work), and
  after 10 seconds (Settings → General) moves your windows to the Mac. Put the glasses back on and everything
  returns to where it was, recentered in front of you.

Settings has a **Use recommended settings** button (Smart mode, 120 Hz, best picture and tracking) that
leaves your layout alone.

</details>

### Keyboard shortcuts

| Keys | Action |
|---|---|
| ⌃⌥X | Open the control panel |
| ⌃⌥R | Recenter |
| ⌃⌥← / ⌃⌥→ | Bring the previous / next screen in front of you |
| ⌃⌥F | Cycle mode (anchored → smart → follow → locked) |
| ⌃⌥, / ⌃⌥. | Tilt the picture counter-clockwise / clockwise |
| ⌃⌥= / ⌃⌥- | Bigger / smaller screens |
| ⌃⌥↑ / ⌃⌥↓ | Raise / lower screens |
| ⌃⌥[ / ⌃⌥] | Less / more curve |
| ⌃⌥G | Toggle cursor-follows-gaze |

### Picture quality

- **Lens correction** (Settings → Look, on by default): your glasses carry a factory map of their lens distortion (up to ~20 px at the corners). XRealDesk warps the image through it, so content sits exactly where the optics expect all the way to the edges, and stays world-locked there, not just in the middle.
- **Render quality**: screens are rendered at 1×, 1.5× or 2× (Ultra, the default) with bicubic filtering, then scaled onto the glasses. Ultra measured ~10% crisper text edges than 1× and uses ~2 ms of GPU per frame on an M4 Pro.

### Getting the sharpest text

The Air 2 Pro shows about 49 pixels per degree (1920 px across ~39°). A 1600×900 screen at 33° maps
one screen pixel to one glasses pixel, which is the default. In Settings, **Sharpest size for this
resolution** computes this for any resolution. **HiDPI** renders each screen at 2× and filters it down,
which gives the smoothest text at some GPU cost. **Text sharpening** helps when screens are scaled.

## Compatibility

| What you need | Compatibility |
| --- | --- |
| Mac | macOS 14 or later, Apple silicon or Intel with Metal graphics |
| Glasses | XREAL Air, Air 2, Air 2 Pro (tested), or Air 2 Ultra. The One and One Pro use a different protocol and are unsupported. |
| Connection | A USB-C port and cable that carry video |

## Troubleshooting

- **The glasses show my laptop screen, squashed.** That's macOS mirroring, and the app isn't running. Launch XRealDesk.
- **"Glasses display not detected".** The cable or port isn't carrying video. Use a USB-C port directly on the Mac and the glasses' own cable.
- **Screens are black or show a grid.** Screen Recording permission is missing, or macOS needs a relaunch after granting it (Settings has a Relaunch button).
- **Screens drift slowly.** Press ⌃⌥R. Drift correction learns your headset's gyro bias whenever you hold still, and remembers it per headset.
- **The picture split in two / went to 60 Hz.** Holding brightness-up for ~3 s puts the glasses in their
  side-by-side 3D mode. XRealDesk keeps working and shows the same flat picture to both eyes, but 2D
  runs at 120 Hz and feels smoother. Hold the button again to go back. (Per-eye depth exists as an
  experiment, `com.xrealdesk.set depth=1`; with rotation-only tracking it felt warpy on head turns.)
- **Screens lag or overshoot when you turn fast.** Adjust **Prediction** in Settings → Tracking.
- **Log:** ~/Library/Logs/XRealDesk.log (menu → Show Log). **Save Glasses Snapshot** writes what the glasses show to ~/Library/Logs/XRealDesk/snapshot.png.

## How it works

| Part | File |
|---|---|
| XREAL USB HID protocol (IMU stream, factory calibration download, MCU) | `Sources/XRCore/XRealProtocol.swift`, `GlassesHIDService.swift` |
| Sensor fusion: 1 kHz gyro integration, gravity correction, online gyro-bias learning, gated gyro-bias learning | `Sources/XRCore/OrientationFilter.swift` |
| Curved layout geometry, gaze hit-testing, projection from the glasses' factory intrinsics | `Sources/XRCore/SpatialMath.swift` |
| Virtual monitors (CoreGraphics `CGVirtualDisplay`) | `Sources/XRealDesk/VirtualDisplays.swift` |
| Mirroring → extended, display arrangement | `Sources/XRealDesk/DisplayConfigurator.swift` |
| Zero-copy capture (ScreenCaptureKit → IOSurface → Metal) | `Sources/XRealDesk/ScreenCapturer.swift` |
| Rendering in one pass: each glasses pixel is traced through the factory lens map onto the curved screen wall and filtered once (Catmull-Rom, gamma-correct), on a real-time render thread with pose prediction | `Sources/XRealDesk/Renderer.swift`, `Compositor.swift` |
| Display arrangement planning (checked over 1440 layouts) | `Sources/XRCore/Arrangement.swift` |

The IMU protocol comes from the community reverse-engineering in
[nrealAirLinuxDriver](https://gitlab.com/TheJackiMonster/nrealAirLinuxDriver). XRealDesk talks to the glasses directly and doesn't need the XREAL SDK or any driver.

## Testing the overview renderer

We tested 1.2.6 on an M1 MacBook Air with XREAL Air, macOS 15.8.3, 120Hz Eco and the Dock on the left. With the new option enabled, each screen retained its own overview in both two- and three-screen layouts. We checked the glasses output, moved the pointer between screens and selected a test window on the rightmost screen. After holding Mission Control open for over 15 seconds, we observed the normal view again about half a second after closing it in both layouts. Launchpad remained centered. These checks used Control + ↑ and the system Launchpad app. The Metal test used simulated head motion.

We tested 1.2.3 on macOS 15 with XREAL Air glasses and the Dock on the left. Mission Control and Launchpad appeared in the glasses with the pointer on either the Mac or a virtual display. After Mission Control stayed open for about 15 seconds, the normal view returned within a second of closing it.

A second build with a different build number and the same local signing key retained both Screen Recording and Accessibility access. To check update compatibility on your Mac, run `bash scripts/check-local-signing.sh` after building a locally signed app. The script tests copies in a temporary folder.

Run `bash scripts/check-overview.sh` from a logged-in macOS session. It opens a small temporary Metal window with synthetic content. It checks transitions between normal rendering, Mission Control and Launchpad, including missing drawables and shutdown during a pending frame. It leaves the installed app and screen recording permissions untouched.

For a hardware check, put a distinct window on each display. Open Mission Control for at least ten seconds. With the layout option enabled, check that turning your head reveals each display's own windows and moving the pointer alone leaves the view in place. Select a window, then reopen and dismiss the overview. Repeat with two and three displays. With the option disabled, verify that the centered view follows the pointer. Check that Launchpad stays centered in both modes.

Run `bash scripts/check-capture-recovery.sh` to simulate a display disappearing and returning, including sleep, permission loss, concurrent checks and shutdown during recovery.

## Development commands

```sh
swift build                                  # debug build
swift run xrcheck testdata/air2pro-calibration.json   # self-checks, plus adversarial robustness checks:
                                             # 200k corrupt USB reports, corrupt calibration blobs, NaN/absurd
                                             # sensor data, 5040 layouts, 1440 display arrangements
swift run xrcheck live 20                    # stream live head tracking from connected glasses
.build/release/xrcheck gpubench              # benchmark GPU rendering after swift build -c release
.build/debug/XRealDesk --preview             # render into a window instead of the glasses
```

## Credits

- XREAL Air USB protocol: community reverse-engineering in [nrealAirLinuxDriver](https://gitlab.com/TheJackiMonster/nrealAirLinuxDriver) (thejackimonster, wheaney).
- Private `CGVirtualDisplay` declarations: originally by Khaos Tian, as used in [DeskPad](https://github.com/Stengo/DeskPad).

## License

MIT, see [LICENSE](LICENSE).

XRealDesk is an independent open-source project unaffiliated with XREAL. “XREAL” and “Air” are trademarks of their owner.

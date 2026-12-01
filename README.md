
# MacFrameGen

**GTA 6 at 60 fps on a Mac, from a 30 fps console, with a $25 capture card.**

https://github.com/user-attachments/assets/30caf645-6268-4b8b-a764-bce7f4133b9e

*Left: what the console sends. Right: the same footage with a generated frame between each pair, slowed to half
speed so the difference is easy to see. The right side was made from a recording with the offline tool in
[Research](Research), which uses the same interpolator as the app. It is not a screen capture of the app running
live.*

GTA 6 runs at 30 fps on console. On Windows there is a growing pile of tools that use NVIDIA and AMD hardware to
smooth it out. If you own a MacBook Pro you have had nothing, even though the Mac already ships with everything
needed: Apple's own low-latency frame interpolator and the MetalFX upscaler.

MacFrameGen is frame generation for the Mac, 30 fps to 60 fps (or 120 fps at 720p), for a console plugged into a
capture card.
It puts those two pieces together. Plug your console into a USB capture card, plug the card into your Mac, and the
app shows the game with a generated frame between every pair of real ones: 30 fps in, 60 fps on screen.

- No extra GPU, no drivers, no kernel extensions. Apple frameworks only.
- Works with any 30 fps console game, not only GTA 6. That is just the one it was built for.
- Light: under one CPU core on the Mac it was measured on.

> Not affiliated with Rockstar Games, Apple, Microsoft or Sony. This is a hobby project.

## What it does, measured

Everything below was measured on one setup: a MacBook Pro (M5 Pro), macOS 27, an Xbox Series S running GTA 6, and
a $25 USB 3 capture card sending uncompressed 1080p at 60 Hz. Nothing here is a claim about other hardware.

| | Measured |
|---|---|
| Frames reaching the screen | 59.7 to 59.9 a second, from 30 real ones |
| Evenness of those frames | spacing varies by 1.5 to 2 ms around the ideal 16.7 ms |
| Time to generate one frame | 9 ms |
| Time to upscale a pair of frames to the MacBook's screen | 3 to 5 ms |
| Delay added by frame generation | about 30 ms, compared with showing the card's picture directly |
| System load | 70 to 79% of one CPU core, 383 MB of memory; the Mac's GPU was about 30% busy overall |

The frame counts and spacing were measured by recording the app's own window as the display shows it, not by
counting what the app believes it sent. Method and raw figures are in [docs/MEASUREMENTS.md](docs/MEASUREMENTS.md).

**The trade-off is input delay.** Interpolation has to hold each real frame back until the frame before it has
been shown. That costs about 30 ms on top of the capture card's own delay, and you can feel it. In a slow-paced
30 fps game the smoothness is worth far more than the delay costs; in anything twitchy it will not be. Full
button-to-screen delay has not been measured yet.

## What you need

- A Mac with Apple silicon running **macOS 26 or later**. Apple's frame interpolator does not exist before that.
  On macOS 26.6 the interpolator takes at most 1280x720 at a time, so the app generates 1080p in four tiles
  (see [A second setup](#a-second-setup-m4-macos-266-ps5)).
- A **USB capture card** that offers **1080p at 60 fps, uncompressed**. Many cheap USB 3 cards do. Cards that
  only offer 60 fps as compressed video (MJPEG) will work but add delay.
- An HDMI cable from the console to the card.
- Xcode's command-line tools, to build the app: `xcode-select --install`.

This was built for one setup and has since been run on a second. See [What has been tested](#what-has-been-tested).

## Set up

1. **Console:** set video output to 1080p at 60 Hz. On a PlayStation, also turn off HDCP in the HDMI settings,
   or the card will show a black picture.
2. **Cables:** console HDMI out → capture card HDMI in → card's USB plug into the Mac. Use a USB 3 port or hub.
3. **Build and install:**

   ```bash
   git clone https://github.com/omerdikyol/MacFrameGen && cd MacFrameGen
   scripts/build-app.sh --install
   ```

4. Open **MacFrameGen** from Applications. Allow Camera (that is how macOS classes a capture card) and
   Microphone (the card's sound) when asked. The picture starts by itself.
5. Press **F** for full screen.

To play on an external monitor, connect the monitor to the Mac and move the window there. The capture card does
not need an HDMI pass-through port. Set a high-refresh monitor to **120 Hz** (System Settings > Displays): at 144 Hz,
60 fps and 120 fps cannot be shown evenly and motion judders however evenly the app hands frames over.

The window opens at the picture's real pixel size where the screen has room, which is the sharpest view. Full
screen stretches the picture to fit; the upscaler and sharpening make up most of the difference.

If macOS asks for the permissions again after every rebuild, see the signing note at the top of
[scripts/build-app.sh](scripts/build-app.sh).

## Controls

Plain keys while the window is in front. The same items are in the **Controls** menu.

| Key | What it does |
|---|---|
| **G** | Frame generation on or off. The quickest way to see the difference. |
| **U** | Upscaler on or off. It only does anything when the window is bigger than the picture. |
| **K** | Next sharpening level: Off, Light, Medium (default), Strong. Only when the window is bigger than the picture. |
| **D** | Next HDR level: Off (default), On, Strong. See [Picture menu](#picture-menu). |
| **P** | HUD protection on or off: still parts of the picture (HUD text, crosshair, health bars) are copied from the real frame into generated ones, so they do not smear. |
| **H** | 120 fps mode on or off: three generated frames per pair instead of one, at 720p. Restarts the picture. |
| **A** | Sound on or off. |
| **−** / **=** | Volume down / up, in 10% steps. The level and mute are remembered. |
| **S** | Show or hide the frame rate. |
| **F** | Full screen. |

Pick a different capture device in the **Source** menu. Settings are remembered.

### Picture menu

- **Sharpening:** Off, Light, Medium, Strong. Applied while upscaling.
- **Contrast** and **Colour:** Normal, More, Much More. Contrast is an S-curve that keeps black and white where
  they are, so nothing clips; Colour scales saturation by 15% or 30%. Normal changes nothing.
- **HDR:** turns the SDR picture into HDR on a screen that can show it (a MacBook Pro's XDR screen, an HDR
  monitor), much like RTX Video HDR on Windows. Mid-tones stay almost where they were; highlights (sky, lights,
  reflections) are expanded to about 600 nits (On) or 1000 nits (Strong), with normal white at 203 nits. It costs
  GPU time: measured on an M4, generation went from 13 to 15-18 ms and the delay was sometimes 15 ms longer, with
  the odd burst of late frames.

### The corner display

A small counter in the top-left reads `30 → 60 fps` (or `30 → 120 fps`): the frames the console is sending each
second, then the frames reaching the display. With frame generation off it is a single number. After it, **1% low**
is the frame rate of the slowest 1% of frames over the last 10 seconds, as overlay tools such as RTSS report it:
an average of 60 can hide stutter, the 1% low shows it. It reads low for about 10 seconds after the picture starts,
while start-up is still inside that window. Press **S** to hide the display.

### Advanced menu

Nothing here is needed to play. It is for diagnosing problems and for experiments.

- **Fast Generation:** on by default. Keeps one CPU core busy so a frame takes 9 ms to generate, not 16.
  Turning it off saves power and adds about 9 ms of delay. (The code and docs call this "turbo".)
- **Even Frame Pacing:** on by default. Off shows each generated frame the moment it is ready, which is a few
  milliseconds quicker and visibly less smooth.
- **Show Detailed Numbers:** a line of everything the app measures, the same line it writes once a second to
  `~/Library/Logs/MacFrameGen/macframegen.log`:

  ```
  1920x1080  real 30  gen 30  shown 60 fps  1%low 59  spacing +/-0.0 ms  gaps>25ms 0  late 0  cuts 0  arrive 19 ms  gen 9 ms  upscale 4.1 ms  delay 49 ms  even  FG on  turbo
  ```

  - **real / gen / shown:** real frames accepted, frames generated, frames handed to the display, per second.
  - **1%low:** the slowest 1% of hand-overs in the last 10 s, as a frame rate.
  - **cuts:** pairs taken for a cut to another shot, where nothing was generated.
  - **skipped:** frames from the card replaced by a newer one before the app got to them (the app was busy).
  - **spacing, gaps>25ms:** how evenly frames were handed over. Good is near 0 and 0.
  - **late:** generated frames that were not ready for their slot.
  - **arrive:** how long after its timestamp a frame reaches the Mac. This is the capture card, not the app.
  - **delay:** the card's timestamp to the moment a real frame is handed to the display.
- **Measure What Reaches the Screen:** records the app's own window for 10 seconds and reports how many
  distinct frames the display really showed. Needs the Screen Recording permission.

## How it works

1. **Capture.** The card delivers 60 frames a second. A 30 fps game means every frame arrives twice.
2. **Drop the repeats.** Each frame is compared with the last real one; look-alikes are skipped. The cut-off is
   learned from the footage as it plays. When real frames and repeats score too close to separate (a PS5 in a slow
   scene), the app looks for the low-high-low-high rhythm of a 30 fps game instead.
3. **Generate.** Apple's `VTLowLatencyFrameInterpolation` makes the frame halfway between the last two real ones
   (or the frames at 1/4, 1/2 and 3/4 in 120 fps mode). Where the interpolator refuses 1080p, the frame is cut into
   four overlapping tiles that are generated one after another and pasted back together. At a cut to another
   shot (the picture and its brightness histogram both change at once) nothing is generated, so there is no
   blend of two unrelated pictures.
4. **Upscale and adjust.** Brightness is lightly sharpened, contrast and colour are adjusted if asked for, then
   MetalFX scales the frames to the window's real pixel size. With HDR on, a last pass turns the result into HDR10.
   Frames are tagged with the sRGB transfer curve, not BT.709: macOS treats BT.709 as a camera curve (gamma 1.961)
   and lifted the mid-tones, a washed-out look (mid-grey 126 shown as 139 instead of 128).
5. **Pace.** The generated frame (or three) and then the real frame are handed to the display evenly spaced,
   on a fixed delay after capture, so motion is even no matter how long generation took.

More detail, including the non-obvious parts, is in [docs/HOW_IT_WORKS.md](docs/HOW_IT_WORKS.md).

## What has been tested

This is a hobby project, built for one setup and since run on a second. It is not trying to support every
combination; anything not listed as tested may work, and nobody has tried.

| | Tested | Not tested |
|---|---|---|
| **Mac** | MacBook Pro with M5 Pro, macOS 27; M4 Mac, macOS 26.6 | Any other Mac. Slower chips may not generate a frame in time. Intel Macs and macOS 25 or earlier cannot run it. |
| **Console and game** | Xbox Series S and PS5, GTA 6 at 30 fps | Switch, other consoles. Games at 60 fps or 40 fps. |
| **Capture card** | One $25 USB 3 card (USB ID 345f:2131), 1080p 60 Hz uncompressed, with sound | Every other card: compressed-only, 30 fps, 4K, or with sound the app cannot find. |
| **Picture** | 1080p, standard dynamic range | HDR output from the console (expect washed-out colour). 4K output. |
| **Display** | The MacBook's own 120 Hz screen, one external 1080p monitor, one 2560x1440 monitor | Ultrawide screens, several monitors at once. |

Some of the untested cases have been run through the app's built-in simulated source (`--selftest`, a moving
test pattern, no console or card involved). That checks the app copes; it says nothing about how a real game looks.

| Simulated source | Result |
|---|---|
| 30 fps game in a 60 Hz stream, 1080p | 30 → 60, generation 9 ms |
| 60 fps game | Passed straight through, nothing generated, 12 ms delay |
| 40 fps game | 40 → 60, but every generated frame missed its slot. Expect uneven motion. |
| 20 fps game | 20 → 40 |
| 720p stream | 30 → 60, generation 3 ms |
| A width the interpolator refuses (1900x1080) | Cropped to 1884 wide and ran normally |
| Restarting the pipeline twice a second for 30 s | No crash |
| Thread Sanitizer, with and without the restarts | No data races reported |

### Known rough edges

- **Sound is delayed to match the picture,** by the picture's measured delay, updated as it changes. When that
  delay shifts by more than 5 ms (switching modes, for example) the sound catches up and may click once.
- **A black picture** usually means the console is sending copy-protected video. The app says so after a few
  seconds; the fix is in the console's settings (HDCP off on a PlayStation).
- **Text and the minimap can smear** for a frame during fast motion: the interpolator treats the HUD like any
  other part of the picture. HUD protection (P) keeps the still parts sharp. Anything semi-transparent or
  rotating, such as GTA's minimap map, is not still and is not helped.
- **The game's own hitches still show.** On the PS5, GTA 6 holds about 1.5 frames a second for 50 ms instead of
  33 ms. The app spreads those evenly, as two 25 ms steps, so the counter dips to 58-59. Filling them properly would
  need frames at 1/3 and 2/3, which the interpolator makes about four times slower than the halfway frame (8 ms
  against 2.2 ms per tile, measured on the M4): far too slow at 1080p.
- **Tiled 1080p can tear at the seams** in theory: each tile sees only its part of the picture, so something moving
  more than 64 px across the centre lines in one frame could tear there. Not noticed in play so far.
  `scripts/check-tiles.sh` measures it on a recording from the card.

## Limits

- **Added input delay,** about 30 ms. See above.
- **1080p in.** Apple's interpolator refuses anything larger than 1920x1080 (1280x720 on macOS 26.6, where the app
  tiles). The upscaler takes it from there.
- **120 fps only at 720p.** Generating three frames per pair took 37 ms at 1080p on the M5 Pro and 38.6 ms over
  1080p tiles on the M4, longer than a frame. At 720p it takes 9.9 ms.
- **It is interpolation.** Fast, erratic motion and on-screen text (the HUD, the minimap) can smear briefly.
- **Apple silicon and macOS 26+ only.**

## A second setup: M4, macOS 26.6, PS5

Run since on a different setup: an M4 Mac on macOS 26.6.2, a PS5 running GTA 6, the same model of capture card
(345f:2131), and a 2560x1440 monitor. Three things were different from the first setup:

- **The interpolator refuses anything above 1280x720 worth of pixels** (921,600). It starts without complaint and
  then fails every frame. The app now generates 1080p as four overlapping 1024x604 tiles.
- **PS5 repeat frames are not exact copies.** Xbox repeats scored 0.00 against the previous frame; PS5 repeats score
  0.1 to 0.6, which in a slow scene is almost as much as a real new frame (0.27). That is what the rhythm check in
  step 2 of [How it works](#how-it-works) is for.
- **A 1x monitor.** The old fixed 1280x720 window showed the 1080p picture shrunk to 720p there.

| Self-test, M4, macOS 26.6.2 | 60 fps (1080p, 4 tiles) | 120 fps (720p) |
|---|---|---|
| Frames shown | 60 a second, spacing +/-0.1 ms | 120 a second, spacing +/-0.5 ms |
| Time to generate per real frame | 12-13 ms | 9-10 ms |
| Delay added (capture to display, self-test) | 41 ms | 51 ms |

In play on the PS5, the 60 fps mode showed 58.5 frames a second over 136 s, with frames reaching the display within
0.1 ms of their planned time (95th percentile). The missing frames are the game's own hitches (see Known rough edges).

## Things that were tried and dropped

Written up in [docs/FINDINGS.md](docs/FINDINGS.md), with numbers:

- **Predicting frames instead of interpolating,** to remove the hold-back delay. Predicted frames scored no
  better than repeating the last frame.
- **Capturing Xbox Remote Play in a browser** instead of using a card. It worked, but streaming lag and
  resolution made it not worth using.
- **Apple's machine-learning upscaler.** Cleaner picture, 0.3 seconds a frame.
- **4x generation, the card's other pixel format, and several ways of speeding up the interpolator** that did
  nothing.
- **On the M4: three tall strips instead of four tiles, and submitting all tiles before waiting.** Neither was
  faster (10-13 ms either way).

## Help wanted

The most useful thing you can do is run it on hardware that is not mine and report what happens.

- **Other Macs:** run `MacFrameGen --selftest` (the binary is inside the app at `Contents/MacOS/`) and post the
  output with your Mac model. It needs no capture card and takes 6 seconds.
- **Other capture cards:** post the output of `MacFrameGen --list-devices` and whether the picture and sound work.
- **A real latency number:** film the controller and the screen at 240 fps and count frames from button to reaction.
- **Ideas with code:** protecting the HUD from smearing, handling scene cuts, a faster in-between frame.

## Building for development

```bash
swift build -c release                 # the binary
scripts/build-app.sh                   # the .app bundle in build/
.build/release/MacFrameGen --help     # command-line options
Research/build.sh                      # the offline experiments
```

The app is a Swift package with no dependencies. Sources are in [Sources/MacFrameGen](Sources/MacFrameGen).

## License

MIT. See [LICENSE](LICENSE).

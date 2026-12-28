<p align="center"><img src="Resources/AppIcon.png" width="128" alt="Suzul icon"></p>

<h1 align="center">Suzul</h1>

<p align="center"><b>Smooth 60 fps on your Mac from a 30 fps console, through a USB capture card.</b></p>

![Suzul showing a game with its settings sidebar](docs/screenshot.png)

Console games like GTA 6 run at 30 frames a second. Suzul shows your console on your Mac and makes a new frame
between every two real ones, so what reaches your screen is 60 frames a second. It uses only what macOS already
has: Apple's machine-learning frame interpolator, the MetalFX upscaler and the Mac's GPU. No drivers, no extra
hardware beyond a capture card, nothing to install besides the app.

*Süzül* is Turkish for "glide".

## What you get

- **30 → 60 fps** at 1080p, or **30 → 120 fps** at 720p on a 120 Hz screen.
- **A sharp picture**: MetalFX upscaling to your screen's real pixels, adjustable sharpening, and colours shown as
  the console sends them.
- **HDR** on screens that can show it (a MacBook Pro's XDR screen, HDR monitors): highlights expanded much like
  RTX Video HDR on Windows.
- **Contrast and colour** controls if you like a punchier picture.
- **HUD protection**: still HUD text, crosshairs and health bars stay sharp in generated frames.
- **Sound in step with the picture**, delayed by exactly as much as the picture is.
- **A live view of what is happening**: frame rate, 1% low, delay, and a cadence strip that shows every real and
  generated frame reaching the screen, so you can see stutter as it happens.
- **Help built in**: every setting explains itself on hover, and the Help page explains the technology.

## What you need

- A Mac with **Apple silicon** and **macOS 26** or later. Apple's frame interpolator does not exist before that.
- A **USB capture card** that offers 1080p at 60 fps uncompressed. Many inexpensive USB 3 cards do.
- An HDMI cable, and a console (PS5, Xbox Series, Switch...).

## Install

**[Download Suzul 0.1.1](https://github.com/omerdikyol/suzul/releases/download/v0.1.1/Suzul-0.1.1.dmg)** (signed and
notarized), open it and drag Suzul to Applications. The first time you open it, macOS asks for Camera access (that
is how it sees a capture card) and Microphone access (the game's sound): allow both.

Suzul asks GitHub once a day whether a newer version is out and, if so, shows a Download button at the top of the
sidebar (Suzul › Check for Updates… does it now; Advanced › Check for updates turns it off). Nothing installs by itself.

Or build it from source; `scripts/build-app.sh` offers to install Xcode's Command Line Tools if they are missing:

```bash
git clone https://github.com/omerdikyol/suzul && cd suzul
scripts/build-app.sh --install
```

## First run

1. **Console:** set video output to 1080p at 60 Hz with HDR off. On a PlayStation also turn HDCP off
   (Settings › System › HDMI), or the picture stays black.
2. **Cables:** console HDMI out → capture card → the card's USB plug into a USB 3 port.
   Under Source, Suzul shows how the card is connected; on USB 2 it can only send 720p at 60 fps, and Suzul warns.
3. **Open Suzul** and pick your capture card in the setup window. It remembers it.

## Using it

The window shows the game on the left and the settings on the right. Move the mouse over the game for two buttons
in its corner: hide the settings, and play full screen. Everything also has a key:

| Key | |
|---|---|
| **Tab** | Show or hide the settings |
| **F** | Game only, full screen (Esc comes back) |
| **G** | Frame generation on or off |
| **H** | 120 fps mode |
| **P** | HUD protection |
| **U** | Upscaler |
| **K** | Next sharpening level |
| **D** | Next HDR level |
| **A**, **−**, **=** | Sound on or off, volume down, up |
| **S** | Frame-rate counter |

On an external monitor, set it to 120 Hz (or Variable) in System Settings › Displays: 60 fps cannot be shown
evenly at 144 Hz.

## How it works

1. **Capture.** The card is read with AVFoundation, uncompressed, with the card's own timestamps.
2. **Find the real frames.** A 30 fps game sends each frame twice. Suzul compares each frame with the last real
   one and learns the difference between "same" and "new" as you play; in slow scenes the steady
   new-repeat-new-repeat rhythm decides.
3. **Generate.** Apple's `VTLowLatencyFrameInterpolation` (VideoToolbox) makes the frame halfway between each pair
   of real frames. Where macOS limits it to 1280×720 per pass, 1080p is generated as four overlapping tiles. At a
   cut to another shot nothing is generated, so you never see two unrelated pictures blended.
4. **Picture.** A Metal shader converts the colours and applies sharpening, contrast and colour; MetalFX scales to
   your screen; with HDR on, a last pass brightens the highlights into the screen's extra brightness (EDR).
5. **Pace.** Real and generated frames are shown at evenly spaced times on a fixed delay, so motion is even
   however long each step took. The sound is held back by the same amount.

The Help page inside the app goes through each of these in more detail.

## Measured

On a MacBook Pro with an **M4**, macOS 26.6, a **PS5** running GTA 6 and an inexpensive USB 3 card
(MacroSilicon, USB ID 345f:2131):

| | 60 fps mode | 120 fps mode |
|---|---|---|
| Frames on screen | 59–60 a second from 30 | 120 a second from 30 (self-test) |
| Picture processed at | 1080p (four tiles) | 720p |
| Time to generate per real frame | 12–14 ms | 9–10 ms |
| Delay, capture to display | about 55–60 ms with the card's own delay; 41 ms in the self-test | about 10 ms more |

The **1% low** stays around 54–58 rather than 60: GTA 6 itself holds a frame for 50 ms about 1.5 times a second on
a PS5, and a generated frame cannot fully hide that. Frame generation adds delay you can feel in fast, twitchy
games; for a 30 fps open-world game the smoothness is usually worth it.

The project Suzul grew out of measured an M5 Pro on macOS 27 with an Xbox Series S: see
[docs/MEASUREMENTS.md](docs/MEASUREMENTS.md).

## Limits

- **Delay.** Interpolation has to wait for the next real frame, which adds about 30 ms on top of the card's own
  delay.
- **It is interpolation.** Very fast, erratic motion can smear for a frame; HUD protection keeps still HUD
  elements sharp, but not see-through or rotating ones such as a minimap.
- **Apple silicon and macOS 26+ only.** On macOS 26.6 Apple's interpolator works on at most 1280×720 at a time,
  which is why 1080p is tiled and 120 fps runs at 720p.
- **Tested on one setup** (above). Other Macs, cards and consoles should work; reports are welcome.

## Checks

Small self-checks for the trickiest parts live in `scripts/` (repeat and cut detection, HUD protection, the 1% low,
HDR output, tiling on real footage). `Suzul --selftest` runs the whole pipeline on a moving test pattern without a
capture card.

## Credits

Suzul began as a fork of [MacFrameGen](https://github.com/KyleCurtisBiz/MacFrameGen) by KyleCurtisBiz, which put
Apple's frame interpolator and MetalFX together for capture cards, and has since grown its own pipeline, picture
processing, HDR, sound sync and interface. Its notes are kept in [docs](docs) and [Research](Research).

## License

MIT. See [LICENSE](LICENSE); the original project's copyright notice is kept.

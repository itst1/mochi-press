# Mochi Press 🍡

**English** | [日本語](README.ja.md)

A tiny macOS mini-game in a **single Swift file**: press a soft 3D mochi (rice cake) with your trackpad and feel it dent, squish and ooze back — driven by your real finger pressure.

![Screenshot](docs/screenshot-en.png)

## What makes it different

- **Pressure-driven.** Your trackpad pressure (0–1) deforms a real-time 3D mesh: the whole mochi squashes *and* a local dent forms right under your finger.
- **Dough-like motion.** Pressing sinks in smoothly (about 0.3 s ramp-up). Releasing doesn't bounce like a spring — the dent spreads out and slowly oozes back, like a viscous liquid.
- **A small game.** Keep pressing at *just the right strength* (0.45–0.80) to fill the gloss gauge. Fill it to finish one mochi. Press too hard (above 0.92) and the gauge drains.
- **Looks the part.** SceneKit physically based rendering, soft shadows, environment reflections, ambient occlusion, bloom, and a procedurally generated dough texture with flour dusting. The surface gets glossier as the gauge fills.
- **One file, no dependencies.** `mochi.swift` only uses frameworks that ship with macOS.

## Two input modes

| Mode | How to run | Pressure source | Notes |
|---|---|---|---|
| **A** (default) | `./mochi` | `NSEvent.pressure` (public API) | One finger. Needs a click, so the trackpad's click haptic is still felt. |
| **B** | `./mochi --raw` | `MultitouchSupport.framework` (**private API**) | Multi-finger, no click, no haptic. May break with any macOS update. **Cannot be distributed on the App Store.** |

In mode B each finger gets its own spring and dent. The trackpad surface maps to the whole window, and rings show where your fingers are. The raw contact value is not a calibrated force, so it is auto-scaled; adjust with ↑/↓.

> The trackpad does not expose a pressure map. Force Touch trackpads have a few force sensors under the glass, and macOS only reports their sum. Per-finger "pressure" in mode B is really a contact-size estimate.

## Install

Download `Mochi-*-macos.zip` from [Releases](../../releases), unzip, and move `Mochi.app` to Applications. It is a universal binary (Apple silicon + Intel), macOS 13 or later.

The app is **not notarized**. On first launch, either right-click → Open, or go to *System Settings → Privacy & Security → Open Anyway*, or run:

```bash
xattr -dr com.apple.quarantine /Applications/Mochi.app
```

To use mode B from the app bundle:

```bash
/Applications/Mochi.app/Contents/MacOS/Mochi --raw
```

## Build from source

```bash
swiftc -O mochi.swift -o mochi
./mochi            # mode A
./mochi --raw      # mode B
```

Options: `--raw` (mode B), `--ja` / `--en` (force UI language; otherwise follows your system language).

## Controls

| Key | Action |
|---|---|
| ↑ / ↓ | Pressure gain (sensitivity) |
| R | Reset the gauge and the counter |
| Esc | Quit |

## How it works

- **Input.** Mode A reads `pressureChange` events. Mode B loads `MultitouchSupport` with `dlopen`, registers a contact-frame callback, and reads each finger's id, position and contact value from the touch struct.
- **Physics.** Each finger has its own spring. Pressing uses a stiff, well-damped spring; releasing switches to a soft, near-critically-damped one with no overshoot, and the dent radius grows while it recovers.
- **Rendering.** The mochi is a ~3,800-vertex mesh rebuilt every frame (positions, normals, tangents). Fingers are ray-cast onto the surface to find where to dent it.
- **Texture.** The diffuse and normal maps are generated at launch from layered noise.

## Notes

- Made with [Claude Code](https://claude.com/claude-code) (AI-assisted), then tuned by hand-testing on a real trackpad.
- Mode B relies on an undocumented struct layout (offsets for finger id, position and contact value). It was written for current macOS on a MacBook trackpad and may need changes elsewhere.

## License

[MIT](LICENSE)

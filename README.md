# LunaBridge (macOS & Linux Edition)

Open-source macOS and Linux port of [CaptRauti/LunaBridge](https://github.com/CaptRauti/LunaBridge), rewritten in **[CleverLang](https://cleverlang.org/)** with a native **SwiftUI + Metal + VideoToolbox** macOS Continuity app for turning your **Insta360 Luna Ultra** wireless camera into a low-latency studio webcam and camera controller.

## Highlights

- **Zero-FFmpeg Apple Silicon Pipeline (macOS)**: Direct hardware H.265 decoding via `VideoToolbox` (`luna-vt-decode`) paired with an Apple Silicon `Metal` shader (`MetalNV12View`) for BT.709 NV12 conversion, real-time picture grading, Y-plane crispness sharpening, and smooth lighting damping.
- **One-Click Continuity UX**: Automatic CoreBluetooth LE proximity discovery (`luna-ble-macos`), P-256 + AES-GCM Wi-Fi handoff, pinned socket transport, 16-slot lock-free `LBR1` POSIX shared-memory ring, and a 30 Hz playout pacer (`RingReader`).
- **Selectable Resolutions & Dynamic Aspect Window**: Switch seamlessly between `4:3` (`1280x960` native), `16:9` (`1280x720` HD), `1080p` (`1920x1080` FHD), `1:1` (`960x960` Square), and `9:16` (`720x1280` Vertical) while the Stage window dynamically adapts its width to match the camera ratio.
- **Live Camera, Color & Tracking Controls**:
  - **Picture & Color**: Metal GPU presets (`Natural`, `Studio`, `Cinema`, `Vivid`, `Flat`), exposure, contrast, saturation, warmth, tint, crispness, and horizontal mirror with mirrored click-to-track coordinates.
  - **Auto Smooth vs Fixed Lighting**: Switch between smooth auto lighting and fixed manual exposure (manual ISO, shutter speed, white balance Kelvin, camera color mode, and sharpness).
  - **DeepTrack Pill & 9-Anchor Grid**: Interactive tracking pill, corner-bracket reticle overlay, click-to-track subject selection, and 3x3 composition anchor selector alongside gimbal controls and 15-second HEVC replay capture.
- **Formally Verified CleverLang Core**:
  - `clever prove` checks overflow-free UCD2 bounds, zig-zag bijections, protobuf tag roundtrips, `LBR1` ring geometry, and gimbal clamps.
  - `clever secrets` verifies constant-time P-256/AES-GCM BLE crypto with zero secret-dependent branches.
- **Linux Ready**: C11 POSIX shim (`native/shim/luna_os_shim.c`) with `v4l2loopback`, `ffmpeg` decoding, and BlueZ BLE wake (`native/ble-linux/luna_ble_bluez.py`).

## Prerequisites

- [CleverLang (`clever`)](https://cleverlang.org/) `>= 0.2.1`
- macOS: Xcode / Swift toolchain (`VideoToolbox`, `Metal`, `CoreBluetooth`, `CoreMediaIO`)
- Linux: `clang` or `gcc`, `ffmpeg`, optional `v4l2loopback`, and `bleak` (`pip install bleak`) for BLE wake

## Two Ways to Use on macOS

### 1. End Users (No Apple Developer Account Needed)
Download the Developer ID signed and notarized **`LunaBridge-macOS.dmg`** from **GitHub Releases**, drag `LunaBridge.app` to `/Applications`, and click **Activate** to enable the native macOS `LunaBridge Virtual Camera` in FaceTime, Zoom, Meet, and OBS.

Maintainers can cut a public Release DMG with:

```bash
DEVELOPMENT_TEAM=<TEAM_ID> SIGN_IDENTITY="Developer ID Application: ..." NOTARY_PROFILE=<keychain-profile> bash packaging/macos/release-dmg.sh
```

### 2. Building From Source (Zero Certificate Required)
Anyone can clone and run LunaBridge with zero Apple Developer account:

```bash
# 1. Verify formal proofs, security properties, unit/integration tests, and binaries
make prove test build vt-macos ble-macos vcam-macos

# 2. Build and install /Applications/LunaBridge.app (uses ad-hoc fallback when unsigned)
bash native/macos-vcam/build-vcam.sh
```

Even without a signed macOS System Extension, `LunaBridge.app` exposes a zero-cert hardware-JPEG MJPEG webcam stream at `http://127.0.0.1:8422/stream.mjpg` (and `/snapshot.jpg`). Add it as a **Browser Source** or **Media Source** in OBS and turn on **OBS Virtual Camera** to use it in Zoom, Meet, FaceTime, or Discord immediately.

If you have an active paid Apple Developer Program profile with the Camera Extension (`CMIOExtension`) capability, activate the native macOS Virtual Camera directly with:

```bash
bash native/macos-vcam/build-vcam.sh --args --activate
```

## Running Tests & Linux C11 Cross-Checks

```bash
make prove
make test
make check-linux-c11
```

## Daemon HTTP API (`127.0.0.1:8421`)

- `GET /api/status` — live telemetry, lens/exposure state, tracking rect, resolution, and FPS
- `GET /frame.nv12?since=<seq>` — latest packed NV12 frame header + payload
- `POST /api/connect` / `POST /api/disconnect` — connect or disconnect the nearby Luna Ultra
- `POST /api/crop` — switch resolution preset (`{"mode":"4:3"|"16:9"|"1080p"|"1:1"|"9:16"}`)
- `POST /api/zoom` — adjust wide/tele lens and zoom (`{"zoom":1.5,"isTele":false}`)
- `POST /api/tracking` / `POST /api/tracking/toggle` — toggle DeepTrack, click-to-track, or set 3x3 anchor
- `POST /api/image` — configure exposure mode, ISO, shutter, EV, white balance Kelvin, color profile, and sharpness
- `POST /api/gimbal` / `POST /api/record` / `POST /api/replay/save` — control gimbal, recording, and 15s HEVC clip export

## License & Credits

Licensed under **Apache-2.0**. Original Windows C# implementation by [Stefan Rautenbach (`CaptRauti/LunaBridge`)](https://github.com/CaptRauti/LunaBridge). See `NOTICE` for full attributions.

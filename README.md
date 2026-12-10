# LunaBridge (macOS & Linux Edition)

Open-source macOS and Linux port of [CaptRauti/LunaBridge](https://github.com/CaptRauti/LunaBridge), rewritten in **[CleverLang](https://cleverlang.org/)** with a native **SwiftUI + Metal + VideoToolbox** macOS Continuity app for turning your **Insta360 Luna Ultra** wireless camera into a low-latency studio webcam and camera controller.

## Highlights

- **Zero-FFmpeg Apple Silicon Pipeline (macOS)**: Direct hardware H.265 decoding via `VideoToolbox` (`luna-vt-decode`) paired with an Apple Silicon `Metal` shader (`MetalNV12View`) for BT.709 NV12 conversion, real-time picture grading, Y-plane crispness sharpening, and smooth lighting damping.
- **One-Click Continuity UX**: Automatic CoreBluetooth LE proximity discovery (`luna-ble-macos`), P-256 + AES-GCM Wi-Fi handoff with automatic Wi-Fi adapter detection (`en0` on laptops, `en1` on Mac mini/Studio/iMac), pinned socket transport, 16-slot lock-free `LBR1` POSIX shared-memory ring, and a 30 Hz playout pacer (`RingReader`).
- **Selectable Resolutions & Dynamic Aspect Window**: Switch seamlessly between `4:3` (`1280x960` native), `16:9` (`1280x720` HD), `1080p` (`1920x1080` FHD), `1:1` (`960x960` Square), and `9:16` (`720x1280` Vertical) while the Stage window dynamically adapts its width to match the camera ratio.
- **Live Camera, Color & Tracking Controls**:
  - **Picture & Color**: Metal GPU presets (`Natural`, `Studio`, `Cinema`, `Flat`), exposure, contrast, saturation, warmth, tint, crispness, and horizontal mirror with mirrored click-to-track coordinates.
  - **Focus & Metering**: Switch between `AF-C` (Continuous), `Showcase` (Close-up), and `AF-S` (Single) alongside `Face Priority` / `Matrix` metering, one-click `Snap Focus Now`, and `Reset Camera 3A / Focus`.
  - **Auto Smooth vs Fixed Lighting**: Switch between smooth auto lighting and fixed manual exposure (manual ISO, shutter speed, white balance Kelvin, camera color mode, and sharpness).
  - **DeepTrack Pill & 9-Anchor Grid**: Interactive tracking pill, corner-bracket reticle overlay, click-to-track subject selection, and 3x3 composition anchor selector alongside gimbal controls and 15-second HEVC replay capture (`~/Movies/LunaBridge`).
- **Formally Verified CleverLang Core**:
  - `clever prove` checks overflow-free UCD2 bounds, zig-zag bijections, protobuf tag roundtrips, `LBR1` ring geometry, and gimbal clamps.
  - `clever secrets` verifies constant-time P-256/AES-GCM BLE crypto with zero secret-dependent branches.
- **Linux Ready**: C11 POSIX shim (`native/shim/luna_os_shim.c`) with `v4l2loopback`, `ffmpeg` decoding, and BlueZ BLE wake (`native/ble-linux/luna_ble_bluez.py`).

## Quick Start (macOS)

### Prerequisites
- macOS 14.0+ (Apple Silicon recommended)
- Full **Xcode** (`sudo xcode-select -s /Applications/Xcode.app/Contents/Developer`)
- **[CleverLang (`clever`)](https://cleverlang.org/)** `>= 0.2.1`

### Option A: One-Command Build & Install (Zero Certificate Required)

```bash
git clone -b mac-linux-clever <YOUR_FORK_URL>
cd LunaBridge
make macos-app
```

`make macos-app` builds `lunabridge-daemon`, `luna-vt-decode`, and `luna-ble-macos`, packages `/Applications/LunaBridge.app` (automatically falling back to ad-hoc signing when no paid Apple Developer Team is active), and launches the app.

On first launch:
1. Allow **Bluetooth** and **Local Network** permissions when macOS prompts so LunaBridge can wake your Luna Ultra over BLE and stream video over `192.168.42.1`.
2. Power on your Luna Ultra nearby and click **Connect Nearby Camera** (or wait for auto-connect).
3. To use it immediately in Zoom, Google Meet, FaceTime, or Discord without a paid Apple Developer account:
   - Copy `http://127.0.0.1:8422/stream.mjpg` (or click **Copy URL** inside Inspector -> Rig).
   - In **OBS Studio**, add a **Browser Source** (or **Media Source** -> uncheck *Local File*, paste the URL), then click **Start Virtual Camera** in OBS.

### Option B: Native macOS Virtual Camera (`CMIOExtension`)
Two ways to enable `LunaBridge Virtual Camera` natively in FaceTime / Zoom / Meet without OBS:
- **End users (no Apple Developer account required)**: Download a Developer ID signed & notarized `LunaBridge-macOS.dmg` from **GitHub Releases**, drag `LunaBridge.app` to `/Applications`, open it, and click **Activate** in Inspector -> Rig.
- **Developers / maintainers with a paid Apple Developer Program account**: Refresh profiles in `Xcode -> Settings -> Apple Accounts -> Download Manual Profiles` and run:
  ```bash
  bash native/macos-vcam/build-vcam.sh --args --activate
  ```
- Maintainers cutting a public GitHub Release DMG:
  ```bash
  DEVELOPMENT_TEAM=<TEAM_ID> SIGN_IDENTITY="Developer ID Application: ..." NOTARY_PROFILE=<keychain-profile> bash packaging/macos/release-dmg.sh
  ```

## Quick Start (Linux)

Prerequisites: `clang` or `gcc`, `ffmpeg`, optional `v4l2loopback`, and `bleak` (`pip install bleak`) for BLE wake.

```bash
make prove test build install-linux
```

## Running Tests & Verification

```bash
make prove
make test
make vcam-macos
make check-linux-c11
```

## Daemon HTTP API (`127.0.0.1:8421`)

- `GET /api/status`: live telemetry, lens/exposure state, AF/metering, tracking rect, resolution, and FPS
- `GET /frame.nv12?since=<seq>`: latest packed NV12 frame header + payload
- `POST /api/connect` / `POST /api/disconnect`: connect or disconnect the nearby Luna Ultra
- `POST /api/crop`: switch resolution preset (`{"mode":"4:3"|"16:9"|"1080p"|"1:1"|"9:16"}`)
- `POST /api/zoom`: adjust wide/tele lens and zoom (`{"zoom":1.5,"isTele":false}`)
- `POST /api/tracking` / `POST /api/tracking/toggle`: toggle DeepTrack, click-to-track, or set 3x3 anchor
- `POST /api/af`: targeted autofocus and metering update (`{"afMode":3,"metering":1}`) without altering exposure or white balance
- `POST /api/refocus`: snap autofocus cycle (`{"restartLive":false}`) or full 3A/live restart (`{"restartLive":true}`)
- `POST /api/image`: configure exposure mode, ISO, shutter, EV, white balance Kelvin, color profile, and sharpness
- `POST /api/gimbal` / `POST /api/record` / `POST /api/replay/save`: control gimbal, recording, and 15s HEVC clip export

Live MJPEG bridge (`LunaBridge.app`): `http://127.0.0.1:8422/stream.mjpg` and `http://127.0.0.1:8422/snapshot.jpg`.

## Troubleshooting (macOS)

- **Keeping internet while streaming**: Because macOS routes `192.168.42.1` over your Wi-Fi interface when paired with the camera, plug in Ethernet or a USB tether / second adapter for internet so Wi-Fi stays dedicated to the Luna Ultra. LunaBridge pins TCP traffic directly to the camera interface.
- **Ad-hoc build blocked by Gatekeeper (if shared as a zip)**: Run `xattr -cr /Applications/LunaBridge.app`.
- **Where are replay clips saved?**: `~/Movies/LunaBridge/lunabridge-replay-*.hevc`.

## License & Credits

Licensed under **Apache-2.0**. Original Windows C# implementation by [Stefan Rautenbach (`CaptRauti/LunaBridge`)](https://github.com/CaptRauti/LunaBridge). See `NOTICE` for full attributions.

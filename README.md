# LunaBridge (macOS & Linux Edition)

Complete open-source rewrite of [CaptRauti/LunaBridge](https://github.com/CaptRauti/LunaBridge) in **[CleverLang](https://cleverlang.org/)** for **macOS** and **Linux**, turning your **Insta360 Luna Ultra** wireless camera into a low-latency virtual camera, NDI v5 source, and scriptable studio PTZ rig.

## Highlights

- **Cross-Platform CleverLang Core**: UCD2 framing, protobuf command codecs, P-256/AES-GCM BLE crypto, DeepTrack composition, A-B Patrol, Instant Replay ring, and PNG snapshot encoder written natively in CleverLang.
- **Formal Safety Verification**:
  - `clever prove` verifies overflow-free UCD2 bounds, zig-zag bijections, protobuf tag roundtrips, `LBR1` ring geometry, and gimbal clamp invariants.
  - `clever secrets` verifies constant-time BLE cryptography with zero secret-dependent branches.
- **Zero-Signing Virtual Video Out of the Box**:
  - **NDI v5** (`--ndi`, dynamic runtime `dlopen` with tally readback) for OBS / Wirecast / Studio Monitor.
  - **Linux `v4l2loopback`** (`--v4l2 /dev/video10`) native NV12 virtual webcam.
  - **macOS CoreMediaIO Camera Extension** (`native/macos-vcam`, Apple Developer ID signing ready) reading the POSIX `LBR1` shared-memory ring (`RingReader.swift`).
  - **MJPEG & PNG** (`http://127.0.0.1:8421/mjpeg` & `/snapshot.png`) for OBS Browser Source or any viewer.
- **Built-in Web UI (`webui/index.html`)**: Offline-ready controller with **Assistant**, **Cockpit**, and **Studio** layouts, Dark & Warm Paper themes, clickable DeepTrack overlay + 9-anchor composition grid, gimbal pad, wide/tele zoom, 6 PTZ presets (`Ctrl+1..6`), A-B Patrol, Instant Replay (`Ctrl+Shift+R`), and clips/diagnostics.
- **Full CLI & Mock Camera Suite**: `lunabridge-daemon`, `lunabridge-ctl`, `lunabridge-probe`, and `lunabridge-mock` (using real captures in `tests/fixtures/`).

## Prerequisites

- [CleverLang (`clever`)](https://cleverlang.org/) `>= 0.2.1`
- `ffmpeg` (`brew install ffmpeg` on macOS, `apt install ffmpeg` on Debian/Ubuntu) for hardware/CPU H.265 decoding (`--decoder=stub` runs without `ffmpeg` for testing)
- Optional: Linux `v4l2loopback` (`v4l2loopback-dkms`) and `pip install bleak` for BlueZ BLE wake
- Optional: NDI Runtime (`libndi.dylib` / `libndi.so`) for `--ndi`

## Quick Start

```bash
# 1. Verify formal proofs, security properties & unit/integration suites
make prove
make test

# 2. Build daemon, mock server, probe, and CLI controller
make build

# 3. Try offline with the built-in mock camera + Web UI (no camera hardware needed!)
./build/lunabridge-mock --port 16666 --loop &
./build/lunabridge-daemon --ip 127.0.0.1 --port 16666 --http-port 8421 --decoder=stub &
open http://127.0.0.1:8421
```

## Connecting to a Real Insta360 Luna Ultra

```bash
# Discover adapters & BLE cameras
./build/lunabridge-probe --wifi

# Start daemon against camera Wi-Fi AP (pinned to specific interface index if needed)
./build/lunabridge-daemon --ip 192.168.42.1 --port 6666 --http-port 8421 --ndi "Luna Ultra"

# Control via CLI or hardware macro pad
./build/lunabridge-ctl status
./build/lunabridge-ctl gimbal wake
./build/lunabridge-ctl zoom 2.0 wide
./build/lunabridge-ctl preset 1 --save
./build/lunabridge-ctl patrol start 1 2 4 20
./build/lunabridge-ctl replay
./build/lunabridge-ctl shutdown
```

## Installing System Services

- **macOS (`LaunchAgent`)**: `packaging/macos/install.sh` (`packaging/macos/uninstall.sh` to remove)
- **Linux (`systemd --user` + `v4l2loopback`)**: `packaging/linux/install.sh` (`packaging/linux/uninstall.sh` to remove)
- **Stream Deck Plugin**: `tools/streamdeck/install.sh`

## License & Credits

Licensed under **Apache-2.0**. Original Windows C# implementation by [Stefan Rautenbach (`CaptRauti/LunaBridge`)](https://github.com/CaptRauti/LunaBridge). See `NOTICE` for full attributions.

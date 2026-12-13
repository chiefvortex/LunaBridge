# LunaBridge for macOS & Linux

I wanted the **Insta360 Luna Ultra** to work as a proper wireless webcam on my Mac without booting Windows, juggling terminal scripts, or burning CPU on bloated wrappers.

The original [CaptRauti/LunaBridge](https://github.com/CaptRauti/LunaBridge) solved this cleanly on Windows in C#. This fork is a ground-up macOS and Linux port written in **[CleverLang](https://cleverlang.org/)** paired with a native **SwiftUI + Metal + VideoToolbox** macOS app.

Turn the camera on nearby, hit connect, and you get a 30 fps hardware-decoded live feed with gimbal control, DeepTrack subject framing, GPU color grading, and an instant OBS or macOS virtual camera output.

## What Works Right Now

- **Native Apple Silicon Video Pipeline (Zero FFmpeg on Mac)**: Hardware H.265 decode via `VideoToolbox` (`luna-vt-decode`) straight into a 16-slot lock-free POSIX shared-memory ring (`LBR1`) and a 30 Hz `Metal` shader (`MetalNV12View`) for BT.709 color, exposure, warmth, tint, contrast, crispness, and horizontal mirror.
- **Bluetooth LE Wake & Auto-Connect**: `luna-ble-macos` discovers nearby Luna Ultra units over CoreBluetooth, runs constant-time P-256 ECDH + AES-128-GCM (`0x2b`) pairing, and auto-detects your Mac's actual Wi-Fi device (`en0` on MacBooks, `en1` on Mac Studio, Mac mini, and iMac).
- **Wi-Fi Bypass (BLE Station Mode + LAN IP)**: Move the camera onto your existing home or office Wi-Fi router over Bluetooth so your Mac stays online without needing an Ethernet cable.
- **5 Aspect Ratios with Live Window Resizing**: Switch between `4:3` (`1280x960` native sensor), `16:9` (`1280x720`), `1080p` (`1920x1080`), `1:1` (`960x960`), and `9:16` (`720x1280`) with instant GOP keyframe warmup. The macOS window resizes cleanly to match the active ratio.
- **DeepTrack, Focus & Lighting Lock**:
  - Click anywhere on the video to track a subject, or pick a 3x3 composition anchor.
  - Switch `AF-C`, `Showcase` (close-up), and `AF-S` with `Face Priority` or `Matrix` metering, plus one-click `Snap Focus Now`.
  - Toggle between smooth auto exposure and locked manual ISO, shutter, and Kelvin white balance.
  - Save the last 15 seconds of raw HEVC at any moment to `~/Movies/LunaBridge`.
- **Formally Verified Core**: `clever prove` discharges 15 bit-vector laws covering UCD2 framing, protobuf tags, zig-zag math, message ID wrap, Annex-B start codes, ring buffer seqlocks, and NV12 geometry, backed by deterministic property-based test suites, branch-free constant-time `clever secrets` P-256 and AES-GCM verification, and loopback-only HTTP validation (`Host`/`Origin` CSRF checks and `0600` atomic SHM rings).
- **Linux Support**: Pure C11 POSIX shim (`native/shim/luna_os_shim.c`) with `v4l2loopback`, `ffmpeg` decode, and BlueZ BLE pairing (`native/ble-linux/luna_ble_bluez.py`).

## Bypassing the Single-Wi-Fi Problem on Mac

By default, the Luna Ultra creates its own Wi-Fi hotspot (`Luna Ultra XXXXXX.OSC` at `192.168.42.1`). If your Mac only has one Wi-Fi card and joins that hotspot directly, you lose internet on Wi-Fi.

You have two ways around this:

1. **Same-Wi-Fi Station Mode over Bluetooth (No cables, no dongles)**
   Open `Controls -> Rig -> Wi-Fi Mode` and switch from **Direct AP** to **Same Wi-Fi**. Click **Current** to grab your Mac's active Wi-Fi SSID, enter your router password (kept in memory only, never saved to disk), and click **Join via BLE**. LunaBridge pushes the credentials over encrypted Bluetooth (`cmd 147` + `cmd 112`), waits for the camera's new DHCP LAN IP (`notif 8232` / `cmd 113`), and streams over your normal Wi-Fi router while your Mac keeps full internet.
2. **Direct AP + Second Internet Path (Most battle-tested)**
   Keep the camera in **Direct AP** mode (`192.168.42.1`) on your Mac's built-in Wi-Fi, and run internet over **USB-C Ethernet**, **iPhone USB Personal Hotspot**, or a pocket **USB-C travel router** (like a GL.iNet in USB-tethered repeater mode). LunaBridge pins camera sockets directly to the `192.168.42.x` interface so macOS never confuses camera packets with internet traffic.

## Current Limitations (Read Before You Dive In)

I want this repo to be useful out of the box without overselling where things stand today:

- **BLE Station Mode is newly wired**: Direct AP mode has been soak-tested past 219,000 continuous decoded frames at 30 fps on physical Luna Ultra hardware. BLE Station Mode (`cmd 147` + `cmd 112`) is freshly implemented from the Insta360 protobuf spec (`OpenInstaCine` / `insta360-nas`). Stick to 2.4 GHz or dual-band WPA2 networks, make sure router AP client isolation is off, and use a static DHCP lease on your router if the camera's LAN IP changes across reboots.
- **Native Virtual Camera requires Developer ID signing when building from source**: Anyone on macOS 14+ can grab the signed and notarized [`LunaBridge-macOS.dmg`](https://github.com/chiefvortex/LunaBridge/releases/download/clever-v1.0.0/LunaBridge-macOS.dmg) from [GitHub Releases](https://github.com/chiefvortex/LunaBridge/releases/tag/clever-v1.0.0) to use native `LunaBridge Virtual Camera` directly in FaceTime, Zoom, Google Meet, Discord, or OBS with zero Xcode and zero Apple certificates. If you build from source via `make macos-app` without a paid Apple Developer Team, macOS refuses free Personal Team `CMIOExtension` loading, so the app automatically falls back to an ad-hoc build plus a built-in hardware-JPEG MJPEG server at `http://127.0.0.1:8422/stream.mjpg` for OBS Studio.
- **30 fps wireless preview ceiling**: The camera's TCP `6666` live preview stream runs at 30 fps. It does not output 60 fps over the wireless preview link.
- **Autofocus quirks on the hardware**: The Luna Ultra's autofocus motor responds fastest when `Face Priority` metering or `DeepTrack` has a subject box. If focus ever parks soft after waking up, click **Focus -> Snap Focus Now** (which runs a 700 ms face-AF acquisition pulse) or click your face in the stage window.
- **Standard USB Wi-Fi dongles on modern macOS**: Unlike Windows and Linux, macOS 14+ on Apple Silicon dropped third-party Wi-Fi kext support, so random USB Wi-Fi sticks usually will not work as a second radio on a Mac. Use BLE Station Mode, Ethernet, iPhone USB tethering, or a USB-C travel router instead.

## Quick Install on Mac (Notarized DMG, No Xcode Needed)

1. Download [`LunaBridge-macOS.dmg`](https://github.com/chiefvortex/LunaBridge/releases/download/clever-v1.0.0/LunaBridge-macOS.dmg) from the [`clever-v1.0.0` release](https://github.com/chiefvortex/LunaBridge/releases/tag/clever-v1.0.0) and drag `LunaBridge.app` into `/Applications`.
2. Open `LunaBridge.app` and allow **Bluetooth** and **Local Network** access.
3. Enable **LunaBridge Virtual Camera** in `System Settings -> General -> Login Items & Extensions -> Camera Extensions`.
4. Pick **LunaBridge Virtual Camera** directly in FaceTime, Zoom, Google Meet, Discord, or OBS.

## Build from Source on Mac

### Prerequisites
- macOS 14.0+ (Apple Silicon recommended)
- Full **Xcode** installed (`sudo xcode-select -s /Applications/Xcode.app/Contents/Developer`)
- **[CleverLang (`clever`)](https://cleverlang.org/)** `>= 0.2.1`

### Build & Run (Zero Apple Certificate Needed)

```bash
git clone https://github.com/chiefvortex/LunaBridge.git
cd LunaBridge
make macos-app
```

That single command compiles the CleverLang daemon, `VideoToolbox` decoder, and CoreBluetooth helper, bundles `/Applications/LunaBridge.app`, and opens it.

On first launch:
1. Approve the **Bluetooth** and **Local Network** prompts on macOS.
2. Power on your Luna Ultra and click **Connect** (or switch to **Same Wi-Fi** under `Controls -> Rig`).
3. For Zoom, Meet, or FaceTime without a paid Apple Developer account, paste `http://127.0.0.1:8422/stream.mjpg` into OBS Studio (`Browser Source` or `Media Source`) and turn on **OBS Virtual Camera**.

### Paid Apple Developer Team / Release DMG Signing

If you have an active paid Apple Developer Program account with System Extension / Camera Extension provisioning enabled:

```bash
# Refresh profiles in Xcode -> Settings -> Apple Accounts -> Download Manual Profiles, then:
bash native/macos-vcam/build-vcam.sh --args --activate
```

To package a Developer ID signed and notarized DMG for GitHub Releases so end users need zero tools or certificates:

```bash
DEVELOPMENT_TEAM=<TEAM_ID> SIGN_IDENTITY="Developer ID Application: ..." HOST_PROVISION_PROFILE=/path/to/profile.provisionprofile NOTARY_PROFILE=<keychain-profile> bash packaging/macos/release-dmg.sh
```

If you share an ad-hoc `.app` zip directly with a friend and Gatekeeper flags it, run `xattr -cr /Applications/LunaBridge.app`.

## Linux Setup

Prerequisites: `clang` or `gcc`, `ffmpeg`, optional `v4l2loopback`, and `bleak` (`pip install bleak`) for BLE wake.

```bash
make prove test build install-linux
```

## Verification & Test Suite

```bash
make prove
make test
make vcam-macos
make check-linux-c11
```

## Local HTTP API (`127.0.0.1:8421`)

- `GET /api/status`: live telemetry, active camera IP, dual battery + charging status (camera body and detachable remote pod), lens/exposure state, AF/metering, tracking box, resolution, and FPS
- `GET /api/wifi/current`: current host Wi-Fi SSID and whether Station Mode is active
- `POST /api/station`: switch between BLE Station Mode (`{"mode":"sta","ssid":"...","password":"...","ip":"..."}`) and Direct AP (`{"mode":"ap","resetBle":false}`)
- `POST /api/sleep`: stop live stream, close camera Wi-Fi (`cmd 34`), and pause auto-wake so the camera body can sleep and charge
- `POST /api/autoconnect`: toggle automatic BLE GATT wake for nearby cameras (`{"enabled":true|false}`)
- `GET /frame.nv12?since=<seq>`: latest packed NV12 frame header + payload
- `POST /api/connect` / `POST /api/disconnect`: connect or disconnect the camera
- `POST /api/crop`: switch resolution (`{"mode":"4:3"|"16:9"|"1080p"|"1:1"|"9:16"}`)
- `POST /api/zoom`: set wide/tele lens and zoom (`{"zoom":1.5,"isTele":false}`)
- `POST /api/tracking` / `POST /api/tracking/toggle`: toggle DeepTrack, click-to-track, or set 3x3 composition anchor
- `POST /api/af`: targeted autofocus and metering update (`{"afMode":3,"metering":1}`)
- `POST /api/refocus`: snap autofocus pulse (`{"restartLive":false}`) or full 3A/live restart (`{"restartLive":true}`)
- `POST /api/image`: set exposure program, ISO, shutter, EV, white balance Kelvin, color profile, and sharpness
- `POST /api/gimbal` / `POST /api/record` / `POST /api/replay/save`: gimbal control, SD recording, and 15s HEVC clip export

Local MJPEG bridge (`LunaBridge.app`): `http://127.0.0.1:8422/stream.mjpg` and `http://127.0.0.1:8422/snapshot.jpg`.

## License & Credits

Licensed under **Apache-2.0**. Original Windows implementation and protocol research by [Stefan Rautenbach (`CaptRauti/LunaBridge`)](https://github.com/CaptRauti/LunaBridge), with additional Insta360 protocol references from `diamondfsd/luna-ai-cut`, `erik-sutton95/OpenInstaCine`, `Ripwords/insta360-luna-ultra-desktop`, and `iliakonnov/insta360-nas`. See `NOTICE` for full attributions.

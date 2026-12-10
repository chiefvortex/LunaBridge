# LunaBridge macOS App & Virtual Camera (`CMIOExtension`)

This directory contains the native SwiftUI + Metal macOS Continuity app (`App/`) and the macOS 14+ **CoreMediaIO Camera Extension** (`LunaCameraProvider.swift`, bundle suffix `.camera`) that reads NV12 frames directly from `lunabridge-daemon`'s POSIX shared-memory ring (`LBR1` at `/LunaBridgeFrames`).

## Build & Install

```bash
# Builds CleverLang daemon, VideoToolbox decoder, BLE helper, and /Applications/LunaBridge.app
make macos-app
```

If no paid Apple Developer Team with the Camera Extension capability is available, `native/macos-vcam/build-vcam.sh` automatically falls back to an ad-hoc self-contained `/Applications/LunaBridge.app`:
- The native Metal preview, DeepTrack controls, picture grading, autofocus/metering, and replay saving work immediately.
- A built-in zero-cert hardware-JPEG MJPEG stream is served at `http://127.0.0.1:8422/stream.mjpg` (and `/snapshot.jpg`) for **OBS Studio** (`Browser Source` / `Media Source` -> `OBS Virtual Camera`).

## Activating the Native macOS Virtual Camera (Signed Builds)

1. Either install a Developer ID signed & notarized `LunaBridge-macOS.dmg` release, or build locally with an active paid Apple Developer Program profile:
   ```bash
   bash native/macos-vcam/build-vcam.sh --args --activate
   ```
2. Approve the Camera Extension if prompted in **System Settings -> Privacy & Security**.
3. Select **LunaBridge Virtual Camera** in FaceTime, Zoom, Google Meet, or OBS.

To type-check the Swift host and extension code without building the Xcode bundle:

```bash
make vcam-macos
```

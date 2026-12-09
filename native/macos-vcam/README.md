# LunaBridge macOS Virtual Camera (CoreMediaIO Camera Extension)

This directory contains the modern macOS 12.3+ **CoreMediaIO Camera Extension** (`com.lunabridge.daemon.camera`) that reads NV12 frames directly from the CleverLang daemon's POSIX shared memory ring (`LBR1` at `/LunaBridgeFrames`).

## Why Developer Signing Is Required for `.systemextension`

macOS System Extensions (CMIO Camera Extensions) must be signed with an **Apple Developer ID** certificate carrying the `com.apple.developer.cmio.camera-extension` and `com.apple.developer.system-extension.install` entitlements.

> **Zero-signing alternative:** Even without an Apple Developer account, `lunabridge-daemon` automatically streams **NDI v5** (`--ndi`, works in OBS Studio with the `obs-ndi` plugin / NDI Studio Monitor) and **MJPEG/PNG** (`http://127.0.0.1:8421/mjpeg`, usable as an OBS Browser Source or VLC stream) right out of the box!

## Building & Signing (when you have an Apple Developer ID)

1. Package `LunaCameraProvider.swift` + `RingReader.swift` as `LunaBridge.app/Contents/Library/SystemExtensions/com.lunabridge.daemon.camera.systemextension` with `Info.plist`.
2. Package `LunaBridgeHostApp.swift` as `LunaBridge.app/Contents/MacOS/LunaBridgeHost`.
3. Sign the extension with `LunaCameraExtension.entitlements` and the host app with `LunaBridgeHost.entitlements`, then open `LunaBridge.app` and click **Activate Camera Extension**.

To compile-check the extension Swift code locally without signing:

```bash
make vcam-macos
```

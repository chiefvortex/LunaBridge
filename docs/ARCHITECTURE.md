# Architecture

LunaBridge separates **provably pure protocol & video math** from **thin OS I/O shims**, following CleverLang's capability-budget architecture:

## Workspace Packages (`clever.toml`)

1. `packages/luna-crypto`
   - Constant-time P-256 ECDH, HKDF-SHA256, and AES-128-GCM for Insta360 BLE pairing (`0x2b` framing).
   - Verified with `clever secrets` (zero secret-dependent branches/memory accesses) and `clever test-pkg`.

2. `packages/luna-proto`
   - Pure UCD2 frame parser/encoder (`0x04C11DB7` 4-round MSB-first checksum), protobuf varint/wire codecs, Annex-B HEVC NAL splitter, gimbal/zoom/capture/image/AF/DeepTrack codecs, `ParkedFrameDetector`, and `ReplayBuffer`.
   - Core arithmetic/bounds laws formally proven in `packages/luna-proto/proofs/proto_laws.clvr` via `clever prove`.

3. `packages/luna-platform`
   - Thin C11 FFI bindings to `native/shim/luna_os_shim.c`:
     - Interface-pinned TCP (`IP_BOUND_IF` on macOS, `SO_BINDTODEVICE` on Linux) + `networksetup -listallhardwareports` Wi-Fi auto-detection.
     - `VideoToolbox` subprocess decoder (`luna-vt-decode` on macOS) and `ffmpeg` decoder (Linux / fallback) + deterministic `--decoder=stub` generator.
     - Lock-free POSIX shared-memory `LBR1` FrameRing (4096-byte header + 16-slot NV12 ring).
     - Linux `v4l2loopback` NV12 writer (`/dev/video10`).
     - Subprocess stdio bridges for native BLE helpers (`native/ble-macos/LunaBleHelper.swift`, `native/ble-linux/luna_ble_bluez.py`).

4. `packages/luna-daemon` & `cmd/{daemon,probe}`
   - Non-blocking HTTP/1.1 control server (`io.net`) serving JSON control endpoints (`127.0.0.1:8421`) and `/frame.nv12`.
   - `lunabridge-daemon`: Main camera-to-shm/v4l2/HTTP bridge.
   - `lunabridge-probe`: Inspects network adapters, BLE cameras, TCP endpoints, or `LBR1` shared-memory `writeSeq`.

5. `native/macos-vcam/App` & `native/macos-vcam/LunaCameraProvider.swift`
   - Native SwiftUI + `MetalNV12View` macOS Continuity UI with 30 Hz `RingReader` playout pacing, DeepTrack reticle/click-to-track overlay, GPU color grading, zero-cert hardware-JPEG MJPEG server (`127.0.0.1:8422`), and CoreMediaIO Camera Extension (`org.lunabridge.vcam.camera`).

## Shared-Memory FrameRing (`LBR1`)

`lunabridge-daemon` writes NV12 frames into `/LunaBridgeFrames` (`shm_open` + `mmap`):
- Bytes `0..4095`: `luna_ring_hdr_t` (`magic = 0x3142524C`, `version = 2`, `width`, `height`, `stride`, `frameBytes`, `slots`, `writeSeq` barrier).
- Bytes `4096..`: 16 packed NV12 slots read lock-free by `native/macos-vcam/RingReader.swift`.

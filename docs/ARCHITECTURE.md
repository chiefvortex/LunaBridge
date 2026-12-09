# Architecture

LunaBridge separates **provably pure protocol & video math** from **thin OS I/O shims**, following CleverLang's capability-budget architecture:

## Workspace Packages (`clever.toml`)

1. `packages/luna-crypto`
   - Constant-time P-256 ECDH, HKDF-SHA256, and AES-128-GCM for Insta360 BLE pairing (`0x2b` framing).
   - Verified with `clever secrets` (zero secret-dependent branches/memory accesses) and `clever test-pkg`.

2. `packages/luna-proto`
   - Pure UCD2 frame parser/encoder (`0x04C11DB7` 4-round MSB-first checksum), protobuf varint/wire codecs, Annex-B HEVC NAL splitter, gimbal/zoom/capture/image/DeepTrack/file-list codecs, A-B `PatrolRunner`, `ParkedFrameDetector`, `ReplayBuffer`, and uncompressed `PngWriter`.
   - Core arithmetic/bounds laws formally proven in `packages/luna-proto/proofs/proto_laws.clvr` via `clever prove`.

3. `packages/luna-platform`
   - Thin C11 FFI bindings to `native/shim/luna_os_shim.c`:
     - Interface-pinned TCP (`IP_BOUND_IF` on macOS, `SO_BINDTODEVICE` on Linux) so multiple `192.168.42.1` cameras never collide.
     - `ffmpeg` pipe decoder (`videotoolbox` / `vaapi` / `cuda` / CPU) + deterministic `--decoder=stub` animated NV12 generator.
     - Lock-free POSIX shared-memory `LBR1` FrameRing (4096-byte header + NV12 ring slots).
     - Dynamic `dlopen` NDI v5 sender + tally reader (zero build-time SDK linkage).
     - Linux `v4l2loopback` NV12 writer (`/dev/video10`).
     - Subprocess stdio bridges for native BLE helpers (`native/ble-macos/LunaBleHelper.swift`, `native/ble-linux/luna_ble_bluez.py`).

4. `packages/luna-daemon` & `cmd/{daemon,mock,probe,ctl}`
   - Non-blocking HTTP/1.1 control server (`io.net`) serving `webui/index.html` and REST endpoints compatible with `lunabridge-ctl` and Elgato Stream Deck.
   - `lunabridge-daemon`: Main camera-to-vcam/NDI/HTTP bridge.
   - `lunabridge-mock`: Standalone mock TCP 6666 camera streaming `tests/fixtures/preview.hevc` & `tests/fixtures/get-file-list-real.hex`.
   - `lunabridge-probe`: Inspects network adapters, BLE cameras, TCP endpoints, or `LBR1` shared-memory `writeSeq`.
   - `lunabridge-ctl`: CLI controller for scripts and hardware macro pads.

## Shared-Memory FrameRing (`LBR1`)

`lunabridge-daemon` writes NV12 frames into `/LunaBridgeFrames` (`shm_open` + `mmap`):
- Bytes `0..4095`: `luna_ring_hdr_t` (`magic = 0x3142524C`, `version = 2`, `width`, `height`, `stride`, `frameBytes`, `slots`, `writeSeq` barrier).
- Bytes `4096..`: packed NV12 slots read lock-free by `native/macos-vcam/RingReader.swift`.

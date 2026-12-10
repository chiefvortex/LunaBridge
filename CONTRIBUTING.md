# Contributing to LunaBridge (macOS & Linux)

Thank you for helping improve open-source camera tooling for the Insta360 Luna Ultra!

## Development Setup

1. Install [CleverLang](https://cleverlang.org/) (`clever >= 0.2.1`) and Xcode (macOS) or `clang` + `ffmpeg` (Linux).
2. Clone and checkout branch `mac-linux-clever`.
3. Verify proofs, tests, and native builds locally:

```bash
make prove
make test
make build vt-macos ble-macos vcam-macos check-linux-c11
```

## Guidelines

- Keep all protocol logic pure and side-effect free inside `packages/luna-proto/`.
- Put OS-specific syscalls (`getifaddrs`, `shm_open`, `v4l2loopback`) in `native/shim/luna_os_shim.{h,c}` and declare `pure extern fun` wrappers with explicit `models` in `packages/luna-platform/`.
- Keep the macOS SwiftUI stage clean and verify `make check-linux-c11` passes with zero warnings. Never hardcode local user paths, team IDs, or hardware serials.
- Refresh package lockfiles with `clever lock --accept` when changing `.clvr` signatures across workspace packages.

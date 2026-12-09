# Contributing to LunaBridge (macOS & Linux)

Thank you for helping improve open-source camera tooling for the Insta360 Luna Ultra!

## Development Setup

1. Install [CleverLang](https://cleverlang.org/) (`clever >= 0.2.1`).
2. Clone and checkout branch `mac-linux-clever`.
3. Build and test everything locally:

```bash
make prove   # Formal BV proofs + constant-time secret analysis
make test    # Package unit & integration suites
make build   # Native daemon + CLI tools in ./build/
```

## Guidelines

- Keep all protocol logic pure and side-effect free inside `packages/luna-proto/`.
- Put OS-specific syscalls (`getifaddrs`, `shm_open`, `v4l2loopback`, `dlopen` NDI) in `native/shim/luna_os_shim.{h,c}` and declare `pure extern fun` wrappers with explicit `models` in `packages/luna-platform/`.
- Verify zero C11 warnings on macOS & Linux (`make check-linux-c11`) and never hardcode local user paths.
- Keep commits scoped by layer (`luna-crypto`, `luna-proto`, `luna-platform`, `luna-daemon`, `webui`, `packaging`).

CLEVER ?= clever
CLANG ?= clang
SWIFTC ?= swiftc
PYTHON ?= python3

SHIM_C := native/shim/luna_os_shim.c
BUILD_DIR := build
CLEVER_TARGETS ?= $(HOME)/.clever/toolchains/current/lib/targets

.PHONY: all build prove test ble-macos vt-macos vcam-macos check-linux-c11 install-macos install-linux clean

all: build

PROTO_CLVR := $(wildcard packages/luna-proto/src/*.clvr)
PLAT_CLVR := $(wildcard packages/luna-platform/src/*.clvr)

build: $(BUILD_DIR)/lunabridge-daemon $(BUILD_DIR)/lunabridge-mock $(BUILD_DIR)/lunabridge-probe $(BUILD_DIR)/lunabridge-ctl

$(BUILD_DIR)/lunabridge-daemon: cmd/daemon/main.clvr packages/luna-daemon/src/*.clvr $(PROTO_CLVR) $(PLAT_CLVR) $(SHIM_C)
	@mkdir -p $(BUILD_DIR)
	$(CLEVER) c cmd/daemon/main.clvr --caps=host --exe --link $(SHIM_C) -o $@

$(BUILD_DIR)/lunabridge-mock: cmd/mock/main.clvr packages/luna-daemon/src/mock_server.clvr $(PROTO_CLVR) $(PLAT_CLVR) $(SHIM_C)
	@mkdir -p $(BUILD_DIR)
	$(CLEVER) c cmd/mock/main.clvr --caps=host --exe --link $(SHIM_C) -o $@

$(BUILD_DIR)/lunabridge-probe: cmd/probe/main.clvr packages/luna-daemon/src/probe_cli.clvr $(PROTO_CLVR) $(PLAT_CLVR) $(SHIM_C)
	@mkdir -p $(BUILD_DIR)
	$(CLEVER) c cmd/probe/main.clvr --caps=host --exe --link $(SHIM_C) -o $@

$(BUILD_DIR)/lunabridge-ctl: cmd/ctl/main.clvr packages/luna-daemon/src/ctl_cli.clvr $(PROTO_CLVR) $(PLAT_CLVR) $(SHIM_C)
	@mkdir -p $(BUILD_DIR)
	$(CLEVER) c cmd/ctl/main.clvr --caps=host --exe --link $(SHIM_C) -o $@

ble-macos:
	@mkdir -p $(BUILD_DIR)
	$(SWIFTC) -O native/ble-macos/LunaBleHelper.swift -o $(BUILD_DIR)/luna-ble-macos

vt-macos:
	@mkdir -p $(BUILD_DIR)
	$(SWIFTC) -O native/macos-decode/LunaVtDecoder.swift -o $(BUILD_DIR)/luna-vt-decode

vcam-macos:
	@mkdir -p $(BUILD_DIR)
	$(SWIFTC) -parse-as-library -typecheck native/macos-vcam/RingReader.swift native/macos-vcam/LunaCameraProvider.swift
	$(SWIFTC) -parse-as-library -typecheck native/macos-vcam/LunaBridgeHostApp.swift
	$(SWIFTC) -emit-object -parse-as-library native/macos-vcam/RingReader.swift -o $(BUILD_DIR)/RingReader.o

prove:
	$(CLEVER) prove packages/luna-proto/proofs/proto_laws.clvr
	$(CLEVER) secrets packages/luna-crypto/src/p256.clvr

test:
	$(CLEVER) test-pkg packages/luna-crypto
	$(CLEVER) test-pkg packages/luna-proto
	$(CLEVER) test-pkg packages/luna-daemon
	$(PYTHON) -m py_compile native/ble-linux/luna_ble_bluez.py

check-linux-c11:
	@mkdir -p $(BUILD_DIR)
	$(CLANG) -std=c11 -O2 -Wall -Wextra -Werror --target=x86_64-linux-musl -nostdinc \
		-isystem $(CLEVER_TARGETS)/linux-x86_64/include \
		-isystem $(CLEVER_TARGETS)/clang/include \
		-c $(SHIM_C) -o $(BUILD_DIR)/check-shim-x86_64.o
	$(CLANG) -std=c11 -O2 -Wall -Wextra -Werror --target=aarch64-linux-musl -nostdinc \
		-isystem $(CLEVER_TARGETS)/linux-arm64/include \
		-isystem $(CLEVER_TARGETS)/clang/include \
		-c $(SHIM_C) -o $(BUILD_DIR)/check-shim-arm64.o

install-macos: build ble-macos vt-macos
	bash packaging/macos/install.sh

install-linux: build
	bash packaging/linux/install.sh

clean:
	rm -rf $(BUILD_DIR) out packages/*/build cmd/*/build native/ble-linux/__pycache__

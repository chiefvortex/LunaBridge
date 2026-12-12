#!/usr/bin/env python3
"""BlueZ/bleak stdio BLE helper for LunaBridge on Linux (`BE80` / `BE81` / `BE82`).

Implements the identical line protocol used by `native/ble-macos/LunaBleHelper.swift`:
  SCAN <seconds>
  CONNECT <bt_address>
  WRITE <hex_bytes>
  QUIT
"""

import asyncio
import sys

SERVICE_UUID = "0000be80-0000-1000-8000-00805f9b34fb"
WRITE_UUID = "0000be81-0000-1000-8000-00805f9b34fb"
NOTIFY_UUID = "0000be82-0000-1000-8000-00805f9b34fb"


def sanitize_token(s: str) -> str:
    return s.replace("\r", "_").replace("\n", "_").replace("\t", "_").replace(" ", "_")


def emit(line: str) -> None:
    clean = line.replace("\r", " ").replace("\n", " ")
    sys.stdout.write(clean + "\n")
    sys.stdout.flush()


async def main() -> int:
    try:
        from bleak import BleakClient, BleakScanner
    except ImportError:
        emit("ERROR missing_bleak_install_with_pip_install_bleak")
        return 1

    client = None

    def on_notify(_sender: int, data: bytearray) -> None:
        emit("NOTIFY " + bytes(data).hex())

    loop = asyncio.get_running_loop()
    reader = asyncio.StreamReader()
    protocol = asyncio.StreamReaderProtocol(reader)
    await loop.connect_read_pipe(lambda: protocol, sys.stdin)

    try:
        while True:
            raw = await reader.readline()
            if not raw:
                break
            line = raw.decode("utf-8", errors="replace").strip()
            if not line:
                continue
            parts = line.split(None, 1)
            cmd = parts[0].upper()
            arg = parts[1] if len(parts) > 1 else ""

            try:
                if cmd == "SCAN":
                    secs = float(arg) if arg else 6.0
                    devices = await BleakScanner.discover(timeout=max(0.5, secs), return_adv=True)
                    for dev, adv in devices.values():
                        uuids = [u.lower() for u in (adv.service_uuids or [])]
                        name = sanitize_token(adv.local_name or dev.name or "Luna")
                        if SERVICE_UUID in uuids or "luna" in name.lower():
                            rssi = adv.rssi if adv.rssi is not None else -90
                            emit(f"FOUND {dev.address} {rssi} {name}")
                    emit("SCAN_DONE")

                elif cmd == "CONNECT":
                    addr = arg.strip()
                    if client is not None and client.is_connected:
                        await client.disconnect()
                    client = BleakClient(addr)
                    await client.connect()
                    await client.start_notify(NOTIFY_UUID, on_notify)
                    emit(f"CONNECTED {addr}")

                elif cmd == "WRITE":
                    if client is None or not client.is_connected:
                        emit("ERROR not_connected")
                        continue
                    payload = bytes.fromhex(arg.strip())
                    await client.write_gatt_char(WRITE_UUID, payload, response=False)
                    emit(f"WRITTEN {len(payload)}")

                elif cmd == "QUIT":
                    break

                else:
                    emit("ERROR unknown_cmd")
            except Exception as exc:
                emit("ERROR " + sanitize_token(str(exc) or exc.__class__.__name__))
    finally:
        if client is not None and client.is_connected:
            await client.disconnect()

    return 0


if __name__ == "__main__":
    raise SystemExit(asyncio.run(main()))

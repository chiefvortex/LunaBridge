import Foundation
import CoreBluetooth

// CoreBluetooth stdio bridge for LunaBridge (`BE80` / `BE81` / `BE82`).
// Stdin commands:
//   SCAN <seconds>
//   CONNECT <peripheral_uuid>
//   WRITE <hex_bytes>
//   QUIT
// Stdout events:
//   FOUND <uuid> <rssi> <name>
//   SCAN_DONE
//   CONNECTED <uuid>
//   NOTIFY <hex_bytes>
//   WRITTEN <len>
//   ERROR <message>

private let serviceUUID = CBUUID(string: "BE80")
private let writeUUID = CBUUID(string: "BE81")
private let notifyUUID = CBUUID(string: "BE82")

private func emit(_ line: String) {
    FileHandle.standardOutput.write(Data((line + "\n").utf8))
}

private func hexToData(_ hex: String) -> Data? {
    let clean = hex.trimmingCharacters(in: .whitespacesAndNewlines)
    guard clean.count % 2 == 0 else { return nil }
    var out = Data(capacity: clean.count / 2)
    var idx = clean.startIndex
    while idx < clean.endIndex {
        let next = clean.index(idx, offsetBy: 2)
        guard let byte = UInt8(clean[idx..<next], radix: 16) else { return nil }
        out.append(byte)
        idx = next
    }
    return out
}

private func dataToHex(_ data: Data) -> String {
    data.map { String(format: "%02x", $0) }.joined()
}

final class LunaBleBridge: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    private var central: CBCentralManager!
    private var discovered: [UUID: CBPeripheral] = [:]
    private var activePeripheral: CBPeripheral?
    private var writeChar: CBCharacteristic?
    private var notifyChar: CBCharacteristic?
    private var pendingCommand: (() -> Void)?
    private var scanTimer: Timer?

    private var connectedEmitted = false
    private var scanningActive = false

    override init() {
        super.init()
        self.central = CBCentralManager(delegate: self, queue: .main)
    }

    func handleLine(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return }
        let parts = trimmed.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
        let cmd = String(parts[0]).uppercased()
        let arg = parts.count > 1 ? String(parts[1]) : ""

        switch cmd {
        case "SCAN":
            let secs = Double(arg) ?? 6.0
            runWhenReady { [weak self] in self?.startScan(seconds: secs) }
        case "CONNECT":
            runWhenReady { [weak self] in self?.connect(uuidString: arg) }
        case "WRITE":
            guard let payload = hexToData(arg) else {
                emit("ERROR invalid_hex")
                return
            }
            writeChunk(payload)
        case "QUIT":
            if let p = activePeripheral { central.cancelPeripheralConnection(p) }
            CFRunLoopStop(CFRunLoopGetMain())
            exit(0)
        default:
            emit("ERROR unknown_cmd")
        }
    }

    private func runWhenReady(_ action: @escaping () -> Void) {
        if central.state == .poweredOn {
            action()
        } else {
            pendingCommand = action
        }
    }

    private func startScan(seconds: Double) {
        discovered.removeAll()
        scanTimer?.invalidate()
        scanningActive = true
        central.scanForPeripherals(
            withServices: [serviceUUID],
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
        )
        scanTimer = Timer.scheduledTimer(withTimeInterval: max(0.5, seconds), repeats: false) { [weak self] _ in
            self?.central.stopScan()
            self?.scanningActive = false
            emit("SCAN_DONE")
        }
    }

    private func connect(uuidString: String) {
        guard let uuid = UUID(uuidString: uuidString.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            emit("ERROR invalid_uuid")
            return
        }
        connectedEmitted = false
        if let known = discovered[uuid] ?? central.retrievePeripherals(withIdentifiers: [uuid]).first {
            activePeripheral = known
            known.delegate = self
            central.connect(known, options: nil)
        } else {
            emit("ERROR peripheral_not_found")
        }
    }

    private func writeChunk(_ data: Data) {
        guard let peripheral = activePeripheral, let char = writeChar else {
            emit("ERROR not_connected")
            return
        }
        let type: CBCharacteristicWriteType = char.properties.contains(.writeWithoutResponse)
            ? .withoutResponse
            : .withResponse
        peripheral.writeValue(data, for: char, type: type)
        if type == .withoutResponse {
            emit("WRITTEN \(data.count)")
        }
    }

    // MARK: - CBCentralManagerDelegate

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state == .poweredOn, let pending = pendingCommand {
            pendingCommand = nil
            pending()
        } else if central.state == .unauthorized || central.state == .unsupported {
            emit("ERROR bluetooth_\(central.state.rawValue)")
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String: Any], rssi RSSI: NSNumber) {
        discovered[peripheral.identifier] = peripheral
        let rawName = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? peripheral.name ?? "Luna"
        let cleanName = rawName.replacingOccurrences(of: " ", with: "_")
        emit("FOUND \(peripheral.identifier.uuidString) \(RSSI.intValue) \(cleanName)")
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        writeChar = nil
        notifyChar = nil
        peripheral.discoverServices([serviceUUID])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        emit("ERROR connect_failed_\(error?.localizedDescription ?? "unknown")")
    }

    // MARK: - CBPeripheralDelegate

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard error == nil, let services = peripheral.services else {
            emit("ERROR discover_services")
            return
        }
        for svc in services where svc.uuid == serviceUUID {
            peripheral.discoverCharacteristics([writeUUID, notifyUUID], for: svc)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard error == nil, let chars = service.characteristics else {
            emit("ERROR discover_chars")
            return
        }
        for c in chars {
            if c.uuid == writeUUID { writeChar = c }
            if c.uuid == notifyUUID {
                notifyChar = c
                peripheral.setNotifyValue(true, for: c)
            }
        }
        if writeChar != nil && notifyChar == nil && !connectedEmitted {
            connectedEmitted = true
            emit("CONNECTED \(peripheral.identifier.uuidString)")
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        if let error = error {
            emit("ERROR notify_\(error.localizedDescription)")
            return
        }
        if characteristic.uuid == notifyUUID && characteristic.isNotifying && writeChar != nil && !connectedEmitted {
            connectedEmitted = true
            emit("CONNECTED \(peripheral.identifier.uuidString)")
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard error == nil, let value = characteristic.value else { return }
        emit("NOTIFY \(dataToHex(value))")
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        if let error = error {
            emit("ERROR write_\(error.localizedDescription)")
        } else {
            emit("WRITTEN 0")
        }
    }
}

let bridge = LunaBleBridge()

DispatchQueue.global(qos: .userInitiated).async {
    while let line = readLine(strippingNewline: true) {
        DispatchQueue.main.async {
            bridge.handleLine(line)
        }
    }
    DispatchQueue.main.async {
        exit(0)
    }
}

RunLoop.main.run()

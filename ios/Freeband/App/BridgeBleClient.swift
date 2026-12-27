import CoreBluetooth
import Foundation

/// Dedicated BLE Central client that talks ONLY to the Windows BleHid.Cli custom GATT service
/// (7B100001-...) so iPhone -> Laptop commands bypass Wi-Fi / IP / routers completely.
/// Kept completely separate from BandLink's CBCentralManager so Band 10 BLE V2 is untouched.
final class BridgeBleClient: NSObject, ObservableObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    static let serviceUUID = CBUUID(string: "7B100001-8F3A-4C9E-A510-BADC0FFEE001")
    static let commandCharUUID = CBUUID(string: "7B100002-8F3A-4C9E-A510-BADC0FFEE002")

    @Published private(set) var status: String = "Off"
    @Published private(set) var isReady: Bool = false

    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var commandChar: CBCharacteristic?
    private var wanted = false
    private var pendingPayload: (data: Data, action: String)?
    private var logHandler: (@MainActor (String) -> Void)?

    func setActive(_ active: Bool, note: @escaping @MainActor (String) -> Void) {
        logHandler = note
        wanted = active
        if active {
            if central == nil {
                central = CBCentralManager(delegate: self, queue: .main)
                status = "Starting…"
                emit("remote-ble: starting central")
            } else {
                startScanOrConnect()
            }
        } else {
            stop()
        }
    }

    private func stop() {
        central?.stopScan()
        if let p = peripheral {
            central?.cancelPeripheralConnection(p)
        }
        peripheral = nil
        commandChar = nil
        pendingPayload = nil
        isReady = false
        status = "Off"
    }

    private func emit(_ text: String) {
        guard let handler = logHandler else { return }
        Task { @MainActor in handler(text) }
    }

    private func startScanOrConnect() {
        guard wanted, let central else { return }
        guard central.state == .poweredOn else {
            status = "Bluetooth off"
            return
        }
        if isReady { return }
        if let p = peripheral, p.state == .connected {
            p.discoverServices([Self.serviceUUID])
            return
        }
        if let p = peripheral, p.state == .connecting {
            status = "Connecting…"
            return
        }
        status = "Scanning…"
        central.scanForPeripherals(withServices: [Self.serviceUUID], options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
        emit("remote-ble: scanning for laptop bridge")
    }

    /// Returns true if sent immediately or queued for imminent delivery over BLE.
    func send(action: String, token: String, note: @escaping @MainActor (String) -> Void) -> Bool {
        logHandler = note
        let text = token.isEmpty ? action : "\(token):\(action)"
        guard let data = text.data(using: .utf8) else { return false }

        if isReady, let p = peripheral, let ch = commandChar {
            let writeType: CBCharacteristicWriteType = ch.properties.contains(.write) ? .withResponse : .withoutResponse
            p.writeValue(data, for: ch, type: writeType)
            emit("remote-ble: -> \(action)")
            return true
        }

        if wanted {
            pendingPayload = (data, action)
            startScanOrConnect()
            emit("remote-ble: queued \(action) (status: \(status))")
        }
        return false
    }

    // MARK: - CBCentralManagerDelegate

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            startScanOrConnect()
        case .poweredOff:
            isReady = false
            commandChar = nil
            status = "Bluetooth off"
        case .unauthorized:
            status = "Unauthorized"
        default:
            status = "Waiting BT…"
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard wanted else { return }
        central.stopScan()
        self.peripheral = peripheral
        peripheral.delegate = self
        status = "Connecting…"
        emit("remote-ble: found \(peripheral.name ?? "laptop") (RSSI \(RSSI))")
        central.connect(peripheral, options: nil)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        status = "Discovering…"
        emit("remote-ble: connected to \(peripheral.name ?? "laptop")")
        peripheral.discoverServices([Self.serviceUUID])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        isReady = false
        commandChar = nil
        self.peripheral = nil
        status = "Retry…"
        emit("remote-ble: connect failed: \(error?.localizedDescription ?? "unknown")")
        guard wanted else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            self?.startScanOrConnect()
        }
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        isReady = false
        commandChar = nil
        self.peripheral = nil
        status = wanted ? "Reconnecting…" : "Off"
        emit("remote-ble: disconnected (\(error?.localizedDescription ?? "clean"))")
        guard wanted else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            self?.startScanOrConnect()
        }
    }

    // MARK: - CBPeripheralDelegate

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        if let error {
            emit("remote-ble: discoverServices error: \(error.localizedDescription)")
            return
        }
        guard let svc = peripheral.services?.first(where: { $0.uuid == Self.serviceUUID }) else {
            emit("remote-ble: service not found on laptop")
            return
        }
        peripheral.discoverCharacteristics([Self.commandCharUUID], for: svc)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        if let error {
            emit("remote-ble: discoverChars error: \(error.localizedDescription)")
            return
        }
        guard let ch = service.characteristics?.first(where: { $0.uuid == Self.commandCharUUID }) else {
            emit("remote-ble: command char not found")
            return
        }
        commandChar = ch
        isReady = true
        status = "Connected (\(peripheral.name ?? "Laptop"))"
        emit("remote-ble: ready")

        if let pending = pendingPayload {
            pendingPayload = nil
            let writeType: CBCharacteristicWriteType = ch.properties.contains(.write) ? .withResponse : .withoutResponse
            peripheral.writeValue(pending.data, for: ch, type: writeType)
            emit("remote-ble: flushed \(pending.action)")
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        if let error {
            emit("remote-ble: write failed: \(error.localizedDescription)")
        } else {
            emit("remote-ble: ACK ok")
        }
    }
}

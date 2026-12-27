import CoreBluetooth
import Foundation

/// BLE Peripheral hosted on iPhone ONLY for custom remote service 7B100001-... (no 0x1812!).
/// Windows connects TO the iPhone as a Central and subscribes to Notify, so the iPhone NEVER
/// sees Windows' 0x1812 HID service -> ZERO pairing popup, ZERO hidden iPhone keyboard, ZERO Wi-Fi!
final class BridgeBleClient: NSObject, ObservableObject, CBPeripheralManagerDelegate {
    static let serviceUUID = CBUUID(string: "7B100001-8F3A-4C9E-A510-BADC0FFEE001")
    static let commandCharUUID = CBUUID(string: "7B100002-8F3A-4C9E-A510-BADC0FFEE002")

    @Published private(set) var status: String = "Off"
    @Published private(set) var isReady: Bool = false

    private var manager: CBPeripheralManager?
    private var commandChar: CBMutableCharacteristic?
    private var serviceAdded = false
    private var wanted = false
    private var subscriberCount = 0
    private var pendingPayload: (data: Data, action: String)?
    private var logHandler: (@MainActor (String) -> Void)?

    func setActive(_ active: Bool, note: @escaping @MainActor (String) -> Void) {
        logHandler = note
        wanted = active
        if active {
            if manager == nil {
                manager = CBPeripheralManager(delegate: self, queue: .main)
                status = "Starting…"
                emit("remote-ble: starting peripheral")
            } else {
                ensureServiceAndAdvertising()
            }
        } else {
            stop()
        }
    }

    private func stop() {
        manager?.stopAdvertising()
        subscriberCount = 0
        pendingPayload = nil
        isReady = false
        status = "Off"
    }

    private func emit(_ text: String) {
        guard let handler = logHandler else { return }
        Task { @MainActor in handler(text) }
    }

    private func ensureServiceAndAdvertising() {
        guard wanted, let manager else { return }
        guard manager.state == .poweredOn else {
            status = manager.state == .poweredOff ? "Bluetooth off" : "Waiting BT…"
            return
        }

        if !serviceAdded {
            let ch = CBMutableCharacteristic(
                type: Self.commandCharUUID,
                properties: [.notify],
                value: nil,
                permissions: []
            )
            let svc = CBMutableService(type: Self.serviceUUID, primary: true)
            svc.characteristics = [ch]
            commandChar = ch
            serviceAdded = true
            manager.add(svc)
            status = "Adding service…"
            return
        }

        if !manager.isAdvertising {
            manager.startAdvertising([
                CBAdvertisementDataServiceUUIDsKey: [Self.serviceUUID],
                CBAdvertisementDataLocalNameKey: "FreebandRemote"
            ])
            status = subscriberCount > 0 ? "Connected (Laptop)" : "Advertising…"
        }
    }

    /// Returns true if sent immediately or queued for imminent delivery via BLE Notify.
    func send(action: String, token: String, note: @escaping @MainActor (String) -> Void) -> Bool {
        logHandler = note
        let text = token.isEmpty ? action : "\(token):\(action)"
        guard let data = text.data(using: .utf8) else { return false }

        if isReady, let manager, let ch = commandChar {
            let sent = manager.updateValue(data, for: ch, onSubscribedCentrals: nil)
            if sent {
                emit("remote-ble: notify -> \(action)")
            } else {
                pendingPayload = (data, action)
                emit("remote-ble: queued \(action) (tx busy)")
            }
            return true
        }

        if wanted {
            pendingPayload = (data, action)
            ensureServiceAndAdvertising()
            emit("remote-ble: waiting for laptop (\(status))")
        }
        return false
    }

    // MARK: - CBPeripheralManagerDelegate

    func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        switch peripheral.state {
        case .poweredOn:
            ensureServiceAndAdvertising()
        case .poweredOff:
            isReady = false
            subscriberCount = 0
            status = "Bluetooth off"
        case .unauthorized:
            status = "Unauthorized"
        default:
            status = "Waiting BT…"
        }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didAdd service: CBService, error: Error?) {
        if let error {
            serviceAdded = false
            status = "Service error"
            emit("remote-ble: add service failed: \(error.localizedDescription)")
            return
        }
        emit("remote-ble: service ready, advertising...")
        ensureServiceAndAdvertising()
    }

    func peripheralManagerDidStartAdvertising(_ peripheral: CBPeripheralManager, error: Error?) {
        if let error {
            emit("remote-ble: adv error: \(error.localizedDescription)")
            return
        }
        status = subscriberCount > 0 ? "Connected (Laptop)" : "Waiting for laptop…"
        emit("remote-ble: advertising started")
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral, didSubscribeTo characteristic: CBCharacteristic) {
        subscriberCount += 1
        isReady = true
        status = "Connected (Laptop)"
        emit("remote-ble: laptop subscribed!")

        if let pending = pendingPayload, let ch = commandChar {
            pendingPayload = nil
            let sent = peripheral.updateValue(pending.data, for: ch, onSubscribedCentrals: nil)
            emit("remote-ble: flushed \(pending.action) (sent=\(sent))")
        }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral, didUnsubscribeFrom characteristic: CBCharacteristic) {
        subscriberCount = max(0, subscriberCount - 1)
        isReady = subscriberCount > 0
        status = isReady ? "Connected (Laptop)" : (wanted ? "Waiting for laptop…" : "Off")
        emit("remote-ble: laptop unsubscribed")
        if wanted && !isReady {
            ensureServiceAndAdvertising()
        }
    }

    func peripheralManagerIsReady(toUpdateSubscribers peripheral: CBPeripheralManager) {
        guard let pending = pendingPayload, let ch = commandChar else { return }
        pendingPayload = nil
        let sent = peripheral.updateValue(pending.data, for: ch, onSubscribedCentrals: nil)
        emit("remote-ble: retry flush \(pending.action) (sent=\(sent))")
    }
}

import CoreBluetooth
import Foundation
import Observation

/// Publishes only the Wi-Fi endpoint and certificate identity while the pairing sheet is open.
@MainActor @Observable final class BluetoothPairing: NSObject, @preconcurrency CBPeripheralManagerDelegate {
    private static let serviceID = CBUUID(string: "781D997A-5160-46D1-ABCA-B35B7928F44E")
    private static let endpointID = CBUUID(string: "781D997B-5160-46D1-ABCA-B35B7928F44E")
    @ObservationIgnored private var peripheral: CBPeripheralManager?
    var status = ""
    let fingerprint: String

    init?(pairingURI: String) {
        guard var url = URLComponents(string: pairingURI),
              let fields = url.queryItems, let fp = fields.first(where: { $0.name == "fp" })?.value else { return nil }
        url.queryItems = fields.filter { $0.name != "code" }
        guard let hint = url.string else { return nil }
        fingerprint = String(fp.prefix(16)).uppercased()
        endpoint = Data(hint.utf8)
        super.init()
        peripheral = CBPeripheralManager(delegate: self, queue: .main)
    }

    private let endpoint: Data

    func stop() {
        peripheral?.stopAdvertising()
        peripheral?.removeAllServices()
        peripheral?.delegate = nil
        peripheral = nil
    }

    func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        switch peripheral.state {
        case .poweredOn:
            let service = CBMutableService(type: Self.serviceID, primary: true)
            service.characteristics = [CBMutableCharacteristic(type: Self.endpointID, properties: .read, value: endpoint, permissions: .readable)]
            peripheral.add(service)
            status = "Starting Bluetooth discovery…"
        case .poweredOff: status = "Turn on Bluetooth to pair nearby."
        case .unauthorized: status = "Allow Orbit to use Bluetooth in System Settings."
        case .unsupported: status = "Bluetooth pairing is unavailable on this Mac."
        default: status = "Waiting for Bluetooth…"
        }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didAdd service: CBService, error: (any Error)?) {
        guard error == nil else { status = "Bluetooth discovery could not start."; return }
        let hostname = Host.current().localizedName ?? "Mac"
        // Reserve space for the full service UUID so Android's filter can see it.
        let name = String(bytes: hostname.utf8.prefix(8), encoding: .utf8) ?? "Orbit"
        peripheral.startAdvertising([CBAdvertisementDataServiceUUIDsKey: [Self.serviceID], CBAdvertisementDataLocalNameKey: name])
    }

    func peripheralManagerDidStartAdvertising(_ peripheral: CBPeripheralManager, error: (any Error)?) {
        status = error == nil ? "Select this Mac in Orbit on your phone, then enter the code above." : "Bluetooth discovery could not start."
    }
}

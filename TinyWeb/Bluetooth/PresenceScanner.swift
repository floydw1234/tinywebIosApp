import CoreBluetooth
import Foundation

/// One radio sighting of a joining phone advertising the
/// presence service.
public struct PresenceDiscovery: Identifiable, Equatable {
    public var id: UUID // CBPeripheral identifier
    public var serviceData: Data
    public var rssi: Int
    /// Display name read from the NAME characteristic, once a
    /// connection has read it.
    public var name: String?

    public init(id: UUID, serviceData: Data, rssi: Int, name: String? = nil) {
        self.id = id
        self.serviceData = serviceData
        self.rssi = rssi
        self.name = name
    }
}

/// The result of one GATT presence exchange: the name read from
/// the joining phone and its device key's signature.
public struct PresenceExchangeResult: Equatable {
    public var joinerName: String?
    public var signature: Data

    public init(joinerName: String?, signature: Data) {
        self.joinerName = joinerName
        self.signature = signature
    }
}

/// Plain failures of one GATT presence exchange. Every message
/// is shown as-is; nothing fails silently.
public enum PresenceExchangeError: Error, Equatable {
    case bluetoothOff
    case permissionDenied
    case unsupported
    case notFoundNearby
    case disconnected
    case missingCharacteristics
    case writeFailed(String)
    case timedOut

    public var plainMessage: String {
        switch self {
        case .bluetoothOff:
            return "Turn on Bluetooth to approve in person."
        case .permissionDenied:
            return "Bluetooth is off for TinyWeb. Open Settings, tap TinyWeb, and turn on Bluetooth, then try again."
        case .unsupported:
            return "This phone cannot use Bluetooth to approve in person. Scan their code instead."
        case .notFoundNearby:
            return "We could not find them nearby anymore. Ask them to keep their waiting screen open and try again."
        case .disconnected, .missingCharacteristics, .writeFailed:
            return "We could not talk to their phone. Move closer together and try again."
        case .timedOut:
            return PresenceFailure.tooLongMessage
        }
    }
}

/// Parent side of Bluetooth presence-proof joining: scans for
/// the presence service while the approve screen is open, and
/// runs the connect / read-name / write-challenge /
/// read-response exchange for one tapped joiner.
public final class PresenceScanner: NSObject, ObservableObject {
    @Published public private(set) var discoveries: [PresenceDiscovery] = []
    @Published public private(set) var bluetoothState: PresenceBluetoothState = .unknown

    private var central: CBCentralManager?
    private var peripherals: [UUID: CBPeripheral] = [:]
    private var wantsScanning = false

    // One exchange at a time (a parent taps one person).
    private var exchangeContinuation: CheckedContinuation<PresenceExchangeResult, Error>?
    private var exchangePeripheral: CBPeripheral?
    private var exchangeChallengeValue: Data?
    private var exchangeName: String?
    private var exchangeNameCharacteristic: CBCharacteristic?
    private var exchangeChallengeCharacteristic: CBCharacteristic?
    private var exchangeResponseCharacteristic: CBCharacteristic?
    private var exchangeWroteChallenge = false
    private var exchangeFinished = false
    private var exchangeTimeout: DispatchWorkItem?

    public override init() { super.init() }

    /// Starts scanning. Creating the central manager is what
    /// asks for Bluetooth permission, so this is only called
    /// while the approve screen is open.
    public func startScanning() {
        wantsScanning = true
        if central == nil {
            central = CBCentralManager(delegate: self, queue: .main)
        } else if central?.state == .poweredOn {
            beginScanning()
        }
    }

    public func stopScanning() {
        wantsScanning = false
        central?.stopScan()
    }

    private func beginScanning() {
        guard let central, wantsScanning, central.state == .poweredOn else { return }
        central.scanForPeripherals(
            withServices: [Presence.serviceUUID],
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: true]
        )
    }

    // MARK: GATT exchange

    /// Connects to one discovered joiner, reads its NAME,
    /// writes `challengeValue` (nonce || our device pubkey) to
    /// CHALLENGE, and returns the signature it provides on
    /// RESPONSE. Throws a plain `PresenceExchangeError`.
    public func runPresenceExchange(
        peripheralId: UUID, challengeValue: Data
    ) async throws -> PresenceExchangeResult {
        guard exchangeContinuation == nil else { throw PresenceExchangeError.disconnected }
        guard let central else { throw PresenceExchangeError.bluetoothOff }
        switch central.state {
        case .poweredOn: break
        case .poweredOff: throw PresenceExchangeError.bluetoothOff
        case .unauthorized: throw PresenceExchangeError.permissionDenied
        case .unsupported: throw PresenceExchangeError.unsupported
        default: throw PresenceExchangeError.bluetoothOff
        }
        guard let peripheral = peripherals[peripheralId] else {
            throw PresenceExchangeError.notFoundNearby
        }
        return try await withCheckedThrowingContinuation { continuation in
            exchangeContinuation = continuation
            exchangePeripheral = peripheral
            exchangeChallengeValue = challengeValue
            exchangeName = nil
            exchangeNameCharacteristic = nil
            exchangeChallengeCharacteristic = nil
            exchangeResponseCharacteristic = nil
            exchangeWroteChallenge = false
            exchangeFinished = false
            peripheral.delegate = self
            let timeout = DispatchWorkItem { [weak self] in
                self?.finishExchange(.failure(PresenceExchangeError.timedOut))
            }
            exchangeTimeout = timeout
            DispatchQueue.main.asyncAfter(deadline: .now() + 20, execute: timeout)
            central.connect(peripheral, options: nil)
        }
    }

    private func finishExchange(_ result: Result<PresenceExchangeResult, Error>) {
        guard !exchangeFinished, let continuation = exchangeContinuation else { return }
        exchangeFinished = true
        exchangeTimeout?.cancel()
        exchangeTimeout = nil
        exchangeContinuation = nil
        if let peripheral = exchangePeripheral {
            central?.cancelPeripheralConnection(peripheral)
        }
        exchangePeripheral = nil
        exchangeChallengeValue = nil
        continuation.resume(with: result)
    }

    private func failExchange(_ error: PresenceExchangeError) {
        finishExchange(.failure(error))
    }

    private func writeChallengeIfReady() {
        guard let peripheral = exchangePeripheral,
              let characteristic = exchangeChallengeCharacteristic,
              let value = exchangeChallengeValue, !exchangeWroteChallenge else { return }
        exchangeWroteChallenge = true
        peripheral.writeValue(value, for: characteristic, type: .withResponse)
    }
}

extension PresenceScanner: CBCentralManagerDelegate {
    public func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            bluetoothState = .ready
            beginScanning()
        case .poweredOff:
            bluetoothState = .bluetoothOff
        case .unauthorized:
            bluetoothState = .permissionDenied
        case .unsupported:
            bluetoothState = .unsupported
        case .resetting:
            bluetoothState = .failed("Bluetooth is restarting. Wait a moment, then try again.")
        case .unknown:
            bluetoothState = .unknown
        @unknown default:
            bluetoothState = .unknown
        }
    }

    public func centralManager(
        _ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any], rssi RSSI: NSNumber
    ) {
        let serviceDataByUUID = advertisementData[CBAdvertisementDataServiceDataKey] as? [CBUUID: Data]
        guard let serviceData = serviceDataByUUID?[Presence.serviceUUID] else { return }
        peripherals[peripheral.identifier] = peripheral
        let sighting = PresenceDiscovery(
            id: peripheral.identifier, serviceData: serviceData, rssi: RSSI.intValue)
        if let index = discoveries.firstIndex(where: { $0.id == sighting.id }) {
            var updated = discoveries[index]
            updated.serviceData = serviceData
            updated.rssi = RSSI.intValue
            discoveries[index] = updated
        } else {
            discoveries.append(sighting)
        }
    }

    public func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard peripheral.identifier == exchangePeripheral?.identifier else { return }
        peripheral.discoverServices([Presence.serviceUUID])
    }

    public func centralManager(
        _ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?
    ) {
        guard peripheral.identifier == exchangePeripheral?.identifier else { return }
        failExchange(.disconnected)
    }

    public func centralManager(
        _ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?
    ) {
        guard peripheral.identifier == exchangePeripheral?.identifier else { return }
        if !exchangeFinished { failExchange(.disconnected) }
    }
}

extension PresenceScanner: CBPeripheralDelegate {
    public func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard peripheral.identifier == exchangePeripheral?.identifier else { return }
        guard error == nil, let service = peripheral.services?.first(where: {
            $0.uuid == Presence.serviceUUID
        }) else {
            failExchange(.missingCharacteristics)
            return
        }
        peripheral.discoverCharacteristics(
            [Presence.nameCharacteristicUUID, Presence.challengeCharacteristicUUID,
             Presence.responseCharacteristicUUID],
            for: service
        )
    }

    public func peripheral(
        _ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?
    ) {
        guard peripheral.identifier == exchangePeripheral?.identifier else { return }
        guard error == nil else { failExchange(.missingCharacteristics); return }
        for characteristic in service.characteristics ?? [] {
            switch characteristic.uuid {
            case Presence.nameCharacteristicUUID:
                exchangeNameCharacteristic = characteristic
            case Presence.challengeCharacteristicUUID:
                exchangeChallengeCharacteristic = characteristic
            case Presence.responseCharacteristicUUID:
                exchangeResponseCharacteristic = characteristic
            default:
                break
            }
        }
        guard exchangeChallengeCharacteristic != nil, exchangeResponseCharacteristic != nil else {
            failExchange(.missingCharacteristics)
            return
        }
        if let nameCharacteristic = exchangeNameCharacteristic {
            peripheral.readValue(for: nameCharacteristic)
        } else {
            writeChallengeIfReady()
        }
    }

    public func peripheral(
        _ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?
    ) {
        guard peripheral.identifier == exchangePeripheral?.identifier else { return }
        if characteristic.uuid == Presence.nameCharacteristicUUID {
            if let value = characteristic.value, error == nil {
                let readName = String(decoding: value, as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                exchangeName = readName.isEmpty ? nil : readName
                if let index = discoveries.firstIndex(where: { $0.id == peripheral.identifier }) {
                    var updated = discoveries[index]
                    updated.name = exchangeName
                    discoveries[index] = updated
                }
            }
            writeChallengeIfReady()
            return
        }
        if characteristic.uuid == Presence.responseCharacteristicUUID {
            guard error == nil, let value = characteristic.value,
                  value.count == Presence.signatureSize else { return }
            finishExchange(.success(PresenceExchangeResult(
                joinerName: exchangeName, signature: value)))
        }
    }

    public func peripheral(
        _ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?
    ) {
        guard peripheral.identifier == exchangePeripheral?.identifier else { return }
        guard characteristic.uuid == Presence.challengeCharacteristicUUID else { return }
        if let error {
            failExchange(.writeFailed(error.localizedDescription))
            return
        }
        guard let responseCharacteristic = exchangeResponseCharacteristic else {
            failExchange(.missingCharacteristics)
            return
        }
        peripheral.setNotifyValue(true, for: responseCharacteristic)
        peripheral.readValue(for: responseCharacteristic)
    }

    public func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?
    ) {
        guard peripheral.identifier == exchangePeripheral?.identifier else { return }
        guard characteristic.uuid == Presence.responseCharacteristicUUID, error == nil else { return }
        peripheral.readValue(for: characteristic)
    }
}

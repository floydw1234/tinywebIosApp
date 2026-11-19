import CoreBluetooth
import Foundation
import os

/// Joiner side of Bluetooth presence-proof joining: while the
/// waiting screen is open this phone advertises the presence
/// service UUID only (iOS peripherals cannot advertise service
/// data), serves its identity (enrollment token + display name)
/// on the IDENTITY characteristic for a parent to read after
/// connecting, answers a parent's CHALLENGE write with a
/// signature from the device key, and provides that signature
/// on the RESPONSE characteristic. Advertising stops when the
/// screen goes away or approval lands.
public final class PresenceAdvertiser: NSObject, ObservableObject {
    @Published public private(set) var bluetoothState: PresenceBluetoothState = .unknown
    @Published public private(set) var isAdvertising = false
    @Published public private(set) var lastError: String?

    private var manager: CBPeripheralManager?
    private var serviceAdded = false
    private var responseCharacteristic: CBMutableCharacteristic?
    private var currentSignature: Data?
    private var displayName = ""
    private var identityToken = Data()
    private var signer: ((Data, Data) throws -> Data)?
    private var wantsAdvertising = false

    private static let log = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "TinyWeb", category: "Presence")

    public override init() { super.init() }

    /// Starts (or restarts) advertising. Creating the peripheral
    /// manager is what asks for Bluetooth permission, so this is
    /// only called while the waiting screen is open.
    /// - Parameter signer: (nonce, parentDevicePubkey) -> the
    ///   joiner device key's signature over the presence
    ///   transcript (see `EnrollmentManager.signPresenceProof`).
    public func start(
        displayName: String,
        identityToken: Data,
        signer: @escaping (Data, Data) throws -> Data
    ) {
        self.displayName = displayName
        self.identityToken = identityToken
        self.signer = signer
        wantsAdvertising = true
        lastError = nil
        if manager == nil {
            manager = CBPeripheralManager(
                delegate: self, queue: .main,
                options: [CBPeripheralManagerOptionShowPowerAlertKey: true]
            )
        } else if manager?.state == .poweredOn {
            addServiceAndAdvertise()
        }
    }

    /// Stops advertising (approved, or the screen went away).
    public func stop() {
        wantsAdvertising = false
        manager?.stopAdvertising()
        isAdvertising = false
    }

    private func addServiceAndAdvertise() {
        guard let manager, wantsAdvertising else { return }
        if serviceAdded {
            beginAdvertising(manager)
            return
        }
        // Dynamic value (nil): every read is answered fresh in
        // `didReceiveRead` from the current token + name, so a
        // restarted session never serves a stale identity.
        let identityCharacteristic = CBMutableCharacteristic(
            type: Presence.identityCharacteristicUUID,
            properties: [.read], value: nil, permissions: [.readable]
        )
        let challengeCharacteristic = CBMutableCharacteristic(
            type: Presence.challengeCharacteristicUUID,
            properties: [.write, .writeWithoutResponse], value: nil, permissions: [.writeable]
        )
        let responseCharacteristic = CBMutableCharacteristic(
            type: Presence.responseCharacteristicUUID,
            properties: [.read, .notify], value: nil, permissions: [.readable]
        )
        self.responseCharacteristic = responseCharacteristic
        let service = CBMutableService(type: Presence.serviceUUID, primary: true)
        service.characteristics = [identityCharacteristic, challengeCharacteristic, responseCharacteristic]
        manager.add(service)
    }

    private func beginAdvertising(_ manager: CBPeripheralManager) {
        guard wantsAdvertising else { return }
        if manager.isAdvertising { manager.stopAdvertising() }
        // Only the service UUID: CBPeripheralManager cannot
        // advertise service data on iOS, and identity is read
        // over GATT after connecting instead.
        manager.startAdvertising([
            CBAdvertisementDataServiceUUIDsKey: [Presence.serviceUUID],
        ])
        isAdvertising = true
    }
}

extension PresenceAdvertiser: CBPeripheralManagerDelegate {
    public func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        switch peripheral.state {
        case .poweredOn:
            bluetoothState = .ready
            addServiceAndAdvertise()
        case .poweredOff:
            bluetoothState = .bluetoothOff
            isAdvertising = false
        case .unauthorized:
            bluetoothState = .permissionDenied
            isAdvertising = false
        case .unsupported:
            bluetoothState = .unsupported
            isAdvertising = false
        case .resetting:
            bluetoothState = .failed("Bluetooth is restarting. Wait a moment, then try again.")
            isAdvertising = false
        case .unknown:
            bluetoothState = .unknown
        @unknown default:
            bluetoothState = .unknown
        }
    }

    public func peripheralManager(
        _ peripheral: CBPeripheralManager,
        didAdd service: CBService, error: Error?
    ) {
        if let error {
            Self.log.error("Bluetooth service add failed: \(error.localizedDescription, privacy: .public)")
            lastError = "Bluetooth could not start. Turn Bluetooth on and try again."
            return
        }
        serviceAdded = true
        beginAdvertising(peripheral)
    }

    public func peripheralManagerDidStartAdvertising(
        _ peripheral: CBPeripheralManager, error: Error?
    ) {
        if let error {
            isAdvertising = false
            Self.log.error("Bluetooth advertising failed: \(error.localizedDescription, privacy: .public)")
            lastError = "Bluetooth could not start. Turn Bluetooth on and try again."
        } else {
            isAdvertising = true
        }
    }

    public func peripheralManager(
        _ peripheral: CBPeripheralManager, didReceiveRead request: CBATTRequest
    ) {
        let value: Data
        if request.characteristic.uuid == Presence.identityCharacteristicUUID {
            // Built fresh on every read from the current session's
            // token + name (the characteristic holds no cached value).
            guard let identity = Presence.identityValue(
                token: identityToken, displayName: displayName) else {
                peripheral.respond(to: request, withResult: .unlikelyError)
                return
            }
            value = identity
        } else if request.characteristic.uuid == Presence.responseCharacteristicUUID {
            value = currentSignature ?? Data()
        } else {
            peripheral.respond(to: request, withResult: .attributeNotFound)
            return
        }
        // Honour the request offset so a 64-byte-class identity
        // (or the 64-byte signature) survives long reads.
        guard let slice = Presence.readSlice(value, offset: request.offset) else {
            peripheral.respond(to: request, withResult: .invalidOffset)
            return
        }
        request.value = slice
        peripheral.respond(to: request, withResult: .success)
    }

    public func peripheralManager(
        _ peripheral: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]
    ) {
        // Reassemble the (possibly queued) write at its offsets.
        var bytes = [UInt8]()
        for request in requests {
            guard request.characteristic.uuid == Presence.challengeCharacteristicUUID,
                  let written = request.value else { continue }
            let end = request.offset + written.count
            if bytes.count < end {
                bytes.append(contentsOf: [UInt8](repeating: 0, count: end - bytes.count))
            }
            for (index, byte) in written.enumerated() {
                bytes[request.offset + index] = byte
            }
        }
        func respond(_ result: CBATTError.Code) {
            for request in requests where request.characteristic.properties.contains(.write) {
                peripheral.respond(to: request, withResult: result)
            }
        }
        guard let parsed = Presence.parseChallengeWrite(Data(bytes)), let signer else {
            respond(.invalidAttributeValueLength)
            return
        }
        do {
            let signature = try signer(parsed.nonce, parsed.parentDevicePubkey)
            guard signature.count == Presence.signatureSize else {
                lastError = "This phone could not answer the parent nearby. Try again."
                respond(.unlikelyError)
                return
            }
            currentSignature = signature
            lastError = nil
            if let responseCharacteristic {
                _ = peripheral.updateValue(
                    signature, for: responseCharacteristic, onSubscribedCentrals: nil)
            }
            respond(.success)
        } catch {
            lastError = "This phone could not answer the parent nearby. Try again."
            respond(.unlikelyError)
        }
    }
}

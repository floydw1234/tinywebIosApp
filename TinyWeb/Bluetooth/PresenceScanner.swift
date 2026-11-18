import CoreBluetooth
import Foundation

/// One radio sighting of a joining phone advertising the
/// presence service. Before identity is read over GATT the
/// sighting claims nothing but nearness (`name` and
/// `identityToken` are nil); after a successful identity read
/// they carry what the joining phone served.
public struct PresenceDiscovery: Identifiable, Equatable {
    public var id: UUID // CBPeripheral identifier
    public var rssi: Int
    /// Display name from the IDENTITY characteristic, once read.
    public var name: String?
    /// Enrollment token (first 8 identity bytes), once read.
    public var identityToken: Data?

    public init(id: UUID, rssi: Int, name: String? = nil, identityToken: Data? = nil) {
        self.id = id
        self.rssi = rssi
        self.name = name
        self.identityToken = identityToken
    }

    /// True only after the identity characteristic was read and
    /// its token matched a watched pending enrollment (the
    /// scanner only publishes that state on a match).
    public var isIdentityVerified: Bool { identityToken != nil }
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
            return "This phone cannot use Bluetooth to approve in person."
        case .notFoundNearby:
            return "We could not find them nearby anymore. Ask them to keep their waiting screen open and try again."
        case .disconnected, .missingCharacteristics, .writeFailed:
            return "We could not talk to their phone. Move closer together and try again."
        case .timedOut:
            return PresenceFailure.tooLongMessage
        }
    }
}

/// Parent side of Bluetooth presence-proof joining, connect-first:
/// scans for the presence service UUID (duplicates allowed) while
/// the approve screen is open, connects to each sighting, reads
/// its IDENTITY characteristic, and matches the token prefix
/// against the pending enrollments the screen is watching. A
/// mismatch disconnects and scanning continues; a match is
/// published as a verified discovery for the tap-to-approve flow,
/// which then runs the challenge/response exchange on a fresh
/// connection. Advertisement service data is never consulted —
/// iOS peripherals cannot send it. GATT operations are
/// serialized: one peripheral session at a time, and within a
/// session one attribute operation at a time (each step starts
/// from the previous step's callback). No connection-parameter
/// updates are requested.
public final class PresenceScanner: NSObject, ObservableObject {
    @Published public private(set) var discoveries: [PresenceDiscovery] = []
    @Published public private(set) var bluetoothState: PresenceBluetoothState = .unknown

    /// App-level connect timeout for one connection attempt.
    public static let connectTimeoutSeconds: TimeInterval = 10

    private var central: CBCentralManager?
    private var peripherals: [UUID: CBPeripheral] = [:]
    private var wantsScanning = false

    // What the approve screen is watching, for identity matching.
    private var watchedPending: [PendingJoiner] = []
    private var watchedInviteId: String?

    // Identity verification, one session at a time.
    private var verificationQueue: [UUID] = []
    private var verifyingPeripheral: CBPeripheral?
    private var verifyIdentityCharacteristic: CBCharacteristic?
    private var verifiedIds: Set<UUID> = []
    private var mismatchedIds: Set<UUID> = []
    private var verificationTimeout: DispatchWorkItem?
    private var verificationConnectTimeout: DispatchWorkItem?

    // One exchange at a time (a parent taps one person).
    private var exchangeContinuation: CheckedContinuation<PresenceExchangeResult, Error>?
    private var exchangePeripheral: CBPeripheral?
    private var exchangeChallengeValue: Data?
    private var exchangeExpectedToken: Data?
    private var exchangeName: String?
    private var exchangeIdentityCharacteristic: CBCharacteristic?
    private var exchangeChallengeCharacteristic: CBCharacteristic?
    private var exchangeResponseCharacteristic: CBCharacteristic?
    private var exchangeWroteChallenge = false
    private var exchangeFinished = false
    private var exchangeTimeout: DispatchWorkItem?
    private var exchangeConnectTimeout: DispatchWorkItem?

    public override init() { super.init() }

    /// A candidate sighting built from id + RSSI alone. There is
    /// deliberately no advertisement-data input: identity comes
    /// from GATT, never from the advertisement.
    public static func candidate(id: UUID, rssi: Int) -> PresenceDiscovery {
        PresenceDiscovery(id: id, rssi: rssi)
    }

    /// Tells the scanner which pending enrollments the screen is
    /// watching (already invite-filtered by the caller is fine;
    /// the matcher re-applies `inviteId`). Newly watched
    /// enrollments clear earlier mismatches so their phones get
    /// a fresh identity check.
    public func updateWatchedPending(_ pending: [PendingJoiner], inviteId: String?) {
        let oldTokens = Set(watchedPending.map { Presence.expectedToken(for: $0) })
        let newTokens = Set(pending.map { Presence.expectedToken(for: $0) })
        watchedPending = pending
        watchedInviteId = inviteId
        if newTokens != oldTokens { mismatchedIds.removeAll() }
        enqueueVerificationsForKnownPeripherals()
    }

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
        if let verifyingPeripheral {
            central?.cancelPeripheralConnection(verifyingPeripheral)
        }
        verifyingPeripheral = nil
        verificationQueue.removeAll()
        cancelVerificationTimers()
    }

    private func beginScanning() {
        guard let central, wantsScanning, central.state == .poweredOn else { return }
        central.scanForPeripherals(
            withServices: [Presence.serviceUUID],
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: true]
        )
    }

    // MARK: Identity verification (connect-first)

    private func enqueueVerificationsForKnownPeripherals() {
        for discovery in discoveries { enqueueVerification(id: discovery.id) }
        startNextVerificationIfNeeded()
    }

    private func enqueueVerification(id: UUID) {
        guard !watchedPending.isEmpty,
              !verifiedIds.contains(id), !mismatchedIds.contains(id),
              verifyingPeripheral?.identifier != id,
              !verificationQueue.contains(id),
              exchangePeripheral?.identifier != id else { return }
        verificationQueue.append(id)
    }

    private func startNextVerificationIfNeeded() {
        guard verifyingPeripheral == nil, exchangePeripheral == nil,
              let central, central.state == .poweredOn else { return }
        while let next = verificationQueue.first {
            verificationQueue.removeFirst()
            guard let peripheral = peripherals[next],
                  !verifiedIds.contains(next), !mismatchedIds.contains(next) else { continue }
            verifyingPeripheral = peripheral
            verifyIdentityCharacteristic = nil
            peripheral.delegate = self
            let connectTimeout = DispatchWorkItem { [weak self] in
                guard let self, self.verifyingPeripheral?.identifier == next else { return }
                self.finishVerification(peripheralId: next, identity: nil)
            }
            verificationConnectTimeout = connectTimeout
            DispatchQueue.main.asyncAfter(
                deadline: .now() + Self.connectTimeoutSeconds, execute: connectTimeout)
            let overall = DispatchWorkItem { [weak self] in
                guard let self, self.verifyingPeripheral?.identifier == next else { return }
                self.finishVerification(peripheralId: next, identity: nil)
            }
            verificationTimeout = overall
            DispatchQueue.main.asyncAfter(deadline: .now() + 20, execute: overall)
            central.connect(peripheral, options: nil)
            return
        }
    }

    private func cancelVerificationTimers() {
        verificationTimeout?.cancel(); verificationTimeout = nil
        verificationConnectTimeout?.cancel(); verificationConnectTimeout = nil
    }

    /// Ends the active verification of one peripheral. On a token
    /// match the discovery is published as verified (name +
    /// token); otherwise the peripheral is remembered as a
    /// mismatch for this watched set. Either way the connection
    /// drops and the next queued verification starts.
    private func finishVerification(peripheralId: UUID, identity: PresenceIdentity?) {
        guard verifyingPeripheral?.identifier == peripheralId else { return }
        cancelVerificationTimers()
        let peripheral = verifyingPeripheral
        verifyingPeripheral = nil
        verifyIdentityCharacteristic = nil
        var matched: PendingJoiner?
        if let identity {
            matched = Presence.matchPending(
                token: identity.token, pending: watchedPending, inviteId: watchedInviteId)
            if let matched {
                verifiedIds.insert(peripheralId)
                if let index = discoveries.firstIndex(where: { $0.id == peripheralId }) {
                    var updated = discoveries[index]
                    updated.identityToken = identity.token
                    updated.name = identity.displayName.isEmpty
                        ? matched.displayName : identity.displayName
                    discoveries[index] = updated
                }
            } else {
                mismatchedIds.insert(peripheralId)
            }
        }
        if let peripheral { central?.cancelPeripheralConnection(peripheral) }
        startNextVerificationIfNeeded()
    }

    // MARK: GATT exchange

    /// Connects to one verified joiner, re-reads its IDENTITY and
    /// checks the token against `expectedToken` when given,
    /// writes `challengeValue` (nonce || our device pubkey) to
    /// CHALLENGE as a write with response, and returns the
    /// signature read from RESPONSE (long read). Throws a plain
    /// `PresenceExchangeError`. Steps are serialized through the
    /// delegate callbacks, one operation at a time.
    public func runPresenceExchange(
        peripheralId: UUID, challengeValue: Data, expectedToken: Data? = nil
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
        // Serialize with verification: an exchange takes the radio.
        if verifyingPeripheral != nil {
            if let verifyingPeripheral {
                central.cancelPeripheralConnection(verifyingPeripheral)
            }
            verifyingPeripheral = nil
            cancelVerificationTimers()
        }
        return try await withCheckedThrowingContinuation { continuation in
            exchangeContinuation = continuation
            exchangePeripheral = peripheral
            exchangeChallengeValue = challengeValue
            exchangeExpectedToken = expectedToken
            exchangeName = nil
            exchangeIdentityCharacteristic = nil
            exchangeChallengeCharacteristic = nil
            exchangeResponseCharacteristic = nil
            exchangeWroteChallenge = false
            exchangeFinished = false
            peripheral.delegate = self
            let connectTimeout = DispatchWorkItem { [weak self] in
                self?.finishExchange(.failure(PresenceExchangeError.timedOut))
            }
            exchangeConnectTimeout = connectTimeout
            DispatchQueue.main.asyncAfter(
                deadline: .now() + Self.connectTimeoutSeconds, execute: connectTimeout)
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
        exchangeTimeout?.cancel(); exchangeTimeout = nil
        exchangeConnectTimeout?.cancel(); exchangeConnectTimeout = nil
        exchangeContinuation = nil
        if let peripheral = exchangePeripheral {
            central?.cancelPeripheralConnection(peripheral)
        }
        exchangePeripheral = nil
        exchangeChallengeValue = nil
        exchangeExpectedToken = nil
        continuation.resume(with: result)
        startNextVerificationIfNeeded()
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
        // Connect-first: the advertisement is never inspected for
        // identity (it carries only the service UUID, which the
        // scan filter already matched). Record a plain nearby
        // candidate and queue an identity verification.
        _ = advertisementData
        peripherals[peripheral.identifier] = peripheral
        if let index = discoveries.firstIndex(where: { $0.id == peripheral.identifier }) {
            var updated = discoveries[index]
            updated.rssi = RSSI.intValue
            discoveries[index] = updated
        } else {
            discoveries.append(Self.candidate(id: peripheral.identifier, rssi: RSSI.intValue))
        }
        enqueueVerification(id: peripheral.identifier)
        startNextVerificationIfNeeded()
    }

    public func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        if peripheral.identifier == verifyingPeripheral?.identifier {
            verificationConnectTimeout?.cancel(); verificationConnectTimeout = nil
            peripheral.readRSSI()
            peripheral.discoverServices([Presence.serviceUUID])
            return
        }
        guard peripheral.identifier == exchangePeripheral?.identifier else { return }
        exchangeConnectTimeout?.cancel(); exchangeConnectTimeout = nil
        peripheral.readRSSI()
        peripheral.discoverServices([Presence.serviceUUID])
    }

    public func centralManager(
        _ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?
    ) {
        if peripheral.identifier == verifyingPeripheral?.identifier {
            finishVerification(peripheralId: peripheral.identifier, identity: nil)
            return
        }
        guard peripheral.identifier == exchangePeripheral?.identifier else { return }
        failExchange(.disconnected)
    }

    public func centralManager(
        _ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?
    ) {
        if peripheral.identifier == verifyingPeripheral?.identifier {
            finishVerification(peripheralId: peripheral.identifier, identity: nil)
            return
        }
        guard peripheral.identifier == exchangePeripheral?.identifier else { return }
        if !exchangeFinished { failExchange(.disconnected) }
    }
}

extension PresenceScanner: CBPeripheralDelegate {
    public func peripheral(_ peripheral: CBPeripheral, didReadRSSI RSSI: NSNumber, error: Error?) {
        guard error == nil,
              let index = discoveries.firstIndex(where: { $0.id == peripheral.identifier }) else { return }
        var updated = discoveries[index]
        updated.rssi = RSSI.intValue
        discoveries[index] = updated
    }

    public func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        let isVerification = peripheral.identifier == verifyingPeripheral?.identifier
        let isExchange = peripheral.identifier == exchangePeripheral?.identifier
        guard isVerification || isExchange else { return }
        guard error == nil, let service = peripheral.services?.first(where: {
            $0.uuid == Presence.serviceUUID
        }) else {
            if isVerification {
                finishVerification(peripheralId: peripheral.identifier, identity: nil)
            } else { failExchange(.missingCharacteristics) }
            return
        }
        peripheral.discoverCharacteristics(
            [Presence.identityCharacteristicUUID, Presence.challengeCharacteristicUUID,
             Presence.responseCharacteristicUUID],
            for: service
        )
    }

    public func peripheral(
        _ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?
    ) {
        if peripheral.identifier == verifyingPeripheral?.identifier {
            guard error == nil else {
                finishVerification(peripheralId: peripheral.identifier, identity: nil)
                return
            }
            for characteristic in service.characteristics ?? []
            where characteristic.uuid == Presence.identityCharacteristicUUID {
                verifyIdentityCharacteristic = characteristic
            }
            guard let identityCharacteristic = verifyIdentityCharacteristic else {
                finishVerification(peripheralId: peripheral.identifier, identity: nil)
                return
            }
            peripheral.readValue(for: identityCharacteristic)
            return
        }
        guard peripheral.identifier == exchangePeripheral?.identifier else { return }
        guard error == nil else { failExchange(.missingCharacteristics); return }
        for characteristic in service.characteristics ?? [] {
            switch characteristic.uuid {
            case Presence.identityCharacteristicUUID:
                exchangeIdentityCharacteristic = characteristic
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
        if let identityCharacteristic = exchangeIdentityCharacteristic {
            peripheral.readValue(for: identityCharacteristic)
        } else {
            writeChallengeIfReady()
        }
    }

    public func peripheral(
        _ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?
    ) {
        if characteristic.uuid == Presence.identityCharacteristicUUID,
           peripheral.identifier == verifyingPeripheral?.identifier {
            guard error == nil, let value = characteristic.value,
                  let identity = Presence.parseIdentityValue(value) else {
                finishVerification(peripheralId: peripheral.identifier, identity: nil)
                return
            }
            finishVerification(peripheralId: peripheral.identifier, identity: identity)
            return
        }
        guard peripheral.identifier == exchangePeripheral?.identifier else { return }
        if characteristic.uuid == Presence.identityCharacteristicUUID {
            if let value = characteristic.value, error == nil,
               let identity = Presence.parseIdentityValue(value) {
                if let expected = exchangeExpectedToken, identity.token != expected {
                    failExchange(.disconnected)
                    return
                }
                exchangeName = identity.displayName.isEmpty ? nil : identity.displayName
                if let index = discoveries.firstIndex(where: { $0.id == peripheral.identifier }) {
                    var updated = discoveries[index]
                    updated.name = exchangeName
                    updated.identityToken = identity.token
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
        // One serialized long read of the 64-byte signature.
        peripheral.readValue(for: responseCharacteristic)
    }
}

import CoreBluetooth
import Foundation
import os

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

/// One plain-words presence event for the "What the radio
/// sees" trail: what happened and when, with no identifiers.
public struct PresenceTrailEvent: Identifiable, Equatable {
    public var id: UUID
    public var text: String
    public var date: Date

    public init(id: UUID = UUID(), text: String, date: Date) {
        self.id = id
        self.text = text
        self.date = date
    }

    /// Short clock time, e.g. "2:34 PM".
    public var timeText: String {
        date.formatted(date: .omitted, time: .shortened)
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
/// published as a verified discovery for the Allow-button flow,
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
    /// Last few presence events in plain words, newest last,
    /// for the "What the radio sees" list on the approve card.
    @Published public private(set) var recentEvents: [PresenceTrailEvent] = []

    /// App-level connect timeout for one connection attempt.
    public static let connectTimeoutSeconds: TimeInterval = 10
    /// How many trail events are kept for the approve card.
    public static let maxTrailEvents = 6

    private static let log = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "TinyWeb", category: "Presence")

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

    /// Appends one plain-words event to the trail, keeping only
    /// the last `maxTrailEvents`. Identifiers never go here.
    func recordTrailEvent(_ text: String, at date: Date = Date()) {
        // Duplicate sightings fire many times a second; a repeated
        // last line adds nothing and would push real events out.
        guard recentEvents.last?.text != text else { return }
        recentEvents.append(PresenceTrailEvent(text: text, date: date))
        if recentEvents.count > Self.maxTrailEvents {
            recentEvents.removeFirst(recentEvents.count - Self.maxTrailEvents)
        }
    }

    /// Records or refreshes a plain nearby candidate from a
    /// sighting. Identity is never taken from the advertisement.
    /// Returns true when this is a new candidate.
    @discardableResult
    func upsertDiscovery(id: UUID, rssi: Int) -> Bool {
        if let index = discoveries.firstIndex(where: { $0.id == id }) {
            var updated = discoveries[index]
            updated.rssi = rssi
            discoveries[index] = updated
            return false
        }
        discoveries.append(Self.candidate(id: id, rssi: rssi))
        return true
    }

    /// Drops a cached peripheral and its discovery so the next
    /// attempt starts from a fresh discovery instead of retrying
    /// a possibly stale `CBPeripheral` object forever.
    func dropCachedPeripheral(id: UUID) {
        peripherals.removeValue(forKey: id)
        discoveries.removeAll { $0.id == id }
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
        Self.log.info("Presence startScanning called")
        wantsScanning = true
        if central == nil {
            Self.log.info("Presence creating central manager")
            central = CBCentralManager(delegate: self, queue: .main)
        } else if central?.state == .poweredOn {
            beginScanning()
        } else {
            Self.log.info(
                "Presence startScanning waiting for poweredOn, state=\(String(describing: self.central?.state), privacy: .public)")
        }
    }

    public func stopScanning() {
        Self.log.info("Presence stopScanning called")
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
        guard let central else {
            Self.log.info("Presence beginScanning blocked: no central manager")
            return
        }
        guard wantsScanning else {
            Self.log.info("Presence beginScanning blocked: scanning not wanted")
            return
        }
        guard central.state == .poweredOn else {
            Self.log.info(
                "Presence beginScanning blocked: central state is \(String(describing: central.state), privacy: .public), not poweredOn")
            recordTrailEvent("Bluetooth is not ready yet")
            return
        }
        Self.log.info("Presence beginScanning for presence service")
        recordTrailEvent("Looking for people nearby")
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
        Self.log.info(
            "Presence verification enqueued peripheral=\(id.uuidString, privacy: .public)")
        verificationQueue.append(id)
    }

    private func startNextVerificationIfNeeded() {
        guard verifyingPeripheral == nil, exchangePeripheral == nil,
              let central, central.state == .poweredOn else {
            if !verificationQueue.isEmpty {
                Self.log.info(
                    "Presence verification start blocked: busy or central not poweredOn")
            }
            return
        }
        while let next = verificationQueue.first {
            verificationQueue.removeFirst()
            guard let peripheral = peripherals[next],
                  !verifiedIds.contains(next), !mismatchedIds.contains(next) else {
                Self.log.info(
                    "Presence verification skipped peripheral=\(next.uuidString, privacy: .public): no cached peripheral or already settled")
                continue
            }
            Self.log.info(
                "Presence verification starting peripheral=\(next.uuidString, privacy: .public)")
            recordTrailEvent("Checking who this is")
            verifyingPeripheral = peripheral
            verifyIdentityCharacteristic = nil
            peripheral.delegate = self
            let connectTimeout = DispatchWorkItem { [weak self] in
                guard let self, self.verifyingPeripheral?.identifier == next else { return }
                self.handleVerificationConnectTimeout(peripheralId: next)
            }
            verificationConnectTimeout = connectTimeout
            DispatchQueue.main.asyncAfter(
                deadline: .now() + Self.connectTimeoutSeconds, execute: connectTimeout)
            let overall = DispatchWorkItem { [weak self] in
                guard let self, self.verifyingPeripheral?.identifier == next else { return }
                Self.log.error(
                    "Presence verification timed out peripheral=\(next.uuidString, privacy: .public)")
                self.recordTrailEvent("That check took too long — will look again")
                self.finishVerification(peripheralId: next, identity: nil)
            }
            verificationTimeout = overall
            DispatchQueue.main.asyncAfter(deadline: .now() + 20, execute: overall)
            Self.log.info(
                "Presence connecting for verification peripheral=\(next.uuidString, privacy: .public)")
            central.connect(peripheral, options: nil)
            return
        }
    }

    /// Handles a verification connect timeout: drops the stale
    /// cached peripheral/discovery, then ends the verification.
    /// Kept separate so the cache-drop can be tested without a radio.
    func handleVerificationConnectTimeout(peripheralId: UUID) {
        Self.log.error(
            "Presence verification connect timed out peripheral=\(peripheralId.uuidString, privacy: .public)")
        recordTrailEvent("That check took too long — will look again")
        dropCachedPeripheral(id: peripheralId)
        finishVerification(peripheralId: peripheralId, identity: nil)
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
            Self.log.info(
                "Presence identity read peripheral=\(peripheralId.uuidString, privacy: .public) name=\(identity.displayName, privacy: .public)")
            matched = Presence.matchPending(
                token: identity.token, pending: watchedPending, inviteId: watchedInviteId)
            if let matched {
                Self.log.info(
                    "Presence identity matched peripheral=\(peripheralId.uuidString, privacy: .public) pending=\(matched.displayName, privacy: .public)")
                recordTrailEvent("Found who this is")
                verifiedIds.insert(peripheralId)
                if let index = discoveries.firstIndex(where: { $0.id == peripheralId }) {
                    var updated = discoveries[index]
                    updated.identityToken = identity.token
                    updated.name = identity.displayName.isEmpty
                        ? matched.displayName : identity.displayName
                    discoveries[index] = updated
                }
            } else {
                Self.log.info(
                    "Presence identity did not match peripheral=\(peripheralId.uuidString, privacy: .public)")
                recordTrailEvent("That phone is not who we are waiting for")
                mismatchedIds.insert(peripheralId)
            }
        } else {
            Self.log.info(
                "Presence verification ended without identity peripheral=\(peripheralId.uuidString, privacy: .public)")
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
        Self.log.info(
            "Presence exchange requested peripheral=\(peripheralId.uuidString, privacy: .public)")
        recordTrailEvent("Starting the in-person check")
        guard exchangeContinuation == nil else {
            Self.log.error("Presence exchange blocked: another exchange is running")
            throw PresenceExchangeError.disconnected
        }
        guard let central else {
            Self.log.error("Presence exchange blocked: no central manager")
            throw PresenceExchangeError.bluetoothOff
        }
        switch central.state {
        case .poweredOn: break
        case .poweredOff: throw PresenceExchangeError.bluetoothOff
        case .unauthorized: throw PresenceExchangeError.permissionDenied
        case .unsupported: throw PresenceExchangeError.unsupported
        default: throw PresenceExchangeError.bluetoothOff
        }
        guard let peripheral = peripherals[peripheralId] else {
            Self.log.error(
                "Presence exchange failed: peripheral not cached peripheral=\(peripheralId.uuidString, privacy: .public)")
            recordTrailEvent("That phone is not nearby anymore")
            throw PresenceExchangeError.notFoundNearby
        }
        // Serialize with verification: an exchange takes the radio.
        if verifyingPeripheral != nil {
            Self.log.info("Presence exchange taking over from verification")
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
                Self.log.error(
                    "Presence exchange connect timed out peripheral=\(peripheralId.uuidString, privacy: .public)")
                self?.recordTrailEvent("That check took too long — try again")
                self?.finishExchange(.failure(PresenceExchangeError.timedOut))
            }
            exchangeConnectTimeout = connectTimeout
            DispatchQueue.main.asyncAfter(
                deadline: .now() + Self.connectTimeoutSeconds, execute: connectTimeout)
            let timeout = DispatchWorkItem { [weak self] in
                Self.log.error(
                    "Presence exchange timed out peripheral=\(peripheralId.uuidString, privacy: .public)")
                self?.recordTrailEvent("That check took too long — try again")
                self?.finishExchange(.failure(PresenceExchangeError.timedOut))
            }
            exchangeTimeout = timeout
            DispatchQueue.main.asyncAfter(deadline: .now() + 20, execute: timeout)
            Self.log.info(
                "Presence connecting for exchange peripheral=\(peripheralId.uuidString, privacy: .public)")
            recordTrailEvent("Talking to their phone")
            central.connect(peripheral, options: nil)
        }
    }

    private func finishExchange(_ result: Result<PresenceExchangeResult, Error>) {
        guard !exchangeFinished, let continuation = exchangeContinuation else { return }
        switch result {
        case .success:
            Self.log.info("Presence exchange succeeded")
            recordTrailEvent("Got their answer")
        case .failure(let error):
            Self.log.error(
                "Presence exchange failed: \(error.localizedDescription, privacy: .public)")
            recordTrailEvent("We could not talk to their phone")
        }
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
        Self.log.info(
            "Presence DEBUG challenge write value=\(value.twHex, privacy: .public)")
        Self.log.info(
            "Presence exchange writing challenge peripheral=\(peripheral.identifier.uuidString, privacy: .public) bytes=\(value.count)")
        recordTrailEvent("Asking their phone to answer")
        peripheral.writeValue(value, for: characteristic, type: .withResponse)
    }
}

extension PresenceScanner: CBCentralManagerDelegate {
    public func centralManagerDidUpdateState(_ central: CBCentralManager) {
        Self.log.info(
            "Presence central state changed: \(String(describing: central.state), privacy: .public)")
        switch central.state {
        case .poweredOn:
            bluetoothState = .ready
            recordTrailEvent("Bluetooth ready")
            beginScanning()
        case .poweredOff:
            bluetoothState = .bluetoothOff
            recordTrailEvent("Bluetooth is off")
        case .unauthorized:
            bluetoothState = .permissionDenied
            recordTrailEvent("Bluetooth is off for TinyWeb")
        case .unsupported:
            bluetoothState = .unsupported
            recordTrailEvent("Bluetooth not supported")
        case .resetting:
            bluetoothState = .failed("Bluetooth is restarting. Wait a moment, then try again.")
            recordTrailEvent("Bluetooth is restarting")
        case .unknown:
            bluetoothState = .unknown
            recordTrailEvent("Bluetooth starting")
        @unknown default:
            bluetoothState = .unknown
            recordTrailEvent("Bluetooth starting")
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
        Self.log.info(
            "Presence didDiscover peripheral=\(peripheral.identifier.uuidString, privacy: .public) rssi=\(RSSI.intValue)")
        peripherals[peripheral.identifier] = peripheral
        if upsertDiscovery(id: peripheral.identifier, rssi: RSSI.intValue) {
            recordTrailEvent("Saw a phone nearby")
        }
        enqueueVerification(id: peripheral.identifier)
        startNextVerificationIfNeeded()
    }

    public func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        Self.log.info(
            "Presence didConnect peripheral=\(peripheral.identifier.uuidString, privacy: .public)")
        if peripheral.identifier == verifyingPeripheral?.identifier {
            recordTrailEvent("Connected to a phone nearby")
            verificationConnectTimeout?.cancel(); verificationConnectTimeout = nil
            peripheral.readRSSI()
            peripheral.discoverServices([Presence.serviceUUID])
            return
        }
        guard peripheral.identifier == exchangePeripheral?.identifier else {
            Self.log.info(
                "Presence didConnect for untracked peripheral=\(peripheral.identifier.uuidString, privacy: .public)")
            return
        }
        recordTrailEvent("Connected to their phone")
        exchangeConnectTimeout?.cancel(); exchangeConnectTimeout = nil
        peripheral.readRSSI()
        peripheral.discoverServices([Presence.serviceUUID])
    }

    public func centralManager(
        _ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?
    ) {
        Self.log.error(
            "Presence didFailToConnect peripheral=\(peripheral.identifier.uuidString, privacy: .public) error=\(error?.localizedDescription ?? "none", privacy: .public)")
        if peripheral.identifier == verifyingPeripheral?.identifier {
            recordTrailEvent("Could not connect to a phone nearby")
            finishVerification(peripheralId: peripheral.identifier, identity: nil)
            return
        }
        guard peripheral.identifier == exchangePeripheral?.identifier else { return }
        recordTrailEvent("Could not connect to their phone")
        failExchange(.disconnected)
    }

    public func centralManager(
        _ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?
    ) {
        Self.log.info(
            "Presence didDisconnect peripheral=\(peripheral.identifier.uuidString, privacy: .public) error=\(error?.localizedDescription ?? "none", privacy: .public)")
        if peripheral.identifier == verifyingPeripheral?.identifier {
            recordTrailEvent("A phone nearby went away")
            finishVerification(peripheralId: peripheral.identifier, identity: nil)
            return
        }
        guard peripheral.identifier == exchangePeripheral?.identifier else { return }
        recordTrailEvent("Their phone went away")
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
        if let error {
            Self.log.error(
                "Presence service discovery failed peripheral=\(peripheral.identifier.uuidString, privacy: .public) error=\(error.localizedDescription, privacy: .public)")
            recordTrailEvent("Could not talk to that phone")
        }
        guard error == nil, let service = peripheral.services?.first(where: {
            $0.uuid == Presence.serviceUUID
        }) else {
            Self.log.error(
                "Presence service not found peripheral=\(peripheral.identifier.uuidString, privacy: .public) services=\(peripheral.services?.count ?? 0)")
            if isVerification {
                finishVerification(peripheralId: peripheral.identifier, identity: nil)
            } else { failExchange(.missingCharacteristics) }
            return
        }
        Self.log.info(
            "Presence service discovered peripheral=\(peripheral.identifier.uuidString, privacy: .public)")
        recordTrailEvent("Talking to a phone nearby")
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
                Self.log.error(
                    "Presence characteristic discovery failed (verification) peripheral=\(peripheral.identifier.uuidString, privacy: .public) error=\(error?.localizedDescription ?? "none", privacy: .public)")
                recordTrailEvent("Could not talk to that phone")
                finishVerification(peripheralId: peripheral.identifier, identity: nil)
                return
            }
            for characteristic in service.characteristics ?? []
            where characteristic.uuid == Presence.identityCharacteristicUUID {
                verifyIdentityCharacteristic = characteristic
            }
            guard let identityCharacteristic = verifyIdentityCharacteristic else {
                Self.log.error(
                    "Presence identity characteristic missing (verification) peripheral=\(peripheral.identifier.uuidString, privacy: .public)")
                recordTrailEvent("Could not talk to that phone")
                finishVerification(peripheralId: peripheral.identifier, identity: nil)
                return
            }
            Self.log.info(
                "Presence characteristics discovered (verification) peripheral=\(peripheral.identifier.uuidString, privacy: .public), reading identity")
            peripheral.readValue(for: identityCharacteristic)
            return
        }
        guard peripheral.identifier == exchangePeripheral?.identifier else { return }
        guard error == nil else {
            Self.log.error(
                "Presence characteristic discovery failed (exchange) peripheral=\(peripheral.identifier.uuidString, privacy: .public) error=\(error?.localizedDescription ?? "none", privacy: .public)")
            failExchange(.missingCharacteristics); return
        }
        Self.log.info(
            "Presence characteristics discovered (exchange) peripheral=\(peripheral.identifier.uuidString, privacy: .public) count=\(service.characteristics?.count ?? 0)")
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
            Self.log.error(
                "Presence exchange characteristics missing peripheral=\(peripheral.identifier.uuidString, privacy: .public) challenge=\(self.exchangeChallengeCharacteristic != nil) response=\(self.exchangeResponseCharacteristic != nil)")
            failExchange(.missingCharacteristics)
            return
        }
        if let identityCharacteristic = exchangeIdentityCharacteristic {
            Self.log.info("Presence exchange reading identity before challenge")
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
                Self.log.error(
                    "Presence identity read failed (verification) peripheral=\(peripheral.identifier.uuidString, privacy: .public) error=\(error?.localizedDescription ?? "none", privacy: .public) bytes=\(characteristic.value?.count ?? 0)")
                recordTrailEvent("Could not read who that is")
                finishVerification(peripheralId: peripheral.identifier, identity: nil)
                return
            }
            Self.log.info(
                "Presence identity value read (verification) peripheral=\(peripheral.identifier.uuidString, privacy: .public) bytes=\(value.count)")
            finishVerification(peripheralId: peripheral.identifier, identity: identity)
            return
        }
        guard peripheral.identifier == exchangePeripheral?.identifier else { return }
        if characteristic.uuid == Presence.identityCharacteristicUUID {
            Self.log.info(
                "Presence identity value read (exchange) peripheral=\(peripheral.identifier.uuidString, privacy: .public) error=\(error?.localizedDescription ?? "none", privacy: .public) bytes=\(characteristic.value?.count ?? 0)")
            if let value = characteristic.value, error == nil,
               let identity = Presence.parseIdentityValue(value) {
                if let expected = exchangeExpectedToken, identity.token != expected {
                    Self.log.error(
                        "Presence exchange identity token mismatch peripheral=\(peripheral.identifier.uuidString, privacy: .public)")
                    recordTrailEvent("That is not who we are waiting for")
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
                  value.count == Presence.signatureSize else {
                Self.log.error(
                    "Presence response read failed peripheral=\(peripheral.identifier.uuidString, privacy: .public) error=\(error?.localizedDescription ?? "none", privacy: .public) bytes=\(characteristic.value?.count ?? 0)")
                recordTrailEvent("Could not get their answer")
                return
            }
            Self.log.info(
                "Presence DEBUG signature received=\(value.twHex, privacy: .public)")
            Self.log.info(
                "Presence response read peripheral=\(peripheral.identifier.uuidString, privacy: .public) bytes=\(value.count)")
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
            Self.log.error(
                "Presence challenge write failed peripheral=\(peripheral.identifier.uuidString, privacy: .public) error=\(error.localizedDescription, privacy: .public)")
            failExchange(.writeFailed(error.localizedDescription))
            return
        }
        Self.log.info(
            "Presence challenge written peripheral=\(peripheral.identifier.uuidString, privacy: .public), reading response")
        recordTrailEvent("Waiting for their answer")
        guard let responseCharacteristic = exchangeResponseCharacteristic else {
            failExchange(.missingCharacteristics)
            return
        }
        // One serialized long read of the 64-byte signature.
        peripheral.readValue(for: responseCharacteristic)
    }
}

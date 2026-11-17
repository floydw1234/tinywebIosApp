import Combine
import Foundation
import UIKit

/// Which top-level shell the app shows. Joining is a gate,
/// not a tab: before enrollment the gate fills the screen,
/// while pending it shows the waiting screen, and only an
/// enrolled phone sees the tab bar.
public enum AppShellRoute: Equatable {
    case startGate
    case pendingGate
    case tabs
}

/// Programmatic navigation destinations inside the chat feature.
public enum ChatDestination: Hashable {
    case direct(String) // partner pubkey hex
    case group(String) // group id hex
}

/// One decrypted (or visibly undecryptable) group thread row.
public struct GroupThreadItem: Identifiable, Equatable {
    public var id: String
    public var text: String?
    public var error: String?
    public var isMine: Bool
    public var senderHex: String
    public var timestamp: UInt64

    public init(id: String, text: String?, error: String?, isMine: Bool, senderHex: String, timestamp: UInt64) {
        self.id = id
        self.text = text
        self.error = error
        self.isMine = isMine
        self.senderHex = senderHex
        self.timestamp = timestamp
    }
}

/// One person nearby whose Bluetooth sighting matches a
/// pending enrollment this parent can see (cross-checked through
/// the signed `GET /enroll/pending` lookup that produced
/// `pending`), ready to approve in person.
public struct NearbyJoiner: Identifiable, Equatable {
    public var pending: PendingJoiner
    public var peripheralId: UUID
    public var displayName: String
    public var rssi: Int

    public var id: String { pending.code }
    public var band: RSSIBand { RSSIBand(rssi: rssi) }

    public init(pending: PendingJoiner, peripheralId: UUID, displayName: String, rssi: Int) {
        self.pending = pending
        self.peripheralId = peripheralId
        self.displayName = displayName
        self.rssi = rssi
    }
}

/// App-wide state and flows for the plugin shell. All thrown
/// errors land in `errorMessage`; warnings in `warningMessage`.
/// Nothing is swallowed silently.
@MainActor
public final class AppModel: ObservableObject {
    // Host services (exposed to features via FeatureHostServices)
    public let enrollmentManager: EnrollmentManager
    public let groupSessions: GroupSessionManager
    /// Where this phone talks. Starts from the build settings and
    /// follows any code the person scans.
    public private(set) var configuration: TinyWebClientConfiguration
    /// Signed client, built once enrollment is approved/loaded.
    @Published public private(set) var signedClient: TinyWebClient?

    // Enrollment
    @Published public private(set) var meta: EnrollmentMeta?
    @Published public private(set) var statusText: String = "Not enrolled yet."
    @Published public var displayNameDraft: String = ""
    @Published public var deviceLabelDraft: String = "iPhone"

    // First-run founder setup
    /// Last `GET /setup/status` answer; nil until fetched (or after
    /// a failed fetch, which falls back to the join flow).
    @Published public private(set) var setupStatus: SetupStatus?
    /// Recovery-card secret (recovery seed hex) awaiting the
    /// founder's saved-it confirmation; shown exactly once.
    @Published public private(set) var recoverySecretHex: String?
    @Published public var recoverySaveConfirmed: Bool = false

    // First-scan entry (no codes typed anywhere)
    /// Where the code the person just scanned leads, if anywhere.
    @Published public private(set) var entryRoute: EntryRoute?
    /// Short message for a code that could not be used.
    @Published public private(set) var scanMessage: String?
    /// Message from the last Settings scan (a bad code, or the
    /// already-in-a-family stop below), shown on Settings.
    @Published public private(set) var settingsScanMessage: String?

    /// Shown when an enrolled phone scans a code for another
    /// family. This phone holds one enrollment (one member and
    /// device seed pair in the store), so completing a second
    /// setup or join would overwrite the first; the scan stops
    /// here instead of tearing the existing family down.
    public static let alreadyInFamilyMessage =
        "Already part of a family — multi-family support is coming"

    // Inviting someone (enrolled parent)
    /// Full join string to show as a QR code, once made.
    @Published public private(set) var inviteQRString: String?
    @Published public private(set) var isCreatingInvite: Bool = false

    // Parent-side join approval
    @Published public var joinCodeDraft: String = ""
    @Published public private(set) var pendingJoiner: PendingJoiner?
    @Published public private(set) var joinApprovalStatus: String?
    @Published public private(set) var isCheckingJoin: Bool = false
    @Published public private(set) var isApprovingJoin: Bool = false

    // Bluetooth presence-proof joining
    /// Joiner side: advertises this phone while it waits.
    public let presenceAdvertiser = PresenceAdvertiser()
    /// Parent side: scans for joining phones while approving.
    public let presenceScanner = PresenceScanner()
    /// Pending enrollments this parent can see (each came from a
    /// signed `GET /enroll/pending` lookup), matched against
    /// Bluetooth sightings by service-data.
    @Published public private(set) var knownPendingJoiners: [PendingJoiner] = []
    @Published public private(set) var isPresenceApproving: Bool = false
    private var presenceCancellables: Set<AnyCancellable> = []

    // Family configuration
    @Published public private(set) var familyConfig: FamilyConfig = .unrestricted
    @Published public private(set) var configWarning: String?

    // Data (in-memory only, modest server limits)
    @Published public private(set) var users: [NodeUser] = []
    @Published public private(set) var conversations: [ConversationSummary] = []
    @Published public private(set) var groups: [NodeGroup] = []
    @Published public private(set) var events: [NodeEvent] = []
    @Published public private(set) var directThread: [DecodedDirectMessage] = []
    @Published public private(set) var groupThread: [GroupThreadItem] = []
    @Published public private(set) var isLoading: Bool = false

    // Presentation
    @Published public var errorMessage: String?
    @Published public var warningMessage: String?
    @Published public var selectedFeatureId: String = FeatureRegistry.peopleId
    @Published public var selectedPartnerHex: String?
    @Published public var selectedGroupId: String?
    @Published public var chatPath: [ChatDestination] = []

    private var pollTask: Task<Void, Never>?

    public init(
        enrollmentManager: EnrollmentManager,
        groupSessions: GroupSessionManager,
        configuration: TinyWebClientConfiguration
    ) {
        self.enrollmentManager = enrollmentManager
        self.groupSessions = groupSessions
        self.configuration = configuration
        // Views observe this model, so republish when either
        // Bluetooth role reports a change (sightings, radio
        // state, advertising, a signing failure).
        presenceScanner.$discoveries
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &presenceCancellables)
        presenceScanner.$bluetoothState
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &presenceCancellables)
        presenceAdvertiser.$bluetoothState
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &presenceCancellables)
        presenceAdvertiser.$isAdvertising
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &presenceCancellables)
        presenceAdvertiser.$lastError
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &presenceCancellables)
    }

    /// App entry: Keychain enrollment store + Info.plist config.
    public convenience init() {
        let configuration = (try? TinyWebClientConfiguration.fromInfoPlist())
            ?? TinyWebClientConfiguration(
                baseURL: URL(string: TinyWebClientConfiguration.defaultBaseURLString)!
            )
        let unsigned = TinyWebClient(configuration: configuration)
        let manager = EnrollmentManager(client: unsigned)
        let sessions = GroupSessionManager(identityProvider: { try manager.identity() })
        self.init(enrollmentManager: manager, groupSessions: sessions, configuration: configuration)
    }

    deinit { pollTask?.cancel() }

    // MARK: Derived state

    public var isEnrolled: Bool { meta?.phase == .enrolled }
    public var isPending: Bool { meta?.phase == .pending }
    /// The node has no household yet: "Set up a new family" is
    /// the primary action on Join.
    public var isFreshHousehold: Bool { setupStatus?.fresh == true }
    /// The one-time recovery-card step is on screen.
    public var showsRecoveryBackup: Bool { recoverySecretHex != nil }
    /// Continue stays disabled until "I've saved it" is tapped.
    public var canContinueFromRecoveryBackup: Bool {
        showsRecoveryBackup && recoverySaveConfirmed
    }
    /// The shell route for the current enrollment state.
    public var shellRoute: AppShellRoute {
        Self.shellRouteForEnrollment(isEnrolled: isEnrolled, isPending: isPending)
    }
    /// True while the full-screen gate (start or pending)
    /// replaces the tab bar.
    public var showsEnrollmentGate: Bool { shellRoute != .tabs }

    public static func shellRouteForEnrollment(isEnrolled: Bool, isPending: Bool) -> AppShellRoute {
        if isEnrolled { return .tabs }
        if isPending { return .pendingGate }
        return .startGate
    }

    public var pairingCode: String? { meta?.code }
    public var myPubkeyHex: String? { meta?.memberPubkey }
    public var hostServices: FeatureHostServices { FeatureHostServices(model: self) }
    public var visibleFeatures: [TinyWebFeature] {
        FeatureRegistry.visibleFeatures(config: familyConfig, isEnrolled: isEnrolled)
    }

    public func userName(forPubkeyHex hex: String) -> String {
        users.first { $0.pubkey == hex }?.username ?? TinyWebHex.short(hex)
    }

    public func showError(_ message: String) { errorMessage = message }
    public func dismissError() { errorMessage = nil }
    public func dismissWarning() { warningMessage = nil }

    private func surface(_ error: Error) {
        if let clientError = error as? TinyWebClientError {
            errorMessage = clientError.message
        } else if let joinError = error as? ApproveJoinError {
            errorMessage = Self.joinApprovalMessage(joinError)
        } else if let enrollmentError = error as? EnrollmentError, enrollmentError == .missingDeviceCert {
            errorMessage = "Ask to join again to refresh your code, then show the new code to a parent."
        } else if let groupError = error as? GroupSessionError, case .sessionRetired = groupError {
            errorMessage = "group keys rotated — press Send again"
        } else if let exchangeError = error as? PresenceExchangeError {
            errorMessage = exchangeError.plainMessage
        } else {
            errorMessage = error.localizedDescription
        }
    }

    private static func joinApprovalMessage(_ error: ApproveJoinError) -> String {
        switch error {
        case .malformedPayload(let message): return message
        case .notEnrolled: return "You need to finish joining before you can approve someone else."
        case .codeUnknownOrExpired(let message): return message
        case .codeAlreadyUsed: return "They have already joined — nothing left to approve."
        case .pubkeyMismatch: return "That join info does not match this request. Do not approve it — ask them to show you a fresh copy."
        }
    }

    // MARK: Bootstrap + enrollment

    public func bootstrap() async {
        _ = SodiumKit.initialize()
        do {
            meta = try enrollmentManager.meta()
        } catch { surface(error); return }
        switch meta?.phase {
        case .enrolled:
            statusText = "Enrolled."
            buildSignedClient()
            await refreshAll()
        case .pending:
            statusText = "Waiting for approval…"
            startPolling()
        case .keys:
            statusText = "Keys created — begin enrollment to get a pairing code."
        case nil:
            statusText = "Not enrolled yet."
        }
    }

    private func buildSignedClient() {
        do {
            signedClient = try enrollmentManager.signedClient(configuration: configuration)
        } catch { surface(error) }
    }

    // MARK: First-run founder setup

    /// Fetches `GET /setup/status` when Join opens while not
    /// enrolled. A failure is surfaced like every other error and
    /// leaves `setupStatus` nil, so Join falls back to the
    /// existing pairing-code flow.
    public func loadSetupStatus() async {
        guard !isEnrolled, !showsRecoveryBackup else { return }
        do {
            setupStatus = try await enrollmentManager.setupStatus()
        } catch {
            setupStatus = nil
            surface(error)
        }
    }

    /// The node only accepts device labels made of letters, digits,
    /// and `._-` (1-64 chars). Turn whatever the user typed into a
    /// label the node will accept, so setup can never fail on it:
    /// any other character becomes a dash; empty falls back to
    /// "iPhone".
    static func sanitizedDeviceLabel(_ raw: String) -> String {
        let allowed = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-")
        var out = ""
        for ch in raw {
            out.append(allowed.contains(ch) ? ch : "-")
        }
        out = out.trimmingCharacters(in: CharacterSet(charactersIn: "-."))
        if out.isEmpty { return "iPhone" }
        return String(out.prefix(64))
    }

    /// This phone's own name as a label for the family box,
    /// cleaned to the rules the box accepts.
    static func currentDeviceLabel() -> String {
        sanitizedDeviceLabel(UIDevice.current.name)
    }

    /// Groups a long hex secret into chunks of four so it is easier
    /// to write down or print. Display only; the secret is unchanged.
    static func groupedRecoverySecret(_ hex: String) -> String {
        var parts: [String] = []
        var i = hex.startIndex
        while i < hex.endIndex {
            let j = hex.index(i, offsetBy: 4, limitedBy: hex.endIndex) ?? hex.endIndex
            parts.append(String(hex[i..<j]))
            i = j
        }
        return parts.joined(separator: " ")
    }

    /// Submits the "Set up a new family" form. On success the
    /// identity is already persisted as enrolled (see
    /// `EnrollmentManager.setupFounder`); the recovery-card step
    /// is shown once before the normal enrolled state takes over.
    /// On failure (e.g. the 409 for an already-set-up household)
    /// the error is surfaced and Join returns to the join flow.
    public func submitFounderSetup() async {
        let name = displayNameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let label = deviceLabelDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { errorMessage = "Enter your name."; return }
        isLoading = true; defer { isLoading = false }
        do {
            let outcome = try await enrollmentManager.setupFounder(
                displayName: name, deviceLabel: AppModel.sanitizedDeviceLabel(label)
            )
            meta = outcome.meta
            recoverySecretHex = outcome.recoverySecretHex
            recoverySaveConfirmed = false
            statusText = "Family created — save your recovery card."
            buildSignedClient()
        } catch {
            recoverySecretHex = nil
            recoverySaveConfirmed = false
            setupStatus = nil
            surface(error)
        }
    }

    /// Continue from the recovery-card step. A no-op until the
    /// founder confirms they saved the card; afterwards the
    /// secret is dropped and the enrolled state takes over
    /// (signed client + refresh, tabs per the visibility rules).
    public func continueFromRecoveryBackup() async {
        guard canContinueFromRecoveryBackup else { return }
        recoverySecretHex = nil
        recoverySaveConfirmed = false
        statusText = "Enrolled."
        buildSignedClient()
        await refreshAll()
    }

    // MARK: First-scan entry

    /// Routes one scanned code. A good code is remembered for
    /// the name step; anything else becomes a short message.
    public func handleScannedEntryCode(_ raw: String) {
        scanMessage = nil
        do {
            entryRoute = try EntryCode.parse(raw)
        } catch let error as EntryCodeError {
            entryRoute = nil
            scanMessage = error.plainMessage
        } catch {
            entryRoute = nil
            scanMessage = "That code is not for this app. Try scanning the code again."
        }
    }

    /// Forgets the scanned code and goes back to the scan button.
    public func clearEntryRoute() {
        entryRoute = nil
        scanMessage = nil
    }

    /// The Settings scan entry: the same live-scanner routing
    /// as the front-door gate (`handleScannedEntryCode`), so a
    /// setup code and a join code are read exactly the same way.
    /// Settings only exists on an enrolled phone, and this phone
    /// holds a single enrollment, so a good code for another
    /// family is stopped here with a plain message — the route
    /// is dropped and the existing enrollment, node and signed
    /// client are left untouched rather than overwritten.
    public func handleSettingsScannedCode(_ raw: String) {
        settingsScanMessage = nil
        handleScannedEntryCode(raw)
        if let scanMessage {
            settingsScanMessage = scanMessage
            return
        }
        guard entryRoute != nil else { return }
        if isEnrolled {
            entryRoute = nil
            settingsScanMessage = Self.alreadyInFamilyMessage
        }
    }

    /// Talks to the family box a scanned code named, from now on.
    private func useScannedNode(_ nodeURL: URL) {
        enrollmentManager.useNode(nodeURL)
        configuration = TinyWebClientConfiguration(
            baseURL: nodeURL, apiKey: configuration.apiKey
        )
    }

    /// The one action on the name step: sets up a new family or
    /// joins one, following the scanned code. Only a name is
    /// asked; this phone's label comes from the phone itself.
    public func submitScannedEntry() async {
        guard let route = entryRoute else { return }
        // Defense in depth for the Settings entry: never let a
        // second setup/join reach `useScannedNode` or the store
        // while this phone is enrolled (see
        // `handleSettingsScannedCode`).
        if isEnrolled {
            entryRoute = nil
            settingsScanMessage = Self.alreadyInFamilyMessage
            return
        }
        let name = displayNameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { errorMessage = "Enter your name."; return }
        let label = Self.currentDeviceLabel()
        isLoading = true; defer { isLoading = false }
        switch route {
        case .setup(let nodeURL):
            useScannedNode(nodeURL)
            do {
                let outcome = try await enrollmentManager.setupFounder(
                    displayName: name, deviceLabel: label
                )
                meta = outcome.meta
                recoverySecretHex = outcome.recoverySecretHex
                recoverySaveConfirmed = false
                entryRoute = nil
                statusText = "Family created — save your recovery card."
                buildSignedClient()
            } catch {
                recoverySecretHex = nil
                recoverySaveConfirmed = false
                surface(error)
            }
        case .join(let nodeURL, let inviteCode):
            useScannedNode(nodeURL)
            do {
                _ = try enrollmentManager.createIdentity(
                    displayName: name, deviceLabel: label
                )
                _ = try await enrollmentManager.begin(inviteCode: inviteCode)
                meta = try enrollmentManager.meta()
                entryRoute = nil
                let result = try await enrollmentManager.check()
                await handleEnrollmentCheck(result)
                switch result {
                case .pending:
                    statusText = "Waiting for a parent to let you in…"
                    startPolling()
                default:
                    break
                }
            } catch { surface(error) }
        }
    }

    public func createIdentityAndBegin() async {
        let name = displayNameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let label = deviceLabelDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { errorMessage = "Enter your name."; return }
        isLoading = true; defer { isLoading = false }
        do {
            _ = try enrollmentManager.createIdentity(
                displayName: name, deviceLabel: AppModel.sanitizedDeviceLabel(label)
            )
            _ = try await enrollmentManager.begin()
            meta = try enrollmentManager.meta()
            statusText = "Waiting for approval…"
            startPolling()
        } catch { surface(error) }
    }

    /// Cancellable polling via EnrollmentManager.pollUntilApproved.
    public func startPolling() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await self.enrollmentManager.pollUntilApproved(
                    intervalSeconds: 2, timeoutSeconds: 600
                )
                if Task.isCancelled { return }
                await self.handleEnrollmentCheck(result)
            } catch is CancellationError {
                // Cancelled on reset/new begin: nothing to surface.
            } catch {
                if !Task.isCancelled { self.surface(error) }
            }
        }
    }

    public func cancelPolling() { pollTask?.cancel(); pollTask = nil }

    public func checkNow() async {
        do {
            let result = try await enrollmentManager.check()
            await handleEnrollmentCheck(result)
        } catch { surface(error) }
    }

    private func handleEnrollmentCheck(_ result: EnrollmentCheck) async {
        do { meta = try enrollmentManager.meta() } catch { surface(error) }
        switch result {
        case .approved:
            cancelPolling()
            stopJoinerPresence()
            statusText = "Enrolled."
            buildSignedClient()
            await refreshAll()
        case .pending(let expiresAt):
            statusText = "Waiting for approval… (expires \(Self.formatTime(expiresAt)))"
        case .expired:
            statusText = "Pairing code expired — begin again."
        case .unknown:
            statusText = "Pairing code not recognised — begin again."
        }
    }

    // MARK: Parent-side join approval

    /// The join info this phone shows a parent while waiting to
    /// be approved, or nil when there is nothing to show yet.
    public var joinPayloadString: String? {
        (try? enrollmentManager.joinPayload().encodedString()) ?? nil
    }

    /// "Look up" step: checks a pairing code with the family box
    /// and shows who is asking. Nothing is approved yet.
    public func lookupJoinRequest() async {
        await lookupJoinRequest(code: joinCodeDraft)
    }

    /// Looks up one pairing code — the code read from the QR code
    /// on the joining phone, never typed by hand.
    public func lookupJoinRequest(code rawCode: String) async {
        joinApprovalStatus = nil
        pendingJoiner = nil
        isCheckingJoin = true; defer { isCheckingJoin = false }
        do {
            let found = try await enrollmentManager.lookupPendingJoin(code: rawCode)
            pendingJoiner = found
            rememberPendingJoiner(found)
        } catch { surface(error) }
    }

    /// Remembers one looked-up pending enrollment so Bluetooth
    /// sightings can be matched to it by service-data.
    public func rememberPendingJoiner(_ pending: PendingJoiner) {
        knownPendingJoiners.removeAll { $0.code == pending.code }
        knownPendingJoiners.append(pending)
    }

    /// Handles the QR code on a joining phone: reads who they are
    /// from it, looks them up with the family box, and shows them
    /// for approval. A code that cannot be read is a short
    /// message, never a crash.
    public func handleScannedJoinerCode(_ raw: String) async {
        let scanned: JoinPayload
        do {
            scanned = try JoinPayload.decoded(from: raw)
        } catch {
            errorMessage = "That code could not be read. Ask them to show it again and hold it steady."
            return
        }
        await lookupJoinRequest(code: scanned.code)
    }

    /// Makes a fresh join code for someone else and the QR string
    /// that carries it to their phone.
    public func createInvite() async {
        isCreatingInvite = true; defer { isCreatingInvite = false }
        do {
            let invite = try await enrollmentManager.createInvite()
            inviteQRString = EntryCode.joinString(
                nodeBase: configuration.baseURL.absoluteString,
                inviteCode: invite.code
            )
        } catch { surface(error) }
    }

    /// Clears the looked-up person when the code changes
    /// (the success note stays until the next look-up).
    public func joinCodeDidChange() {
        pendingJoiner = nil
    }

    public func approvePendingJoin() async {
        guard let joiner = pendingJoiner else { return }
        isApprovingJoin = true; defer { isApprovingJoin = false }
        do {
            let result = try await enrollmentManager.approvePendingJoin(joiner)
            pendingJoiner = nil
            joinCodeDraft = ""
            joinApprovalStatus = result.status == "approved"
                ? "\(joiner.displayName) can now open the app on their \(joiner.deviceLabel)."
                : "\(joiner.displayName)'s request is sorted."
            await loadUsers()
        } catch { surface(error) }
    }

    // MARK: Bluetooth presence-proof joining

    /// People nearby whose Bluetooth sighting matches a pending
    /// enrollment this parent can see, strongest signal first.
    public var nearbyJoiners: [NearbyJoiner] {
        let matched = presenceScanner.discoveries.compactMap { discovery in
            guard let pending = knownPendingJoiners.first(where: {
                Presence.serviceData(forPairingCode: $0.code) == discovery.serviceData
            }) else { return nil }
            return NearbyJoiner(
                pending: pending,
                peripheralId: discovery.id,
                displayName: discovery.name ?? pending.displayName,
                rssi: discovery.rssi
            )
        }
        return matched.sorted { $0.rssi > $1.rssi }
    }

    /// Joiner side: advertise while the waiting screen is open.
    public func startJoinerPresence() {
        do {
            let serviceData = try enrollmentManager.presenceServiceData()
            let displayName = try enrollmentManager.presenceDisplayName()
            let manager = enrollmentManager
            presenceAdvertiser.start(
                displayName: displayName, serviceData: serviceData
            ) { nonce, parentDevicePubkey in
                try manager.signPresenceProof(
                    nonce: nonce, parentDevicePubkey: parentDevicePubkey)
            }
        } catch { surface(error) }
    }

    /// Joiner side: stop advertising (approved, or the waiting
    /// screen went away).
    public func stopJoinerPresence() {
        presenceAdvertiser.stop()
    }

    /// Parent side: scan while the approve screen is open.
    public func startNearbyPresenceScan() {
        presenceScanner.startScanning()
    }

    public func stopNearbyPresenceScan() {
        presenceScanner.stopScanning()
    }

    /// One presence approval attempt: fetch a fresh challenge
    /// from the box, run the GATT exchange with the joining
    /// phone, and approve with the proof attached.
    private func presenceApproveAttempt(_ nearby: NearbyJoiner) async throws {
        let challenge = try await enrollmentManager.presenceChallenge(code: nearby.pending.code)
        let nonce = try TinyWebHex.decode(challenge.nonce)
        guard nonce.count == Presence.nonceSize else {
            throw TinyWebClientError.decoding(
                "The family box sent a short presence challenge. Try again.")
        }
        let parentDevicePubkey = try enrollmentManager.identity().device.publicKey
        guard let challengeValue = Presence.challengeWriteValue(
            nonce: nonce, parentDevicePubkey: parentDevicePubkey) else {
            throw TinyWebClientError.decoding(
                "This phone could not start the in-person check. Try again.")
        }
        let exchange = try await presenceScanner.runPresenceExchange(
            peripheralId: nearby.peripheralId, challengeValue: challengeValue)
        _ = try await enrollmentManager.approvePendingJoin(
            nearby.pending,
            presenceNonceHex: challenge.nonce,
            presenceSignatureHex: exchange.signature.twHex
        )
    }

    private func isStaleChallengeError(_ error: Error) -> Bool {
        guard let clientError = error as? TinyWebClientError,
              case .node(_, let message) = clientError else { return false }
        return PresenceFailure.isStaleChallenge(nodeMessage: message)
    }

    /// Shows a presence approval failure in plain words.
    private func surfacePresenceError(_ error: Error) {
        if let clientError = error as? TinyWebClientError,
           case .node(_, let message) = clientError,
           let plain = PresenceFailure.message(nodeMessage: message) {
            errorMessage = plain
        } else {
            surface(error)
        }
    }

    /// Parent taps a nearby person: challenge, GATT exchange,
    /// approve with the proof. A challenge that expired on the
    /// way gets one fresh retry; after that the failure is
    /// shown in plain words, never silently.
    public func approveNearbyJoin(_ nearby: NearbyJoiner) async {
        guard !isPresenceApproving, !isApprovingJoin else { return }
        isPresenceApproving = true; defer { isPresenceApproving = false }
        do {
            try await presenceApproveAttempt(nearby)
        } catch {
            guard isStaleChallengeError(error) else {
                surfacePresenceError(error)
                return
            }
            do {
                try await presenceApproveAttempt(nearby)
            } catch {
                surfacePresenceError(error)
                return
            }
        }
        knownPendingJoiners.removeAll { $0.code == nearby.pending.code }
        if pendingJoiner?.code == nearby.pending.code { pendingJoiner = nil }
        joinApprovalStatus =
            "\(nearby.pending.displayName) can now open the app on their \(nearby.pending.deviceLabel)."
        await loadUsers()
    }

    public func resetEnrollment() {
        cancelPolling()
        stopJoinerPresence()
        stopNearbyPresenceScan()
        knownPendingJoiners = []
        do {
            try enrollmentManager.reset()
            try groupSessions.resetAllState()
        } catch { surface(error); return }
        signedClient = nil
        meta = nil
        setupStatus = nil
        recoverySecretHex = nil
        recoverySaveConfirmed = false
        users = []; conversations = []; groups = []; events = []
        directThread = []; groupThread = []
        selectedPartnerHex = nil; selectedGroupId = nil
        joinCodeDraft = ""; pendingJoiner = nil; joinApprovalStatus = nil
        entryRoute = nil; scanMessage = nil; inviteQRString = nil
        familyConfig = .unrestricted; configWarning = nil
        selectedFeatureId = FeatureRegistry.peopleId
        statusText = "Not enrolled yet."
    }

    // MARK: Refresh

    public func refreshAll() async {
        guard signedClient != nil else { return }
        isLoading = true; defer { isLoading = false }
        await refreshFamilyConfig()
        await loadUsers()
        await loadConversations()
        await loadGroups()
        await loadEvents()
    }

    /// Failure sets a warning and falls back to unrestricted —
    /// features are never hidden on an error.
    public func refreshFamilyConfig() async {
        guard let client = signedClient else { return }
        do {
            familyConfig = try await client.fetchFamilyConfig()
            configWarning = nil
        } catch {
            familyConfig = .unrestricted
            configWarning = "Could not load family configuration (\(Self.describe(error))); showing all apps."
        }
        // Keep the selected tab valid under the new visibility.
        if !visibleFeatures.contains(where: { $0.id == selectedFeatureId }) {
            selectedFeatureId = visibleFeatures.first?.id ?? FeatureRegistry.peopleId
        }
    }

    public func loadUsers() async {
        guard let client = signedClient else { return }
        do { users = try await client.getUsers() } catch { surface(error) }
    }

    public func loadConversations() async {
        guard let client = signedClient, let me = myPubkeyHex else { return }
        do {
            conversations = try await client.getConversations(userPubkeyHex: me)
        } catch { surface(error) }
    }

    public func loadGroups() async {
        guard let client = signedClient else { return }
        do {
            groups = try await client.getGroups()
            for group in groups { groupSessions.noteGroupMembers(group) }
        } catch { surface(error) }
    }

    /// Loads [now, now+30d].
    public func loadEvents() async {
        guard let client = signedClient else { return }
        let now = Int64(Date().timeIntervalSince1970)
        do {
            events = try await client.getEvents(from: now, to: now + 30 * 86_400)
        } catch { surface(error) }
    }

    // MARK: People / direct messages

    public func selectPerson(_ user: NodeUser) async {
        selectedPartnerHex = user.pubkey
        selectedFeatureId = FeatureRegistry.chatId
        chatPath = [.direct(user.pubkey)]
        await loadDirectThread(partnerHex: user.pubkey)
    }

    public func loadDirectThread(partnerHex: String) async {
        guard let client = signedClient, let me = myPubkeyHex else { return }
        selectedPartnerHex = partnerHex
        do {
            let identity = try enrollmentManager.identity()
            let messages = try await client.getConversation(
                userPubkeyHex: me, withPubkeyHex: partnerHex
            )
            directThread = Messaging.decodeDirect(messages: messages, ourKeyPair: identity.member)
        } catch { surface(error) }
    }

    public func sendDirectMessage(to partnerHex: String, text: String) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let client = signedClient else { return }
        do {
            let identity = try enrollmentManager.identity()
            let message = try Messaging.makeDirectMessage(
                recipientPubkey: TinyWebHex.decode(partnerHex),
                text: trimmed, identity: identity
            )
            try await client.submitMessage(message.encoded())
            await loadDirectThread(partnerHex: partnerHex)
        } catch { surface(error) }
    }

    // MARK: Groups

    public func createGroup(name: String, memberPubkeys: [String]) async {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !memberPubkeys.isEmpty, let client = signedClient else { return }
        do {
            _ = try await client.createGroup(name: trimmed, members: memberPubkeys)
            await loadGroups()
        } catch { surface(error) }
    }

    public func selectGroup(_ group: NodeGroup) async {
        selectedGroupId = group.group_id
        await loadGroupThread(group: group)
    }

    /// Accepts pending shares first (warnings surfaced), then
    /// loads recent messages, filters to the group and decrypts
    /// each. Undecryptable messages stay visible with a reason.
    public func loadGroupThread(group: NodeGroup) async {
        guard let client = signedClient, let me = myPubkeyHex else { return }
        selectedGroupId = group.group_id
        do {
            let accepted = try await groupSessions.acceptPendingShares(using: client)
            if !accepted.warnings.isEmpty {
                warningMessage = accepted.warnings.joined(separator: "\n")
            }
            let recent = try await client.getRecentMessages(userPubkeyHex: me, limit: 100)
            let mine = recent
                .filter { $0.header.groupId?.twHex == group.group_id }
                .sorted { $0.header.timestamp < $1.header.timestamp }
            groupThread = mine.map { message in
                let result = groupSessions.decryptGroupMessage(message)
                return GroupThreadItem(
                    id: "\(message.sessionId.twHex):\(message.header.senderPubkey.twHex):\(message.messageIndex):\(message.header.timestamp)",
                    text: result.text,
                    error: result.error,
                    isMine: message.header.senderPubkey.twHex == me,
                    senderHex: message.header.senderPubkey.twHex,
                    timestamp: message.header.timestamp
                )
            }
        } catch { surface(error) }
    }

    /// On sessionRetired the draft is kept by the view and the
    /// user presses Send again — never silently resent.
    public func sendGroupMessage(group: NodeGroup, text: String) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let client = signedClient else { return }
        do {
            let sent = try await groupSessions.sendGroupText(using: client, group: group, text: trimmed)
            let warnings = sent.shareWarnings + sent.metadataWarnings
            if !warnings.isEmpty { warningMessage = warnings.joined(separator: "\n") }
            await loadGroupThread(group: group)
        } catch let error as GroupSessionError {
            if case .sessionRetired = error {
                errorMessage = "group keys rotated — press Send again"
            } else { surface(error) }
        } catch { surface(error) }
    }

    // MARK: Events

    public func createEvent(fields: Messaging.EventFields) async {
        guard let client = signedClient else { return }
        do {
            let identity = try enrollmentManager.identity()
            let bytes = try Messaging.buildEventEnvelope(fields: fields, identity: identity)
            try await client.submitEvent(bytes)
            await loadEvents()
        } catch { surface(error) }
    }

    // MARK: Formatting helpers

    public static func describe(_ error: Error) -> String {
        if let clientError = error as? TinyWebClientError { return clientError.message }
        return error.localizedDescription
    }

    public static func formatTime(_ unix: UInt64) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .none
        formatter.timeStyle = .short
        return formatter.string(from: Date(timeIntervalSince1970: TimeInterval(unix)))
    }

    public static func formatTime(_ unix: Int64, timeZoneId: String) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        formatter.timeZone = TimeZone(identifier: timeZoneId) ?? .current
        return formatter.string(from: Date(timeIntervalSince1970: TimeInterval(unix)))
    }
}

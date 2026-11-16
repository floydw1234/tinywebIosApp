import Combine
import Foundation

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

/// App-wide state and flows for the plugin shell. All thrown
/// errors land in `errorMessage`; warnings in `warningMessage`.
/// Nothing is swallowed silently.
@MainActor
public final class AppModel: ObservableObject {
    // Host services (exposed to features via FeatureHostServices)
    public let enrollmentManager: EnrollmentManager
    public let groupSessions: GroupSessionManager
    public let configuration: TinyWebClientConfiguration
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

    // Parent-side join approval
    @Published public var joinInfoDraft: String = ""
    @Published public private(set) var pendingJoiner: JoinPayload?
    @Published public private(set) var joinApprovalStatus: String?
    @Published public private(set) var isCheckingJoin: Bool = false
    @Published public private(set) var isApprovingJoin: Bool = false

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
    @Published public var selectedFeatureId: String = FeatureRegistry.joinId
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

    /// "Look up" step: reads the pasted join info and checks it
    /// with the family box. Nothing is approved yet.
    public func lookupJoinRequest() async {
        joinApprovalStatus = nil
        pendingJoiner = nil
        let payload: JoinPayload
        do {
            payload = try JoinPayload.decoded(from: joinInfoDraft)
        } catch {
            surface(ApproveJoinError.malformedPayload(
                "That join info could not be read. Check you pasted the whole thing and try again."))
            return
        }
        isCheckingJoin = true; defer { isCheckingJoin = false }
        do {
            _ = try await enrollmentManager.checkJoinPayload(payload)
            pendingJoiner = payload
        } catch { surface(error) }
    }

    /// Clears the looked-up person when the pasted text changes
    /// (the success note stays until the next look-up).
    public func joinInfoDidChange() {
        pendingJoiner = nil
    }

    public func approvePendingJoin() async {
        guard let payload = pendingJoiner else { return }
        isApprovingJoin = true; defer { isApprovingJoin = false }
        do {
            let result = try await enrollmentManager.approveJoin(payload: joinInfoDraft)
            pendingJoiner = nil
            joinInfoDraft = ""
            joinApprovalStatus = result.status == "approved"
                ? "\(payload.displayName) can now open the app on their \(payload.deviceLabel)."
                : "\(payload.displayName)'s request is sorted."
            await loadUsers()
        } catch { surface(error) }
    }

    public func resetEnrollment() {
        cancelPolling()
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
        joinInfoDraft = ""; pendingJoiner = nil; joinApprovalStatus = nil
        familyConfig = .unrestricted; configWarning = nil
        selectedFeatureId = FeatureRegistry.joinId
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
            selectedFeatureId = FeatureRegistry.joinId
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

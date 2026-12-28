import Combine
import Foundation
import OSLog

/// What letting people in needs from the family they are let into.
@MainActor
protocol LettingInHost: FeatureHost {
    var configuration: TinyWebClientConfiguration { get }
    var errorMessage: String? { get set }
    func currentEnrollmentManager() -> EnrollmentManager
    func enterStoreFatal(_ failure: FamilyStoreOpenException)
    func askAgainIfRefused(_ error: Error)
    func loadUsers() async
}

extension AppModel: LettingInHost {}

/// A parent letting someone in who is in the room: the invite on
/// screen, who is waiting on it, and the Bluetooth check that they are
/// really there.
@MainActor
public final class LettingInModel: ObservableObject, FeatureModel {
    weak var host: (any LettingInHost)?
    var featureHost: (any FeatureHost)? { host }

    @Published public private(set) var approvalsCan = Capabilities.nothing
    @Published public private(set) var pendingJoiner: PendingJoiner?
    @Published public private(set) var joinApprovalStatus: String?
    @Published public private(set) var isCheckingJoin: Bool = false
    /// How long a shown invite stays good, matching the node's
    /// pending-enrollment lifetime: a joiner who scanned it has
    /// this long to appear, and the parent may wander away and
    /// come back without killing the joins it started.
    public static let parentInviteLifetime: TimeInterval = 10 * 60

    /// Invite this parent is showing (Front Door): one current
    /// invite per family, kept while it is fresh. Leaving the
    /// card does not discard it; only aging past
    /// `parentInviteLifetime` rotates it. The QR payload built
    /// from it encodes this family's box. The id and its
    /// creation time persist in `UserDefaults` (not a secret),
    /// so relaunching keeps the same invite while it is fresh.
    @Published public private(set) var parentInviteId: String?
    @Published public private(set) var parentInvitePayload: String?
    @Published public private(set) var parentInviteCreatedAt: Date?
    private var parentInviteTask: Task<Void, Never>?
    let parentInviteDefaults: UserDefaults
    let parentInviteNow: () -> Date

    /// Whole minutes the shown invite stays good, computed
    /// from its creation time; nil when no invite is shown.
    public var parentInviteRemainingMinutes: Int? {
        guard let parentInviteCreatedAt else { return nil }
        let remaining = Self.parentInviteLifetime
            - parentInviteNow().timeIntervalSince(parentInviteCreatedAt)
        guard remaining > 0 else { return 0 }
        return Int(ceil(remaining / 60))
    }

    /// Plain-words caption for the card, e.g. "This code works
    /// for about 10 minutes" when the invite is fresh.
    public var parentInviteLifetimeText: String? {
        guard parentInviteId != nil,
              let minutes = parentInviteRemainingMinutes else { return nil }
        if minutes <= 0 { return "This code has expired. Close and reopen to get a fresh code." }
        if minutes == 1 { return "This code works for about 1 minute" }
        return "This code works for about \(minutes) minutes"
    }

    /// Parent side: scans for joining phones while approving.
    public let presenceScanner = PresenceScanner()
    /// GATT presence exchange seam: nil runs the real exchange
    /// on `presenceScanner`; tests inject a fake exchange so the
    /// approval flow can run without Bluetooth hardware.
    public typealias PresenceExchangeHandler =
        (UUID, Data, Data?) async throws -> PresenceExchangeResult
    let presenceExchangeHandler: PresenceExchangeHandler?
    /// Pending enrollments this parent can see (each came from a
    /// signed `GET /enroll/pending` lookup), matched against the
    /// identity read over GATT from each nearby joining phone.
    @Published public private(set) var knownPendingJoiners: [PendingJoiner] = []
    @Published public private(set) var isPresenceApproving: Bool = false
    /// Code of the joiner whose Allow button is running the
    /// presence exchange, so only that row shows progress.
    @Published public private(set) var approvingJoinerCode: String?
    /// Plain-words failure of the last Allow attempt, keyed by
    /// pending code, so it is said on that joiner's own row
    /// and their button stays available to retry.
    @Published public private(set) var joinApprovalErrors: [String: String] = [:]
    private static let presenceLog = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "TinyWeb", category: "Presence")
    private var scannerCancellables: Set<AnyCancellable> = []

    init(
        defaults: UserDefaults, now: @escaping () -> Date, exchange: PresenceExchangeHandler?
    ) {
        parentInviteDefaults = defaults
        parentInviteNow = now
        presenceExchangeHandler = exchange
        presenceScanner.$discoveries
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &scannerCancellables)
        presenceScanner.$bluetoothState
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &scannerCancellables)
        presenceScanner.$recentEvents
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &scannerCancellables)
    }

    // MARK: The invite kept on this phone

    /// Storage scope for the current invite: this model's family
    /// when there is one, otherwise this phone's family box, so
    /// one family's invite never appears in another family.
    /// `nil` when neither exists: there is no box to scope an
    /// invite to, so nothing is persisted, loaded, or cleared —
    /// never an invented placeholder scope.
    private var parentInviteFamilyKey: String? {
        activeFamilyId ?? host?.configuration.baseURL?.absoluteString
    }

    private func parentInviteKey(_ suffix: String) -> String? {
        // Format owned by FamilyStateManifest (single builder);
        // the family-key resolution above stays here.
        guard let parentInviteFamilyKey else { return nil }
        return FamilyStateManifest.parentInviteKey(
            familyKey: parentInviteFamilyKey, suffix: suffix)
    }

    private func persistParentInvite(id: String, createdAt: Date) {
        guard let idKey = parentInviteKey("id"),
              let createdAtKey = parentInviteKey("createdAt") else { return }
        parentInviteDefaults.set(id, forKey: idKey)
        parentInviteDefaults.set(
            createdAt.timeIntervalSince1970, forKey: createdAtKey)
    }

    private func clearPersistedParentInvite() {
        guard let idKey = parentInviteKey("id"),
              let createdAtKey = parentInviteKey("createdAt") else { return }
        parentInviteDefaults.removeObject(forKey: idKey)
        parentInviteDefaults.removeObject(forKey: createdAtKey)
    }

    private func loadPersistedParentInvite() -> (id: String, createdAt: Date)? {
        guard let idKey = parentInviteKey("id"),
              let createdAtKey = parentInviteKey("createdAt"),
              let id = parentInviteDefaults.string(forKey: idKey),
              EntryCode.isWellFormedInviteId(id) else { return nil }
        let stamp = parentInviteDefaults.double(forKey: createdAtKey)
        guard stamp > 0 else { return nil }
        return (id, Date(timeIntervalSince1970: stamp))
    }

    private func isParentInviteFresh(createdAt: Date, now: Date) -> Bool {
        now.timeIntervalSince(createdAt) < Self.parentInviteLifetime
    }

    /// Restores the persisted invite when it is still fresh, so
    /// leaving and returning to the card — and relaunching the
    /// app — keep showing the same code. An aged-out invite is
    /// forgotten here; the next `startParentInvite` mints fresh.
    func restorePersistedParentInvite() {
        guard parentInviteId == nil else { return }
        guard let persisted = loadPersistedParentInvite() else { return }
        guard isParentInviteFresh(createdAt: persisted.createdAt, now: parentInviteNow()) else {
            clearPersistedParentInvite()
            return
        }
        // No box named: no payload to show (a QR against an
        // unnamed box must never be minted).
        guard let nodeBase = host?.configuration.baseURL?.absoluteString else { return }
        parentInviteId = persisted.id
        parentInviteCreatedAt = persisted.createdAt
        parentInvitePayload = EntryCode.inviteString(
            nodeBase: nodeBase, inviteId: persisted.id)
    }

    // MARK: Showing the invite

    /// Shows the family's current invite on the Front Door card
    /// and starts watching for the person who scans it. The
    /// payload encodes this family's node base URL. A still-fresh
    /// invite (in memory or persisted) is reused, so leaving and
    /// returning — or relaunching — keeps the joins it started
    /// alive; a new invite is minted only when there is none or
    /// it has aged past `parentInviteLifetime`, and only then are
    /// the remembered joiners keyed to the old invite dropped.
    /// Approving a joiner never consumes the invite.
    public func startParentInvite() {
        // Unconfigured (no family box named): refuse visibly at
        // this owner before anything is minted, persisted, or
        // watched — no invite id, no pending-join loop against
        // an unnamed box (CB-7).
        guard host?.configuration.baseURL != nil else {
            parentInviteTask?.cancel()
            parentInviteTask = nil
            host?.errorMessage = TinyWebClientConfiguration.missingBaseURLMessage
            return
        }
        Self.presenceLog.info("Presence parent invite flow starting")
        parentInviteTask?.cancel()
        restorePersistedParentInvite()
        let now = parentInviteNow()
        if let inviteId = parentInviteId, let createdAt = parentInviteCreatedAt,
           isParentInviteFresh(createdAt: createdAt, now: now) {
            Self.presenceLog.info(
                "Presence reusing fresh parent invite id=\(inviteId, privacy: .private)")
            persistParentInvite(id: inviteId, createdAt: createdAt)
        } else {
            let inviteId = EntryCode.makeInviteId()
            Self.presenceLog.info(
                "Presence minting new parent invite id=\(inviteId, privacy: .private)")
            parentInviteId = inviteId
            parentInviteCreatedAt = now
            persistParentInvite(id: inviteId, createdAt: now)
            knownPendingJoiners = []
            joinApprovalErrors = [:]
            pendingJoiner = nil
        }
        if let inviteId = parentInviteId,
           let nodeBase = host?.configuration.baseURL?.absoluteString {
            parentInvitePayload = EntryCode.inviteString(
                nodeBase: nodeBase, inviteId: inviteId)
        }
        // Rebuild the scanner's watched set from the kept invite
        // and the joiners already remembered for it.
        presenceScanner.updateWatchedPending(knownPendingJoiners, inviteId: parentInviteId)
        parentInviteTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refreshParentInvitePending()
                do {
                    try await Task.sleep(nanoseconds: 2_000_000_000)
                } catch { return }
            }
        }
    }

    /// The card went away: only the polling task and the scanner
    /// stop. The invite id, its payload, its creation time and
    /// the joiners keyed to it are kept (and persisted), so the
    /// pending enrollments a joiner started can still appear
    /// when the parent returns.
    public func stopParentInvite() {
        Self.presenceLog.info("Presence parent invite flow stopping (invite kept)")
        parentInviteTask?.cancel()
        parentInviteTask = nil
        presenceScanner.stopScanning()
    }

    /// One refresh of the pending list for the shown invite:
    /// remembers every entry whose `invite_id` equals it, so the
    /// identity read over GATT can be matched to it. Polling
    /// failures are silent here — approving surfaces its own
    /// errors, and a failed refresh simply tries again.
    public func refreshParentInvitePending() async {
        guard let host, let inviteId = parentInviteId else { return }
        isCheckingJoin = true; defer { isCheckingJoin = false }
        do {
            let (found, can) = try await host.currentEnrollmentManager().lookupPendingJoins(inviteId: inviteId)
            approvalsCan = can
            Self.presenceLog.info(
                "Presence pending lookup for invite id=\(inviteId, privacy: .private) found=\(found.count)")
            // Each refresh is authoritative for this invite:
            // joiners the box no longer lists (expired, approved
            // elsewhere, abandoned) are pruned, not kept forever.
            var deduped: [PendingJoiner] = []
            for joiner in found
            where !deduped.contains(where: { $0.approvalKey == joiner.approvalKey }) {
                deduped.append(joiner)
            }
            knownPendingJoiners = deduped
            pendingJoiner = deduped.first
            joinApprovalErrors = joinApprovalErrors.filter { key, _ in
                deduped.contains(where: { $0.approvalKey == key })
            }
            presenceScanner.updateWatchedPending(knownPendingJoiners, inviteId: parentInviteId)
        } catch let failure as FamilyStoreOpenException {
            Self.presenceLog.error(
                "Presence pending lookup halted: family store could not be opened; blocking")
            host.enterStoreFatal(failure)
        } catch {
            Self.presenceLog.error(
                "Presence pending lookup failed, will retry: \(error.localizedDescription, privacy: .public)")
            // Keep watching: the next poll retries.
        }
    }

    /// Who is asking to join with the invite kept on this phone, for
    /// the action dot, without opening the Front Door.
    func checkForJoiners() async {
        restorePersistedParentInvite()
        guard let createdAt = parentInviteCreatedAt,
              isParentInviteFresh(createdAt: createdAt, now: parentInviteNow()) else { return }
        await refreshParentInvitePending()
    }

    /// Remembers one pending enrollment so the identity read
    /// over GATT from a nearby phone can be matched to it.
    public func rememberPendingJoiner(_ pending: PendingJoiner) {
        Self.presenceLog.info(
            "Presence remembering pending joiner name=\(pending.displayName, privacy: .private) device=\(pending.deviceLabel, privacy: .private) watched=\(self.knownPendingJoiners.count + 1)")
        knownPendingJoiners.removeAll { $0.approvalKey == pending.approvalKey }
        knownPendingJoiners.append(pending)
        presenceScanner.updateWatchedPending(knownPendingJoiners, inviteId: parentInviteId)
    }

    // MARK: Who is nearby

    /// People nearby whose identity, read over GATT after
    /// connecting, matches a pending enrollment this parent can
    /// see, strongest signal first. Only verified discoveries
    /// (token read + matched) appear here.
    public var nearbyJoiners: [NearbyJoiner] {
        let matched: [NearbyJoiner] = presenceScanner.discoveries.compactMap { discovery -> NearbyJoiner? in
            guard let token = discovery.identityToken,
                  let pending = Presence.matchPending(
                    token: token, pending: knownPendingJoiners, inviteId: parentInviteId)
            else { return nil }
            return NearbyJoiner(
                pending: pending,
                peripheralId: discovery.id,
                displayName: discovery.name ?? pending.displayName,
                rssi: discovery.rssi
            )
        }
        return matched.sorted { $0.rssi > $1.rssi }
    }

    /// Nearby joining phones seen on the radio but not yet
    /// identity-verified. They are shown only as nearby, with no
    /// name or identity claim.
    public var nearbyCandidateCount: Int {
        presenceScanner.discoveries.filter { !$0.isIdentityVerified }.count
    }

    /// Parent side: scan while the approve screen is open.
    public func startNearbyPresenceScan() {
        Self.presenceLog.info(
            "Presence parent scan starting watched=\(self.knownPendingJoiners.count) invite=\(self.parentInviteId ?? "none", privacy: .private)")
        presenceScanner.updateWatchedPending(knownPendingJoiners, inviteId: parentInviteId)
        presenceScanner.startScanning()
    }

    public func stopNearbyPresenceScan() {
        Self.presenceLog.info("Presence parent scan stopping")
        presenceScanner.stopScanning()
    }

    /// One presence approval attempt: fetch a fresh challenge
    /// from the box, run the GATT exchange with the joining
    /// phone, and approve with the proof attached.
    private func presenceApproveAttempt(
        _ nearby: NearbyJoiner,
        role: FamilyRole,
        fledglingSponsorMemberPubkey: String?
    ) async throws {
        guard let host else { throw BoxRequestError.notConnected }
        Self.presenceLog.info("Presence exchange step: fetching challenge")
        let challenge = try await host.currentEnrollmentManager().presenceChallenge(for: nearby.pending)
        Self.presenceLog.info("Presence exchange step: got challenge, running GATT exchange")
        let nonce = try TinyWebHex.decode(challenge.nonce)
        guard nonce.count == Presence.nonceSize else {
            throw TinyWebClientError.decoding(
                "The family box sent a short presence challenge. Try again.")
        }
        let parentDevicePubkey = try activeIdentity().device.publicKey
        guard let challengeValue = Presence.challengeWriteValue(
            nonce: nonce, parentDevicePubkey: parentDevicePubkey) else {
            throw TinyWebClientError.decoding(
                "This phone could not start the in-person check. Try again.")
        }
        let exchange: PresenceExchangeResult
        if let presenceExchangeHandler {
            exchange = try await presenceExchangeHandler(
                nearby.peripheralId, challengeValue,
                Presence.expectedToken(for: nearby.pending))
        } else {
            exchange = try await presenceScanner.runPresenceExchange(
                peripheralId: nearby.peripheralId, challengeValue: challengeValue,
                expectedToken: Presence.expectedToken(for: nearby.pending))
        }
        Self.presenceLog.info(
            "Presence exchange step: GATT exchange done, approving with proof")
        _ = try await host.currentEnrollmentManager().approvePendingJoin(
            nearby.pending,
            presenceNonceHex: challenge.nonce,
            presenceSignatureHex: exchange.signature.twHex,
            role: role == .user ? nil : role,
            fledglingSponsorMemberPubkey: fledglingSponsorMemberPubkey
        )
        Self.presenceLog.info("Presence exchange step: approved")
    }

    private func isStaleChallengeError(_ error: Error) -> Bool {
        guard let clientError = error as? TinyWebClientError,
              case .node(_, let message) = clientError else { return false }
        return PresenceFailure.isStaleChallenge(nodeMessage: message)
    }

    /// A presence approval failure in plain words, for the
    /// row of the joiner whose Allow button ran it.
    private func plainPresenceFailure(_ error: Error) -> String {
        if let clientError = error as? TinyWebClientError,
           case .node(_, let message) = clientError,
           let plain = PresenceFailure.message(nodeMessage: message) {
            return plain
        }
        if let exchangeError = error as? PresenceExchangeError {
            return exchangeError.plainMessage
        }
        if let joinError = error as? ApproveJoinError {
            return Self.joinApprovalMessage(joinError)
        }
        return FriendlyError.message(for: error)
    }

    /// The Allow button on one nearby joiner's row: challenge,
    /// GATT exchange, approve with the proof. This is the one
    /// action that approves. A challenge that expired on the way
    /// gets one fresh retry; after that the failure is said in
    /// plain words on that joiner's row, their entry stays, and
    /// the button is available to retry.
    public func approveNearbyJoin(
        _ nearby: NearbyJoiner,
        role: FamilyRole = .user,
        fledglingSponsorMemberPubkey: String? = nil
    ) async {
        guard !isPresenceApproving else {
            Self.presenceLog.info("Presence approve blocked: another approval is running")
            return
        }
        if role == .fledgling,
           fledglingSponsorMemberPubkey == nil || fledglingSponsorMemberPubkey?.isEmpty == true {
            joinApprovalErrors[nearby.pending.approvalKey] =
                "A fledgling needs a sponsor: pick a sponsor first."
            return
        }
        Self.presenceLog.info(
            "Presence approve started name=\(nearby.pending.displayName, privacy: .private) peripheral=\(nearby.peripheralId.uuidString, privacy: .public)")
        isPresenceApproving = true
        approvingJoinerCode = nearby.pending.approvalKey
        joinApprovalErrors[nearby.pending.approvalKey] = nil
        defer {
            isPresenceApproving = false
            approvingJoinerCode = nil
        }
        do {
            try await presenceApproveAttempt(
                nearby, role: role, fledglingSponsorMemberPubkey: fledglingSponsorMemberPubkey)
        } catch {
            guard isStaleChallengeError(error) else {
                Self.presenceLog.error(
                    "Presence approve failed name=\(nearby.pending.displayName, privacy: .private): \(error.localizedDescription, privacy: .public)")
                joinApprovalErrors[nearby.pending.approvalKey] = plainPresenceFailure(error)
                host?.askAgainIfRefused(error)
                return
            }
            Self.presenceLog.info("Presence approve retrying with a fresh challenge")
            do {
                try await presenceApproveAttempt(
                    nearby, role: role, fledglingSponsorMemberPubkey: fledglingSponsorMemberPubkey)
            } catch {
                Self.presenceLog.error(
                    "Presence approve failed after retry name=\(nearby.pending.displayName, privacy: .private): \(error.localizedDescription, privacy: .public)")
                joinApprovalErrors[nearby.pending.approvalKey] = plainPresenceFailure(error)
                host?.askAgainIfRefused(error)
                return
            }
        }
        Self.presenceLog.info(
            "Presence approve succeeded name=\(nearby.pending.displayName, privacy: .private)")
        joinApprovalErrors[nearby.pending.approvalKey] = nil
        // Approval does not consume the invite: another family
        // member may still join with the same showing.
        knownPendingJoiners.removeAll { $0.approvalKey == nearby.pending.approvalKey }
        if pendingJoiner?.approvalKey == nearby.pending.approvalKey { pendingJoiner = nil }
        joinApprovalStatus =
            "\(nearby.pending.displayName) can now open the app on their \(nearby.pending.deviceLabel)."
        await host?.loadUsers()
    }

    /// Plain-words failure of the last Allow attempt for one
    /// nearby joiner, shown on their row; nil when none.
    public func joinApprovalError(for nearby: NearbyJoiner) -> String? {
        joinApprovalErrors[nearby.pending.approvalKey]
    }

    static func joinApprovalMessage(_ error: ApproveJoinError) -> String {
        switch error {
        case .notEnrolled: return "You need to finish joining before you can approve someone else."
        case .codeUnknownOrExpired(let message):
            return FriendlyError.plainServerReason(message) ?? FriendlyError.somethingWentWrong
        case .codeAlreadyUsed: return "They have already joined — nothing left to approve."
        }
    }
}

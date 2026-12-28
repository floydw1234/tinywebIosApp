import Combine
import Foundation
import UIKit

/// What joining needs from the family being joined or founded.
@MainActor
protocol JoiningHost: FeatureHost {
    var configuration: TinyWebClientConfiguration { get }
    var familyStore: FamilyStore { get }
    var isEnrolled: Bool { get }
    var errorMessage: String? { get set }
    func beginLoading()
    func endLoading()
    func currentEnrollmentManager() -> EnrollmentManager
    func enterStoreFatal(_ failure: FamilyStoreOpenException)
    func took(_ newMeta: EnrollmentMeta?)
    func buildSignedClient()
    func newFamilyRecord(
        nodeURL: URL, tempStore: InMemoryEnrollmentStore, kind: FamilyKind?
    ) throws -> FamilyRecord
    var frontDoor: FrontDoorModel { get }
    var phone: PhoneModel? { get }
    func switchFamily(id: String) async
    func refreshAll() async
    func boxAnswered()
    func resetEnrollment()
}

extension AppModel: JoiningHost {}

/// Getting this phone into a family: the scanned code, the name, the
/// wait for a parent, or a link with three words.
@MainActor
public final class JoiningModel: ObservableObject, FeatureModel {
    weak var host: (any JoiningHost)?
    var featureHost: (any FeatureHost)? { host }

    @Published public internal(set) var statusText: String = "Not enrolled yet."
    @Published public var displayNameDraft: String = ""
    @Published public var deviceLabelDraft: String = "iPhone"

    // First-run founder setup
    /// Last `GET /setup/status` answer; nil until fetched (or after
    /// a failed fetch, which falls back to the join flow).
    @Published public private(set) var setupStatus: SetupStatus?

    // First-scan entry (no codes typed anywhere)
    /// Where the code the person just scanned leads, if anywhere.
    @Published public private(set) var entryRoute: EntryRoute?
    /// The code a new box shows, from its QR or typed; empty until then.
    @Published public var setupCodeDraft: String = ""
    /// The box being set up asks for its code, and the QR had none.
    @Published public private(set) var asksForSetupCode = false
    /// Short message for a code that could not be used.
    @Published public private(set) var scanMessage: String?
    /// Message from the last Settings scan (a bad code), shown
    /// on Settings.
    @Published public private(set) var settingsScanMessage: String?

    /// Joiner side: advertises this phone while it waits.
    public let presenceAdvertiser = PresenceAdvertiser()
    private var advertiserCancellables: Set<AnyCancellable> = []
    private var pollTask: Task<Void, Never>?

    /// Joiner side: the parsed link waiting for words.
    @Published public var remoteJoinLink: RemoteInviteLink?
    @Published public var remoteJoinError: String?
    /// The "Join with a link" screen is up, over whatever else is.
    @Published public var showsRemoteJoin = false

    init() {
        presenceAdvertiser.$bluetoothState
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &advertiserCancellables)
        presenceAdvertiser.$isAdvertising
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &advertiserCancellables)
        presenceAdvertiser.$lastError
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &advertiserCancellables)
    }

    deinit { pollTask?.cancel() }

    private var isPending: Bool { host?.meta?.phase == .pending }

    /// The node has no household yet: "Set up a new family" is
    /// the primary action on Join.
    public var isFreshHousehold: Bool { setupStatus?.fresh == true }

    /// Fetches `GET /setup/status` when Join opens while not
    /// enrolled. A failure is surfaced like every other error and
    /// leaves `setupStatus` nil, so Join falls back to the
    /// existing pairing-code flow.
    public func loadSetupStatus() async {
        guard let host, !host.isEnrolled else { return }
        do {
            setupStatus = try await host.currentEnrollmentManager().setupStatus()
        } catch {
            setupStatus = nil
            host.surface(error)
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

    /// Submits the "Set up a new family" form. On success the
    /// identity is already persisted as enrolled (see
    /// `EnrollmentManager.setupFounder`) and setup is complete:
    /// the enrolled state takes over at once and the House opens,
    /// with no further step. On failure (e.g. the 409 for an
    /// already-set-up household) the error is surfaced and Join
    /// returns to the join flow.
    public func submitFounderSetup() async {
        guard let host else { return }
        let name = displayNameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let label = deviceLabelDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { host.errorMessage = "Enter your name."; return }
        host.beginLoading(); defer { host.endLoading() }
        do {
            let outcome = try await host.currentEnrollmentManager().setupFounder(
                displayName: name, deviceLabel: Self.sanitizedDeviceLabel(label)
            )
            host.took(outcome.meta)
            statusText = "Enrolled."
            host.buildSignedClient()
        } catch {
            setupStatus = nil
            host.surface(error)
        }
    }

    /// Founds the box `manager` talks to. One that asks for its setup
    /// code gets what was scanned or typed; with nothing to give it, the
    /// name step asks for it instead of trying.
    private func found(with manager: EnrollmentManager, name: String, label: String) async throws {
        let code = setupCodeDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        // An answer that never came is the founding call's to report.
        let status = try? await manager.setupStatus()
        asksForSetupCode = status?.needs_setup_code == true
        guard !asksForSetupCode || !code.isEmpty else {
            throw TinyWebClientError.node(
                status: 403, message: "Enter the setup code that your family box shows.")
        }
        _ = try await manager.setupFounder(
            displayName: name, deviceLabel: label, setupCode: code.isEmpty ? nil : code)
    }

    // MARK: First-scan entry

    /// Routes one scanned code. A good code is remembered for
    /// the name step; anything else becomes a short message.
    public func handleScannedEntryCode(_ raw: String) {
        scanMessage = nil
        do {
            entryRoute = try EntryCode.parse(raw)
            setupCodeDraft = EntryCode.setupCode(in: raw) ?? ""
            asksForSetupCode = false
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
        setupCodeDraft = ""
        asksForSetupCode = false
        scanMessage = nil
    }

    /// The Settings scan entry: the same live-scanner routing
    /// as the front-door gate (`handleScannedEntryCode`). A good
    /// setup code leads to the name step in Settings and ADDS a
    /// family — existing families are never overwritten.
    public func handleSettingsScannedCode(_ raw: String) {
        settingsScanMessage = nil
        handleScannedEntryCode(raw)
        if let scanMessage {
            settingsScanMessage = scanMessage
        }
    }

    /// The one action on the name step: sets up a new family
    /// (setup code) or begins joining an existing one (parent
    /// invite). Only a name is asked; this phone's label comes
    /// from the phone itself. New keys start on a throwaway
    /// store, then persist as the new family's record before the
    /// box registers anything, so the registered identity is
    /// written straight into the record's own store; a failed
    /// setup removes the staged record, and every failure leaves
    /// all existing families untouched. On success the phone
    /// switches to the new record — enrolled for setup, pending
    /// (waiting for the parent's in-person approval) for an
    /// invite.
    public func submitScannedEntry() async {
        guard let host, let route = entryRoute else { return }
        let name = displayNameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { host.errorMessage = "Enter your name."; return }
        let label = Self.currentDeviceLabel()
        host.beginLoading(); defer { host.endLoading() }
        switch route {
        case .clanSetup(let nodeURL):
            let primaryString = NeighborhoodFoundingURLs.primaryBase(from: nodeURL.absoluteString)
            guard let primaryURL = URL(string: primaryString) else {
                host.errorMessage = "That neighborhood address is not valid."
                return
            }
            let tempStore = InMemoryEnrollmentStore()
            let tempManager = host.currentEnrollmentManager().managerForFamily(
                store: tempStore, nodeURL: primaryURL)
            do {
                _ = try tempManager.createIdentity(
                    displayName: name, deviceLabel: label
                )
                // Persist-first, like the setup branch: the staged
                // record exists before the box registers anything,
                // and founding runs through the saved family's
                // manager, so the registered identity lands
                // straight in the record's own store. Which
                // neighborhoods it is in, its box says once open.
                let record = try host.newFamilyRecord(
                    nodeURL: primaryURL, tempStore: tempStore, kind: nil)
                try host.familyStore.addFamily(record, makeActive: false)
                do {
                    let savedManager = host.currentEnrollmentManager().managerForFamily(
                        store: host.familyStore.store(for: record.id), nodeURL: primaryURL)
                    try await found(with: savedManager, name: name, label: label)
                } catch {
                    // Founding failed: the staged record goes
                    // too, so a failure stores nothing.
                    try? host.familyStore.removeFamily(id: record.id)
                    throw error
                }
                await host.switchFamily(id: record.id)
                if host.familyStore.activeFamilyId == record.id {
                    entryRoute = nil
                }
            } catch {
                host.surface(error)
            }
        case .clanInvite(let nodeURL, let inviteId):
            let primaryString = NeighborhoodFoundingURLs.primaryBase(from: nodeURL.absoluteString)
            guard let primaryURL = URL(string: primaryString) else {
                host.errorMessage = "That neighborhood address is not valid."
                return
            }
            let tempStore = InMemoryEnrollmentStore()
            let tempManager = host.currentEnrollmentManager().managerForFamily(
                store: tempStore, nodeURL: primaryURL)
            do {
                _ = try tempManager.createIdentity(
                    displayName: name, deviceLabel: label
                )
                let record = try host.newFamilyRecord(
                    nodeURL: primaryURL, tempStore: tempStore, kind: nil)
                try host.familyStore.addFamily(record, makeActive: false)
                let savedManager = host.currentEnrollmentManager().managerForFamily(
                    store: host.familyStore.store(for: record.id), nodeURL: primaryURL)
                _ = try await savedManager.begin(inviteId: inviteId)
                await host.switchFamily(id: record.id)
                if host.familyStore.activeFamilyId == record.id {
                    entryRoute = nil
                }
            } catch {
                host.surface(error)
            }
        case .setup(let nodeURL):
            let tempStore = InMemoryEnrollmentStore()
            let tempManager = host.currentEnrollmentManager().managerForFamily(
                store: tempStore, nodeURL: nodeURL)
            do {
                _ = try tempManager.createIdentity(
                    displayName: name, deviceLabel: label
                )
                // Persist the keys-phase family BEFORE `setupFounder`,
                // then found through the saved family's manager —
                // exactly like the invite branch begins through it:
                // the registered identity is written straight into
                // the record's own store (setupFounder generates the
                // registered keys itself, replacing the staged ones),
                // so the record the box registered is the one every
                // client is built from. No second source, no copy.
                let record = try host.newFamilyRecord(
                    nodeURL: nodeURL, tempStore: tempStore, kind: nil)
                try host.familyStore.addFamily(record, makeActive: false)
                do {
                    let savedManager = host.currentEnrollmentManager().managerForFamily(
                        store: host.familyStore.store(for: record.id), nodeURL: nodeURL)
                    try await found(with: savedManager, name: name, label: label)
                } catch {
                    // Founding failed: the staged record goes too, so
                    // a failure stores nothing — the throwaway
                    // property the temp-store flow used to give. The
                    // original error surfaces, not the cleanup's.
                    try? host.familyStore.removeFamily(id: record.id)
                    throw error
                }
                await host.switchFamily(id: record.id)
                // Clear the route only once the switch actually
                // landed, so a failed switch can be retried from
                // the same scan instead of re-scanning.
                if host.familyStore.activeFamilyId == record.id {
                    entryRoute = nil
                }
            } catch {
                host.surface(error)
            }
        case .invite(let nodeURL, let inviteId):
            let tempStore = InMemoryEnrollmentStore()
            let tempManager = host.currentEnrollmentManager().managerForFamily(
                store: tempStore, nodeURL: nodeURL)
            do {
                _ = try tempManager.createIdentity(
                    displayName: name, deviceLabel: label
                )
                // Persist the keys-only family BEFORE `begin`, then
                // begin through the saved family's manager: the
                // pending enrollment the box creates is owned by
                // keys in durable storage, so a save failure after
                // `begin` cannot orphan it with keys nobody holds.
                let record = try host.newFamilyRecord(
                    nodeURL: nodeURL, tempStore: tempStore, kind: nil)
                try host.familyStore.addFamily(record, makeActive: false)
                let savedManager = host.currentEnrollmentManager().managerForFamily(
                    store: host.familyStore.store(for: record.id), nodeURL: nodeURL)
                _ = try await savedManager.begin(inviteId: inviteId)
                await host.switchFamily(id: record.id)
                if host.familyStore.activeFamilyId == record.id {
                    entryRoute = nil
                }
            } catch {
                host.surface(error)
            }
        }
    }

    public func createIdentityAndBegin(inviteId: String? = nil) async {
        guard let host else { return }
        let name = displayNameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let label = deviceLabelDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { host.errorMessage = "Enter your name."; return }
        host.beginLoading(); defer { host.endLoading() }
        do {
            let manager = host.currentEnrollmentManager()
            _ = try manager.createIdentity(
                displayName: name, deviceLabel: Self.sanitizedDeviceLabel(label)
            )
            _ = try await manager.begin(inviteId: inviteId)
            host.took(try manager.meta())
            statusText = "Waiting for approval…"
            startPolling()
        } catch { host.surface(error) }
    }

    /// Cancellable polling via EnrollmentManager.pollUntilApproved.
    public func startPolling() {
        // Unconfigured: polling an unnamed box is refused
        // visibly, never spun against an invented host.
        guard host?.configuration.baseURL != nil else {
            host?.errorMessage = TinyWebClientConfiguration.missingBaseURLMessage
            return
        }
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            guard let self, let host = self.host else { return }
            let manager = host.currentEnrollmentManager()
            manager.client.onAnswer = { [weak host] in
                Task { @MainActor in host?.boxAnswered() }
            }
            do {
                let result = try await manager.pollUntilApproved(
                    intervalSeconds: 2, timeoutSeconds: 600
                )
                if Task.isCancelled { return }
                await self.handleEnrollmentCheck(result, fromPolling: true)
            } catch is CancellationError {
                // Cancelled on reset/new begin: nothing to surface.
            } catch let failure as FamilyStoreOpenException {
                if !Task.isCancelled { host.enterStoreFatal(failure) }
            } catch where FriendlyError.boxIsAway(error) {
                // The waiting screen promises to check by itself: it does
                // so again until the box is back.
                host.couldNotLoad(error, "Joining", again: nil)
                try? await Task.sleep(for: .seconds(2))
                if !Task.isCancelled, self.isPending { self.startPolling() }
            } catch {
                if !Task.isCancelled { host.surface(error) }
            }
        }
    }

    public func cancelPolling() { pollTask?.cancel(); pollTask = nil }

    public func checkNow() async {
        guard let host else { return }
        do {
            let result = try await host.currentEnrollmentManager().check()
            await handleEnrollmentCheck(result)
        } catch { host.surface(error) }
    }

    /// True when the pending join request can no longer be
    /// approved: its pairing-code expiry has passed, or the
    /// internal pairing code the polling uses is gone. The
    /// waiting screen turns its primary action into Start over
    /// in this state, so an expired request — including one
    /// restored on relaunch, before any re-check runs — never
    /// leaves Check now as the only action.
    public var isPendingExpired: Bool {
        guard isPending else { return false }
        guard let code = featureHost?.meta?.code, !code.isEmpty else { return true }
        guard let expiresAt = featureHost?.meta?.expiresAt else { return false }
        return expiresAt <= UInt64(Date().timeIntervalSince1970)
    }

    /// Abandons the pending join request: stops waiting (polling
    /// and the joiner presence advertiser), clears the pending
    /// enrollment from the store, and returns to the entry (scan)
    /// screen. Reuses the existing reset machinery, scoped by the
    /// `isPending` guard so an enrolled family is never touched.
    /// Safe to call when not pending (a no-op then).
    public func abandonPendingJoin() {
        guard let host, isPending else { return }
        cancelPolling()
        stopJoinerPresence()
        host.resetEnrollment()
    }

    private func handleEnrollmentCheck(
        _ result: EnrollmentCheck, fromPolling: Bool = false
    ) async {
        guard let host else { return }
        do { host.took(try host.currentEnrollmentManager().meta()) } catch { host.surface(error) }
        switch result {
        case .approved(let parentsReadChats):
            cancelPolling()
            stopJoinerPresence()
            statusText = "Enrolled."
            if parentsReadChats { host.phone?.tellsParentsReadChats = true }
            host.buildSignedClient()
            await host.refreshAll()
        case .pending(let expiresAt):
            statusText = "Waiting for approval… (expires \(AppModel.formatTime(expiresAt)))"
            // `pollUntilApproved` gives up after its timeout and
            // reports `.pending`; the waiting screen promises
            // automatic checks, so a polling caller restarts
            // instead of silently stopping. A manual Check now
            // does not spin up a new polling task.
            if fromPolling, isPending {
                startPolling()
            }
        case .expired:
            statusText = "Pairing code expired — begin again."
        case .unknown:
            statusText = "Pairing code not recognised — begin again."
        }
    }

    /// Joiner side: advertise while the waiting screen is open.
    public func startJoinerPresence() {
        guard let host else { return }
        do {
            let identityToken = try host.currentEnrollmentManager().presenceIdentityToken()
            let displayName = try host.currentEnrollmentManager().presenceDisplayName()
            let manager = host.currentEnrollmentManager()
            presenceAdvertiser.start(
                displayName: displayName, identityToken: identityToken
            ) { nonce, parentDevicePubkey in
                try manager.signPresenceProof(
                    nonce: nonce, parentDevicePubkey: parentDevicePubkey)
            }
        } catch { host.surface(error) }
    }

    /// Joiner side: stop advertising (approved, or the waiting
    /// screen went away).
    public func stopJoinerPresence() {
        presenceAdvertiser.stop()
    }

    // MARK: Joining with a link and three words

    /// A tapped link opens the join screen, filled in. Nothing goes
    /// to any box until the person taps Join.
    public func handleRemoteInviteURL(_ url: URL) {
        handleRemoteInviteText(url.absoluteString)
        showsRemoteJoin = true
    }

    public func handleRemoteInviteText(_ raw: String) {
        remoteJoinError = nil
        do {
            remoteJoinLink = try RemoteInviteLinkCodec.parse(raw)
        } catch {
            remoteJoinLink = nil
            remoteJoinError = "That link is not a complete invite link. Paste the whole link and try again."
        }
    }

    public func clearRemoteJoin() {
        remoteJoinLink = nil
        remoteJoinError = nil
    }

    /// The link names a box this phone is already in a family on, so
    /// joining makes a second person there.
    public var isAlreadyOnInvitingBox: Bool {
        guard let base = remoteJoinLink?.nodeBase, let host else { return false }
        return host.familyStore.families.contains { $0.isEnrolled && $0.nodeURLString == base }
    }

    public func submitRemoteRedeem(words: [String], displayName: String) async {
        guard let host, let link = remoteJoinLink else { return }
        let name = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { remoteJoinError = "Enter your name."; return }
        let typed = RemoteInviteWords.split(words.joined(separator: " "))
        guard typed.count == 3 else {
            remoteJoinError = "Enter all three words."
            return
        }
        guard let nodeBase = link.nodeBase, let nodeURL = URL(string: nodeBase),
              nodeURL.scheme == "http" || nodeURL.scheme == "https" else {
            remoteJoinError = "That link does not say where the family box is. Paste the whole link and try again."
            return
        }
        host.beginLoading(); defer { host.endLoading() }
        remoteJoinError = nil
        let label = Self.currentDeviceLabel()
        let tempStore = InMemoryEnrollmentStore()
        let tempManager = host.currentEnrollmentManager().managerForFamily(store: tempStore, nodeURL: nodeURL)
        do {
            let wordKey = try RemoteInviteCrypto.wordKey(inviteIdHex: link.inviteId, words: typed)
            _ = try tempManager.createIdentity(displayName: name, deviceLabel: label)
            let cert = try tempManager.buildDeviceCertificate()
            guard let meta = try tempStore.loadMeta() else { throw EnrollmentError.noIdentity }
            let result = try await tempManager.client.remoteRedeem(
                inviteId: link.inviteId, wordKeyHex: wordKey.twHex,
                memberPubkey: meta.memberPubkey, devicePubkey: meta.devicePubkey,
                displayName: name, deviceCertHex: cert.encoded().twHex)
            try tempManager.markEnrolledAfterRemoteRedeem()
            var record = try host.newFamilyRecord(nodeURL: nodeURL, tempStore: tempStore, kind: nil)
            record.myMembershipKind = result.membership_kind
            try host.familyStore.addFamily(record, makeActive: false)
            // The invite is used up, whatever happens next.
            clearRemoteJoin()
            showsRemoteJoin = false
            await host.switchFamily(id: record.id)
            if result.parents_read_chats == true { host.phone?.tellsParentsReadChats = true }
            if host.familyStore.activeFamilyId == record.id {
                displayNameDraft = ""
            }
        } catch {
            remoteJoinError = RemoteInvitesModel.joinRefusal(for: error)
        }
    }
}

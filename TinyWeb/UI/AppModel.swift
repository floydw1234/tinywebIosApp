import AVFoundation
import Combine
import Foundation
import os
import UIKit

/// Which top-level shell the app shows. Joining is a gate,
/// not a tab: before enrollment the gate fills the screen,
/// while pending it shows the waiting screen, and only an
/// enrolled phone sees the tab bar.
public enum AppShellRoute: Equatable {
    case startGate
    case pendingGate
    case house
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

    public var id: String { pending.approvalKey }
    public var band: RSSIBand { RSSIBand(rssi: rssi) }

    public init(pending: PendingJoiner, peripheralId: UUID, displayName: String, rssi: Int) {
        self.pending = pending
        self.peripheralId = peripheralId
        self.displayName = displayName
        self.rssi = rssi
    }
}

/// One `refreshStep` attempt's reported failure: the underlying
/// error (for retry classification) plus, when the failure came
/// through the shared banner channel, the plain-words message
/// `refreshStep` moves into `loaderErrors`. Written and read on
/// the main actor, scoped to one step's task via
/// `RefreshStepContext`, so concurrent steps never see each
/// other's failures.
final class RefreshStepCapture: @unchecked Sendable {
    var error: Error?
    var message: String?
}

/// Task-scoped hand-off from a loader to its enclosing
/// `refreshStep`: loaders record the error they just surfaced so
/// the step can classify it for retry, without changing how the
/// failure is shown. Inert outside a refresh step.
enum RefreshStepContext {
    @TaskLocal static var capture: RefreshStepCapture?

    static func record(error: Error, message: String?) {
        guard let capture, capture.error == nil else { return }
        capture.error = error
        capture.message = message
    }
}

/// App-wide state and flows for the plugin shell. All thrown
/// errors land in `errorMessage`; warnings in `warningMessage`.
/// Nothing is swallowed silently.
@MainActor
public final class AppModel: ObservableObject {
    /// This family's enrollment manager. Read it through
    /// `currentEnrollmentManager()` / `activeIdentity()`, which move
    /// it onto the family's own record once that record exists.
    @Published public private(set) var enrollmentManager: EnrollmentManager
    /// This family's group sessions, over its own state file.
    @Published public private(set) var groupSessions: GroupSessionManager
    /// Every family on this phone, plus which one is on screen.
    public let familyStore: FamilyStore
    /// Where this phone talks. Starts from the build settings and
    /// follows any code the person scans; `baseURL == nil` while
    /// neither names a box (unconfigured — wire/push refuse).
    public private(set) var configuration: TinyWebClientConfiguration
    /// Signed client, built once enrollment is approved/loaded.
    @Published public private(set) var signedClient: TinyWebClient? {
        didSet {
            signedClient?.onAnswer = { [weak self] in
                Task { @MainActor in self?.boxAnswered() }
            }
        }
    }

    // Scope. One model is ONE family's for its whole life, and talks
    // to one dataset: the family's primary one, or (a model made by
    // `neighborhoodModel(...)`) one neighborhood's. Client, loaded
    // data, errors and refresh all live on the model, so nothing is
    // swapped when the person switches family or opens a room, and a
    // late answer can only land in the context that asked for it.
    /// The family this model belongs to. Nil only on the start
    /// gate's model, until the first family is founded or joined.
    public private(set) var familyId: String?
    /// The phone above the families: it decides which is on screen
    /// and owns push, CallKit and GPS.
    weak var phone: PhoneModel?
    /// The neighborhood this model is fixed to; nil on the family's.
    public let neighborhood: NeighborhoodMembership?
    /// The family model that owns this neighborhood model. It alone
    /// writes the family record and the navigation path.
    private weak var home: AppModel?
    /// This family's neighborhood models by hood base URL.
    private var neighborhoodModels: [String: AppModel] = [:]

    // Enrollment
    @Published public private(set) var meta: EnrollmentMeta? {
        // Its neighborhoods are this same person. The first screen draws
        // them before launch has read who that is.
        didSet { neighborhoodModels.values.forEach { $0.meta = meta } }
    }

    // Family configuration
    @Published public private(set) var familyConfig: FamilyConfig = .unrestricted
    @Published public private(set) var configWarning: String?

    // Family-store fatal gate (shim-familystore-fatal-visible)
    /// Non-nil when the persisted family store could not be opened:
    /// `AppShell` blocks on this full-screen and nothing proceeds on
    /// an assumed-empty store — no signed client, no poller, no push
    /// registration, no location publish, no store write. Cleared
    /// only by a successful `retryStoreOpen()` or the explicit erase
    /// in `resetEnrollment()`.
    @Published public private(set) var storeFatalMessage: String?

    // Box sync (Utility Room)
    @Published public private(set) var syncStatus: SyncStatus?
    @Published public private(set) var syncStatusError: String?

    // Each feature keeps its own state; its changes pass through here.
    public let choreChart = ChoresModel()
    public let calendar = CalendarModel()
    public let intercom = IntercomModel()
    public let tv = TVModel()
    public let photoWall = PhotoWallModel()
    public let location: LocationModel
    public let deviceList = DevicesModel()
    public let backup = BackupModel()
    public let webSignin = WebSigninModel()
    public let boxAddress = BoxAddressModel()
    public let people = PeopleModel()
    public let remoteInvites = RemoteInvitesModel()
    public let lettingIn: LettingInModel
    public let joining = JoiningModel()
    public let messages = MessagesModel()
    public let calls = CallsModel()
    public let groupCalls = GroupCallsModel()
    public let lobby = LobbyModel()
    public let missedCalls = MissedCallsModel()
    public let frontDoor = FrontDoorModel()
    /// The neighborhood this model is for; nil on a family's, which
    /// has no neighborhood's state of its own.
    public let hood: NeighborhoodModel?
    let wakes = WakesModel()
    private var featureCancellables = Set<AnyCancellable>()

    // What this phone's person may do, as the box last said (people,
    // chores, knocks, member families, letting people in and
    // monitoring carry their own). Nothing until it has; never saved
    // on the phone.
    @Published public private(set) var houseCan = Capabilities.nothing
    private var permissionsTask: Task<Void, Never>?
    // Data (in-memory only, modest server limits)
    @Published public private(set) var users: [NodeUser] = []
    @Published public private(set) var isLoading: Bool = false
    /// Number of top-level operations currently running; the
    /// honest backing for `isLoading` under overlap (the first
    /// operation to finish must not clear the spinner for others
    /// still running).
    private var loadingCount: Int = 0
    /// Per-loader failures from the last `refreshAll`, keyed by
    /// loader name, so one loader's failure is never overwritten
    /// by (or mistaken for) another's.
    @Published public private(set) var loaderErrors: [String: String] = [:]

    /// Plain-language kind label per failed loader from the last
    /// `refreshAll` (e.g. "connection problem"), keyed by loader
    /// name, carried into the banner line for that step. Absent
    /// when no kind could be determined for the recorded error.
    @Published public private(set) var loaderErrorKinds: [String: String] = [:]

    /// Final recorded error per failed refresh step from the
    /// last `refreshAll`, keyed by step name. Drives the banner
    /// kind label and the post-pass re-run; loaders that record
    /// an error with a nil banner message still appear here.
    private var refreshStepErrors: [String: Error] = [:]

    func beginLoading() {
        loadingCount += 1
        isLoading = true
    }

    func endLoading() {
        loadingCount = max(0, loadingCount - 1)
        isLoading = loadingCount > 0
    }

    /// Backoff between `refreshStep` attempts (after the initial
    /// attempt): up to 4 retries, tens of seconds of horizon.
    static let refreshRetryBackoffs: [TimeInterval] = [2, 4, 8, 16]

    /// How `refreshStep` waits between attempts. Injectable so
    /// tests do not sleep real seconds.
    var refreshStepSleep: (TimeInterval) async -> Void = { seconds in
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    /// The in-flight `refreshAll`, if any: a second call while one
    /// is running awaits it instead of starting a competing chain.
    private var inFlightRefresh: Task<Void, Never>?
    private var newsRefresh: Task<Void, Never>?
    private var newsArrived = false
    /// People and groups looked up because of a message from them.
    private var roomsAskedFor: Set<String> = []

    /// Certificate/pin refusal, however it surfaces. Checked
    /// before any retryable classification: `Client.transportError`
    /// maps a pin rejection to `TinyWebClientError.transport` with
    /// the mismatch wording BEFORE preserving a retryable
    /// `URLError` code, so this check must run first everywhere.
    static func isCertificateOrPinError(_ error: Error) -> Bool {
        if TlsPinning.isCertSpecificError(error) { return true }
        if let clientError = error as? TinyWebClientError {
            switch clientError {
            case .transport(let detail), .transportURLError(let detail, _):
                let trimmed = detail.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed == TlsPinning.mismatchPlainMessage
                    || trimmed == TlsPinning.unparsableCertificateMessage
            default:
                return false
            }
        }
        return false
    }

    /// Whether one failed `refreshStep` attempt may be retried.
    /// Every step keeps the transport set (`TransportRetry`);
    /// idempotent (read-only GET) steps additionally retry HTTP
    /// 502/503/504 and body-decode failures, unwrapped from
    /// `TinyWebClientError` the same way transport unwraps
    /// `transportURLError` (`status` covers both `.node` and
    /// `.http`; `.decoding` is the decode case). Certificate/pin
    /// errors are never retryable, for any step.
    static func isRefreshRetryable(_ error: Error, idempotent: Bool) -> Bool {
        if isCertificateOrPinError(error) { return false }
        if TransportRetry.isRetryable(error) { return true }
        guard idempotent else { return false }
        if let clientError = error as? TinyWebClientError {
            if let status = clientError.status {
                return status == 502 || status == 503 || status == 504
            }
            if case .decoding = clientError { return true }
            return false
        }
        if error is DecodingError { return true }
        return false
    }

    /// Short plain-language kind label for the banner, or nil
    /// when no kind can be determined (the banner then falls
    /// back to the step name alone). No raw error text, URLs or
    /// numeric codes: the status is classified, never shown.
    static func refreshErrorKindLabel(for error: Error?) -> String? {
        guard let error else { return nil }
        if isCertificateOrPinError(error) { return "security check failed" }
        if let clientError = error as? TinyWebClientError {
            if let status = clientError.status {
                if status == 502 || status == 503 || status == 504 {
                    return "server busy"
                }
                if status == 404 { return "not found" }
                return "server error"
            }
            switch clientError {
            case .decoding:
                return "garbled reply"
            case .transport, .transportURLError:
                return "connection problem"
            case .node, .http, .missingIdentity, .invalidBaseURL, .missingBaseURL:
                return nil
            }
        }
        if error is DecodingError { return "garbled reply" }
        if error is URLError { return "connection problem" }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain { return "connection problem" }
        return nil
    }

    private func recordRefreshStepFailure(name: String, error: Error, message: String?) {
        refreshStepErrors[name] = error
        if let message {
            loaderErrors[name] = message
        }
        if let kind = Self.refreshErrorKindLabel(for: error) {
            loaderErrorKinds[name] = kind
        } else {
            loaderErrorKinds[name] = nil
        }
    }

    private func clearRefreshStepFailure(name: String) {
        refreshStepErrors[name] = nil
        loaderErrors[name] = nil
        loaderErrorKinds[name] = nil
    }

    /// Runs one `refreshAll` step with retry: the step is re-run
    /// up to 4 times (2/4/8/16 s backoff) only when it failed
    /// with a retryable error (see `isRefreshRetryable`). The
    /// `idempotent` flag lives at each call site and defaults to
    /// NOT extended: only steps explicitly tagged idempotent
    /// (read-only GETs) get the extended HTTP 502/503/504 +
    /// decode retry set on top of transport; write steps keep
    /// transport-only behavior exactly. The step reports its
    /// failure through `RefreshStepContext` (loaders keep setting
    /// the shared banner / their own error fields as before); a
    /// failure that came through the banner channel is moved into
    /// `loaderErrors` under the step's own name, exactly as the
    /// serial version did.
    @discardableResult
    func refreshStep(
        _ name: String, idempotent: Bool = false, _ step: () async -> Void
    ) async -> Error? {
        for attempt in 0...Self.refreshRetryBackoffs.count {
            let capture = RefreshStepCapture()
            await RefreshStepContext.$capture.withValue(capture) {
                await step()
            }
            guard let error = capture.error else {
                clearRefreshStepFailure(name: name)
                return nil
            }
            answersAtFirstFailure = answersAtFirstFailure ?? boxAnswers
            if attempt == Self.refreshRetryBackoffs.count
                || !Self.isRefreshRetryable(error, idempotent: idempotent) {
                recordRefreshStepFailure(name: name, error: error, message: capture.message)
                return error
            }
            await refreshStepSleep(Self.refreshRetryBackoffs[attempt])
        }
        return nil
    }

    /// One single attempt of a step, with no retry: the post-pass
    /// re-run. Success clears the recorded failure; failure
    /// replaces it with the final attempt's error (and kind).
    @discardableResult
    private func refreshStepOnce(_ name: String, _ step: () async -> Void) async -> Error? {
        let capture = RefreshStepCapture()
        await RefreshStepContext.$capture.withValue(capture) {
            await step()
        }
        guard let error = capture.error else {
            clearRefreshStepFailure(name: name)
            return nil
        }
        recordRefreshStepFailure(name: name, error: error, message: capture.message)
        return error
    }

    // Presentation
    @Published public var errorMessage: String?
    @Published public var warningMessage: String?
    /// The box can't be reached. Goes by itself when it answers; all of
    /// this is `BoxAway.swift`'s.
    @Published public internal(set) var boxAway: String?
    /// Reads that failed in a row, and answers so far.
    var boxMisses = 0
    var boxAnswers = 0
    /// What is missing on the screen, read again when the box answers.
    var readWhenBoxAnswers: [String: @MainActor () async -> Void] = [:]
    /// How often the box had answered when a step of this `refreshAll`
    /// first failed.
    private var answersAtFirstFailure: Int?
    /// What the last `refreshAll` said was missing.
    private var refreshSummary: String?
    @Published public var selectedFeatureId: String = FeatureRegistry.peopleId

    // Where the person is (`Home.swift`). A neighborhood's screens open
    // in its family's tabs, so only the family's model uses these.
    @Published public internal(set) var tab: AppTab = .chats
    @Published public var paths: [AppTab: [HouseDestination]] = [:]

    /// Last-entered bookkeeping for room badges (per family, on
    /// this phone). Injectable for tests.
    public let houseBadgeStore: HouseBadgeStore
    /// Badge counts by room, recomputed from loaded data; a room
    /// absent here (or at zero) shows no badge.
    @Published public private(set) var houseBadges: [HouseRoomID: Int] = [:]
    /// Recent messages (direct + group), for what is new in each chat
    /// and its newest line.
    @Published public private(set) var houseRecentMessages: [Message] = []
    /// The newest message of each chat, for the list of chats.
    @Published public private(set) var chatLines: [HouseRoomID: ChatLine] = [:]
    /// How many of the family's neighborhoods wait for this person.
    @Published public private(set) var neighborhoodsWaiting = 0

    public let locationSharingStore: LocationSharingStore
    /// The phone's one GPS. `PhoneModel` runs it for every family
    /// that is shared with; this model reads only its permission.
    public let locationPublisher: LocationPublisher
    private var locationCancellables: Set<AnyCancellable> = []

    /// Stamps every timestamp-versioned submission from this
    /// device (progress, TV state, seats, chat) with a strictly
    /// increasing stamp (see MonotonicStamper).
    private var monotonicStamper = MonotonicStamper()

    private static let permissionsLog = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "TinyWeb", category: "Permissions")
    private static let groupLog = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "TinyWeb", category: "Groups")
    private static let storeLog = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "TinyWeb", category: "FamilyStore")

    // What every kind of call shares (see `CallPlumbing`).
    /// The phone's PushKit + CallKit, shared by its families;
    /// `PhoneModel` wires its hooks.
    public let voIPPushManager: VoIPPushManager
    /// Test seam (nil in production): avoids the system permission
    /// prompt.
    var mediaPermissionRequester: ((AVMediaType) async -> Bool)?
    /// TURN credentials cached per family (`FamilyStateManifest`
    /// owns the map): one family's relay servers can never be
    /// served to another family's call setup.
    public let turnCaches = FamilyStateManifest.TurnCaches()
    private var householdDeviceCache: [String: [String]] = [:]
    @Published public private(set) var householdMembers: [HouseholdMember] = []

    public let announcementDismissStore: AnnouncementDismissStore

    /// The unsuffixed group-session file. No family is bound to it:
    /// it names the per-family files (`groupStateFile(for:)`), and
    /// what earlier builds left in it is adopted into those.
    private let groupStateBaseFile: URL

    public init(
        enrollmentManager: EnrollmentManager,
        groupSessions: GroupSessionManager,
        configuration: TinyWebClientConfiguration,
        familyStore: FamilyStore? = nil,
        houseBadgeStore: HouseBadgeStore = HouseBadgeStore(),
        announcementDismissStore: AnnouncementDismissStore = AnnouncementDismissStore(),
        locationSharingStore: LocationSharingStore = LocationSharingStore(),
        parentInviteDefaults: UserDefaults = .standard,
        parentInviteNow: @escaping () -> Date = { Date() },
        presenceExchangeHandler: LettingInModel.PresenceExchangeHandler? = nil,
        voIPPushManager: VoIPPushManager? = nil,
        locationPublisher: LocationPublisher? = nil,
        groupStateBaseFile: URL? = nil,
        familyId: String? = nil,
        neighborhood: NeighborhoodMembership? = nil
    ) {
        self.neighborhood = neighborhood
        if let neighborhood { hood = NeighborhoodModel(neighborhood) } else { hood = nil }
        self.voIPPushManager = voIPPushManager ?? VoIPPushManager()
        self.enrollmentManager = enrollmentManager
        self.groupSessions = groupSessions
        self.configuration = configuration
        self.houseBadgeStore = houseBadgeStore
        self.announcementDismissStore = announcementDismissStore
        self.locationSharingStore = locationSharingStore
        lettingIn = LettingInModel(
            defaults: parentInviteDefaults, now: parentInviteNow, exchange: presenceExchangeHandler)
        self.locationPublisher = locationPublisher ?? LocationPublisher()
        self.groupStateBaseFile = groupStateBaseFile ?? groupSessions.stateFileURL
        let resolvedStore: FamilyStore
        if let familyStore {
            resolvedStore = familyStore
        } else {
            let created = FamilyStore.inMemory(
                legacyStore: enrollmentManager.store)
            // Migration names the legacy box from the build seed —
            // only when a build URL exists; never an invented host.
            if let baseURL = configuration.baseURL {
                do {
                    _ = try created.migrateIfNeeded(
                        defaultNodeURL: baseURL)
                } catch let failure as FamilyStoreOpenException {
                    created.enterFailedOpen(failure)
                } catch {
                    // A persist failure while migrating is not an open
                    // failure: `bootstrap()` re-attempts the migration
                    // (the store only marks it done after a successful
                    // persist) and surfaces the error there.
                }
            }
            resolvedStore = created
        }
        self.familyStore = resolvedStore
        let ownFamilyId = familyId ?? resolvedStore.activeFamilyId
        self.familyId = ownFamilyId
        self.location = LocationModel(
            store: locationSharingStore, publisher: self.locationPublisher, familyId: ownFamilyId)
        if let failure = resolvedStore.openFailure {
            storeFatalMessage = failure.errorDescription
                ?? FamilyStoreOpenException.blockingMessage
        }
        self.locationPublisher.$authorizationStatus
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &locationCancellables)
        self.locationPublisher.$isPublishing
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &locationCancellables)
        gameRoom.host = self
        blockBuilder.featureHost = self
        choreChart.featureHost = self
        calendar.featureHost = self
        intercom.featureHost = self
        tv.host = self
        photoWall.host = self
        location.host = self
        deviceList.host = self
        backup.host = self
        webSignin.host = self
        boxAddress.host = self
        people.host = self
        remoteInvites.host = self
        lettingIn.host = self
        joining.host = self
        messages.host = self
        calls.host = self
        groupCalls.host = self
        lobby.host = self
        missedCalls.host = self
        wakes.host = self
        frontDoor.host = self
        hood?.host = self
        Publishers.MergeMany(
            gameRoom.objectWillChange, blockBuilder.objectWillChange, choreChart.objectWillChange,
            calendar.objectWillChange, intercom.objectWillChange,
            tv.objectWillChange, photoWall.objectWillChange,
            location.objectWillChange, deviceList.objectWillChange,
            backup.objectWillChange, people.objectWillChange,
            remoteInvites.objectWillChange, lettingIn.objectWillChange,
            joining.objectWillChange, messages.objectWillChange,
            calls.objectWillChange, groupCalls.objectWillChange,
            lobby.objectWillChange, missedCalls.objectWillChange,
            frontDoor.objectWillChange, webSignin.objectWillChange,
            boxAddress.objectWillChange)
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &featureCancellables)
        hood?.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &featureCancellables)
        // A neighborhood model shares its family's sessions, and
        // letting people in is the family model's job.
        if neighborhood == nil {
            if self.groupSessions.stateFileURL == self.groupStateBaseFile,
               let record = activeFamily {
                self.groupSessions = boundGroupSessions(for: record, manager: enrollmentManager)
            }
            lettingIn.restorePersistedParentInvite()
        }
    }

    // MARK: Family models

    /// The model for another family on this phone, made by
    /// `PhoneModel` from any model already there: its own manager,
    /// keys, box and group sessions, and the phone's shared stores
    /// and services. Enrolled, it is connected (and registered for
    /// wakes) at once; nothing loads until it is on screen.
    convenience init(family record: FamilyRecord, alongside other: AppModel) {
        let manager = other.enrollmentManager.managerForFamily(
            store: other.familyStore.store(for: record.id), nodeURL: record.nodeURL)
        self.init(
            enrollmentManager: manager,
            groupSessions: GroupSessionManager(
                identityProvider: { try manager.identity() },
                stateFileURL: other.groupStateFile(for: record.id)),
            configuration: TinyWebClientConfiguration(
                baseURL: record.nodeURL, apiKey: other.configuration.apiKey,
                tlsCertSha256: record.meta.tlsCertSha256),
            phoneOf: other,
            familyId: record.id)
        meta = record.meta
        if record.meta.phase == .enrolled { buildSignedClient() }
    }

    /// The start gate's model once no family is left on this phone.
    convenience init(gateAfter last: AppModel) {
        let manager = last.enrollmentManager
        self.init(
            enrollmentManager: manager,
            groupSessions: GroupSessionManager(
                identityProvider: { try manager.identity() },
                stateFileURL: last.groupStateBaseFile),
            configuration: last.configuration,
            phoneOf: last,
            familyId: nil)
    }

    private convenience init(
        enrollmentManager: EnrollmentManager, groupSessions: GroupSessionManager,
        configuration: TinyWebClientConfiguration, phoneOf other: AppModel, familyId: String?
    ) {
        self.init(
            enrollmentManager: enrollmentManager,
            groupSessions: groupSessions,
            configuration: configuration,
            familyStore: other.familyStore,
            houseBadgeStore: other.houseBadgeStore,
            announcementDismissStore: other.announcementDismissStore,
            locationSharingStore: other.locationSharingStore,
            parentInviteDefaults: other.lettingIn.parentInviteDefaults,
            parentInviteNow: other.lettingIn.parentInviteNow,
            presenceExchangeHandler: other.lettingIn.presenceExchangeHandler,
            voIPPushManager: other.voIPPushManager,
            locationPublisher: other.locationPublisher,
            groupStateBaseFile: other.groupStateBaseFile,
            familyId: familyId)
        phone = other.phone
        refreshStepSleep = other.refreshStepSleep
        calls.callEngineFactory = other.calls.callEngineFactory
        mediaPermissionRequester = other.mediaPermissionRequester
    }

    /// True for the family the person is looking at; call and game
    /// polling run for that one.
    var isOnScreen: Bool { phone.map { $0.model === self } ?? true }

    /// This family comes on screen, with whatever it had loaded.
    func enterScreen() {
        switch activeFamily?.meta.phase {
        case .enrolled:
            joining.statusText = "Enrolled."
            if signedClient == nil { buildSignedClient() } else { calls.startCallPolling() }
        case .pending:
            joining.statusText = "Waiting for a parent to let you in…"
        case .keys:
            joining.statusText = "Keys created — begin enrollment to get a pairing code."
        case nil:
            joining.statusText = "Not enrolled yet."
        }
    }

    /// The loading that follows `enterScreen()`.
    func reload() async {
        switch activeFamily?.meta.phase {
        case .enrolled: await refreshAll()
        case .pending: joining.startPolling()
        case .keys, nil: break
        }
    }

    /// This family goes off screen: everything that runs stops, and
    /// the next visit starts at the first tab. What it has loaded stays.
    func leaveScreen() {
        stopEngines()
        tab = .chats
        paths = [:]
        messages.closeThreads(); gameRoom.openGameIdHex = ""
        // Shown once and never kept past the screen that made them.
        remoteInvites.hideRemoteInviteWords()
        backup.forgetPendingFile()
    }

    /// This family is no longer on this phone (or the store can't be
    /// read): nothing may be sent for it again.
    func retire() {
        stopEngines()
        neighborhoodModels.values.forEach { $0.retire() }
        neighborhoodModels = [:]
        signedClient = nil
        meta = nil
    }

    private func stopEngines() {
        joining.cancelPolling()
        calls.stopCallPolling()
        gameRoom.stopGamePolling()
        joining.stopJoinerPresence()
        lettingIn.stopNearbyPresenceScan()
        lettingIn.stopParentInvite()
        calls.familyLeft()
        groupCalls.teardownGroupCallLocally()
        lobby.familyLeft()
        missedCalls.voiceNotePlayer.stop()
        tv.cancelTVStandbyAutoOff()
    }

    /// Graceful goodbyes while this family is still on screen: lobby
    /// leave, group-call leave and the 1:1 end signal. Each is a
    /// no-op when its engine is idle.
    func leaveLiveEngines() async {
        if lobby.isInGameRoomLobby {
            await lobby.leaveGameRoomLobby()
        }
        if groupCalls.isInGroupCall {
            await groupCalls.leaveGroupCall()
        }
        await calls.tellPeerItEnded()
    }

    var isInAnyCall: Bool { calls.callPhase.isActive || groupCalls.isInGroupCall }

    /// The phone takes one call at a time, whichever family has it.
    var isBusyWithACall: Bool { isInAnyCall || phone?.hasCall(outside: self) == true }

    func callPhaseChanged() { phone?.callPhaseChanged(in: self) }

    /// The family switcher and Settings act on the phone's list of
    /// families, which `PhoneModel` owns.
    public func switchFamily(id: String) async { await phone?.switchFamily(id: id) }
    public func forgetFamily(id: String) async { await phone?.forgetFamily(id: id) }
    func hasNews(familyId: String) -> Bool { phone?.hasNews(familyId: familyId) ?? false }

    // MARK: Neighborhood models

    /// The model for one of this family's neighborhoods, made on
    /// first use. It signs with the same identity and shares the
    /// family's group-key sessions (one writer for that state file),
    /// and starts none of the phone-wide services (push, calls,
    /// location): those start from the family model only. Rebuilt
    /// when the family's manager or the membership row changed.
    public func neighborhoodModel(hoodBaseURLString: String) -> AppModel? {
        guard neighborhood == nil, let familyId = activeFamilyId,
              let membership = neighborhoodMembership(hoodBaseURLString: hoodBaseURLString),
              let hoodURL = URL(string: hoodBaseURLString) else { return nil }
        let manager = currentEnrollmentManager()
        if let existing = neighborhoodModels[hoodBaseURLString],
           existing.enrollmentManager === manager, existing.neighborhood == membership {
            return existing
        }
        let created = AppModel(
            neighborhood: membership, hoodURL: hoodURL, familyId: familyId, home: self)
        neighborhoodModels[hoodBaseURLString] = created
        return created
    }

    private convenience init(
        neighborhood: NeighborhoodMembership, hoodURL: URL, familyId: String, home: AppModel
    ) {
        var hoodConfiguration = home.configuration
        hoodConfiguration.baseURL = hoodURL
        self.init(
            enrollmentManager: home.enrollmentManager,
            groupSessions: home.groupSessions,
            configuration: hoodConfiguration,
            familyStore: home.familyStore,
            houseBadgeStore: home.houseBadgeStore,
            announcementDismissStore: home.announcementDismissStore,
            locationSharingStore: home.locationSharingStore,
            parentInviteDefaults: home.lettingIn.parentInviteDefaults,
            familyId: familyId,
            neighborhood: neighborhood)
        self.home = home
        refreshStepSleep = home.refreshStepSleep
        meta = home.meta
        buildSignedClient()
    }

    /// The family is out of this neighborhood: its model goes, and so
    /// does any screen of it.
    func closeNeighborhood(hoodBaseURLString: String) {
        neighborhoodModels.removeValue(forKey: hoodBaseURLString)
        closeScreens { $0.neighborhoodBase == hoodBaseURLString }
    }

    /// The front door of the family a neighborhood model belongs to.
    var familyDoor: FrontDoorModel? { home?.frontDoor }

    /// The navigation value for a screen in THIS model's context, so
    /// one opened from a neighborhood stays in the neighborhood.
    public func destination(_ screen: HouseDestination) -> HouseDestination {
        guard let neighborhood else { return screen }
        return .inNeighborhood(neighborhood.hoodBaseURLString, screen)
    }

    /// Which rooms may show is the family's own setting for this
    /// phone, and it applies in a neighborhood too.
    public var roomVisibilityConfig: FamilyConfig { home?.familyConfig ?? familyConfig }

    /// App entry: Keychain family store + Info.plist config.
    /// The legacy single enrollment (William's live sign-in)
    /// migrates to record #1 before anything is built, and the
    /// first manager is constructed for the active family.
    public convenience init() {
        // Unconfigured build (blank TW_NODE_BASE): carry the
        // explicit nil base — never an invented dev host. The
        // first scanned code names the family's own box and
        // configures the phone from there.
        let configuration = (try? TinyWebClientConfiguration.fromInfoPlist())
            ?? TinyWebClientConfiguration(
                baseURL: nil,
                apiKey: TinyWebClientConfiguration.apiKeyValue(
                    Bundle.main.infoDictionary ?? [:])
            )
        let legacyStore = KeychainEnrollmentStore()
        // A failed open is fatal, never an in-memory substitute: the
        // failed-open store refuses every write behind the blocking
        // gate `AppShell` shows from `storeFatalMessage`.
        let families: FamilyStore
        do {
            families = try FamilyStore()
        } catch let failure as FamilyStoreOpenException {
            families = FamilyStore.failedOpen(
                persisting: KeychainFamilyPersisting(),
                legacyStore: legacyStore, failure: failure)
        } catch {
            families = FamilyStore.failedOpen(
                persisting: KeychainFamilyPersisting(),
                legacyStore: legacyStore,
                failure: FamilyStoreOpenException(cause: error))
        }
        // Migration names the legacy box from the build seed —
        // only when a build URL exists; never an invented host.
        if let buildBaseURL = configuration.baseURL {
            do {
                _ = try families.migrateIfNeeded(
                    defaultNodeURL: buildBaseURL)
            } catch let failure as FamilyStoreOpenException {
                families.enterFailedOpen(failure)
            } catch {
                // A persist failure while migrating is not an open
                // failure: `bootstrap()` re-attempts the migration and
                // surfaces the error there.
            }
        }
        let unsigned = TinyWebClient(configuration: configuration)
        let template = EnrollmentManager(
            store: legacyStore, client: unsigned)
        let manager: EnrollmentManager
        let activeConfiguration: TinyWebClientConfiguration
        if let active = families.activeRecord {
            manager = template.managerForFamily(
                store: families.store(for: active.id),
                nodeURL: active.nodeURL)
            activeConfiguration = TinyWebClientConfiguration(
                baseURL: active.nodeURL, apiKey: configuration.apiKey,
                tlsCertSha256: active.meta.tlsCertSha256)
        } else {
            manager = template
            activeConfiguration = configuration
        }
        let sessions = GroupSessionManager(
            identityProvider: { try manager.identity() })
        self.init(
            enrollmentManager: manager, groupSessions: sessions,
            configuration: activeConfiguration, familyStore: families)
    }

    // MARK: Active-family accessor (stale-manager rebind)

    /// The one place that replaces the stored enrollment manager
    /// after init, when this model's family gets its own record: a
    /// new manager scoped to `record`, group
    /// sessions rebuilt over that same manager and its own state
    /// file, and configuration/meta refreshed from the record.
    /// Manager and group sessions are replaced in the same beat
    /// so they can never point at different families.
    private func rebindEnrollmentManager(to record: FamilyRecord) {
        // Template is the raw stored manager on purpose: this is
        // the rebind itself, so it must not re-enter the guard.
        let newManager = enrollmentManager.managerForFamily(
            store: familyStore.store(for: record.id),
            nodeURL: record.nodeURL)
        enrollmentManager = newManager
        groupSessions = boundGroupSessions(for: record, manager: newManager)
        configuration = TinyWebClientConfiguration(
            baseURL: record.nodeURL, apiKey: configuration.apiKey,
            tlsCertSha256: record.meta.tlsCertSha256)
        signedClient = nil
        do {
            meta = try newManager.meta()
        } catch {
            meta = record.meta
            surface(error)
        }
    }

    /// The guarded accessor every identity/signed-client read
    /// goes through, keyed to the active family record owned by
    /// `FamilyStore`: when an active record exists and the stored
    /// manager is not scoped to it (a founding/switching/
    /// forgetting completion that did not rebind, or any missed
    /// path), rebind first — signed calls can never again use the
    /// previous family's keys in-session. With no active record
    /// the current manager is returned unchanged (the
    /// pre-first-family gate state has no family to key to yet);
    /// `activeIdentity()` still refuses a manager left scoped to
    /// a forgotten family in that state.
    @discardableResult
    public func currentEnrollmentManager() -> EnrollmentManager {
        // A neighborhood model stays with the family it was made for.
        guard neighborhood == nil else { return enrollmentManager }
        if let record = activeFamily,
           (enrollmentManager.store as? FamilyRecordStore)?.familyId != record.id {
            rebindEnrollmentManager(to: record)
        }
        return enrollmentManager
    }

    /// This phone's identity in the ACTIVE family, via the
    /// guarded accessor. Throws `keysNotLoaded` when no family is
    /// active but the stored manager is still scoped to a
    /// (forgotten) family's store — fail closed rather than ever
    /// returning that family's keys.
    public func activeIdentity() throws -> TinyWebIdentity {
        if activeFamily == nil, enrollmentManager.store is FamilyRecordStore {
            throw EnrollmentError.keysNotLoaded
        }
        return try currentEnrollmentManager().identity()
    }

    /// The signed client for the ACTIVE family: the stored one
    /// when it already carries the active identity at the active
    /// box, rebuilt through the guarded accessor otherwise.
    /// Throws when the active family has no loaded keys.
    public func activeSignedClient() throws -> TinyWebClient {
        let manager = currentEnrollmentManager()
        let identity = try manager.identity()
        if let client = signedClient,
           client.identity?.memberPubkeyHex == identity.memberPubkeyHex,
           client.identity?.devicePubkeyHex == identity.devicePubkeyHex,
           client.configuration.baseURL == configuration.baseURL {
            return client
        }
        let built = try manager.signedClient(configuration: configuration)
        signedClient = built
        return built
    }

    // MARK: Derived state

    public var isEnrolled: Bool { meta?.phase == .enrolled }
    public var isPending: Bool { meta?.phase == .pending }
    /// Every family on this phone, in the order they were added.
    public var families: [FamilyRecord] { familyStore.families }
    public var activeFamilyId: String? { familyId }
    public var activeFamily: FamilyRecord? { familyId.flatMap { familyStore.record(id: $0) } }
    /// True when any family on this phone is enrolled (the
    /// active one may still be waiting to join).
    public var hasEnrolledFamily: Bool {
        familyStore.hasEnrolledFamily || isEnrolled
    }
    /// The shell route for the family on screen. A family this phone
    /// is still waiting to join is never shown as a House, even when
    /// another family on the phone is enrolled: its House would be an
    /// empty family the phone is not in, and the waiting screen is what
    /// advertises the Bluetooth presence the parent's phone lets it in
    /// by (Will, Dec 25: "No family should show until the other phone
    /// has accepted"). The start gate appears only when no family on
    /// this phone is enrolled.
    public var shellRoute: AppShellRoute {
        if isEnrolled { return .house }
        if isPending { return .pendingGate }
        if hasEnrolledFamily { return .house }
        return .startGate
    }

    /// An enrolled family to go back to from the waiting screen, so
    /// joining another family never strands the families already here.
    public var enrolledFamilyToReturnTo: FamilyRecord? {
        families.first { $0.isEnrolled && $0.id != activeFamilyId && !$0.isClan }
    }
    /// True while the full-screen gate (start or pending)
    /// replaces the House.
    public var showsEnrollmentGate: Bool { shellRoute != .house }

    public static func shellRouteForEnrollment(isEnrolled: Bool, isPending: Bool) -> AppShellRoute {
        // The same order as `shellRoute`, for one family alone.
        if isEnrolled { return .house }
        if isPending { return .pendingGate }
        return .startGate
    }

    // MARK: House

    /// The key for on-phone bookkeeping (badges, photos seen,
    /// announcements dismissed): the family id, or that id plus the
    /// neighborhood, so seeing one never marks the other as seen.
    /// Nil before any family exists on this phone.
    public var houseFamilyId: String? {
        guard let activeFamilyId else { return nil }
        guard let neighborhood else { return activeFamilyId }
        return FamilyStateManifest.neighborhoodScopeKey(
            familyId: activeFamilyId, hoodBaseURLString: neighborhood.hoodBaseURLString)
    }

    /// True when this phone helps run the active house: the
    /// box reported a `helper` membership kind for it, live from
    /// the loaded roles or cached on the family record.
    public var isHelperMembership: Bool {
        if let entry = myFamilyMemberRole { return entry.isHelper }
        return activeFamily?.isHelperMembership == true
    }

    /// Plain caption for a helper membership, else nil.
    public var helperMembershipCaption: String? {
        isHelperMembership ? "You help run this family" : nil
    }

    /// Whether people show for the active family, and not only its
    /// groups: the family-config rule, and never for a helper.
    public var showsBedroomRooms: Bool {
        FeatureRegistry.isBedroomsVisible(
            config: familyConfig, isEnrolled: hasEnrolledFamily)
            && !isHelperMembership
            && NeighborhoodPolicy.showsBedrooms(isClan: isClanFamily)
    }

    // MARK: Neighborhood

    /// True when this model is a neighborhood's, not the family's.
    public var isClanFamily: Bool { neighborhood != nil }

    public var activeFamilyNeighborhoodMemberships: [NeighborhoodMembership] {
        activeFamily?.neighborhoodMemberships ?? []
    }

    public var hasNeighborhoodMembership: Bool {
        !activeFamilyNeighborhoodMemberships.isEmpty
    }

    public func neighborhoodMembership(hoodBaseURLString: String) -> NeighborhoodMembership? {
        activeFamilyNeighborhoodMemberships.first {
            $0.hoodBaseURLString == hoodBaseURLString
        }
    }

    public var switcherFamilies: [FamilyRecord] {
        families.filter { !$0.isClan }
    }

    /// Household title for one family: the live config name for
    /// the active family, else the name cached on its record,
    /// else your display name in that family.
    public func householdDisplayName(for family: FamilyRecord) -> String {
        if family.id == activeFamilyId, let live = familyConfig.trimmedHouseholdName {
            return live
        }
        return family.householdDisplayName
    }

    /// Bedrooms, bulletin and other groups derived from the
    /// loaded family data. A helper gets no bedroom doors.
    public var houseLayout: HouseLayout {
        HouseViewModel.layout(
            users: users, groups: messages.groups, conversations: messages.conversations,
            myPubkeyHex: myPubkeyHex,
            includeBedrooms: !isHelperMembership && !isClanFamily)
    }

    /// Every room that can carry a badge for the active family.
    public var allHouseRooms: [HouseRoomID] {
        [.livingRoom, .kitchen, .frontDoor, .utilityRoom, .gameRoom]
            + users.map { HouseRoomID.bedroom($0.pubkey) }
            + messages.groups.map { HouseRoomID.group($0.group_id) }
    }

    public func badge(for room: HouseRoomID) -> Int { houseBadges[room] ?? 0 }

    /// Whether something here waits for this person. Unlike a badge,
    /// which says what is new, looking does not clear it: it goes when
    /// the thing is done.
    public func needsAction(in room: HouseRoomID, now: Date = Date()) -> Bool {
        waiting(in: room, now: now) > 0
    }

    /// How many things here wait for this person.
    func waiting(in room: HouseRoomID, now: Date = Date()) -> Int {
        switch room {
        case .gameRoom:
            return gameRoom.games.filter { $0.waits(forMemberHex: myPubkeyHex) }.count
        case .kitchen:
            return calendar.events.filter { calendar.needsMyAnswer($0, now: now) }.count
                + (isClanFamily ? 0 : choreChart.chores.filter(choreChart.needsMyConfirming).count)
        case .frontDoor:
            guard !isClanFamily else { return 0 }
            return (lettingIn.pendingJoiner == nil ? 0 : 1)
                + (frontDoor.frontDoorInboxViewModel.needsAnswer ? 1 : 0)
        case .livingRoom, .utilityRoom, .bedroom, .group:
            return 0
        }
    }

    /// What the dots need that no refresh step reads: who asks to join,
    /// and each neighborhood's events. All on the side.
    func loadDoorAndNeighborhoodActions() async {
        guard !isClanFamily else { return }
        await frontDoor.loadFrontDoorInboxQuietly()
        await lettingIn.checkForJoiners()
        for membership in activeFamilyNeighborhoodMemberships {
            await neighborhoodModel(hoodBaseURLString: membership.hoodBaseURLString)?
                .calendar.loadEvents(quietly: true, allAnswers: false)
        }
        neighborhoodsWaiting = activeFamilyNeighborhoodMemberships.filter {
            neighborhoodModel(hoodBaseURLString: $0.hoodBaseURLString)?.needsAction(in: .kitchen) == true
        }.count
    }

    /// Reads again everything the dots and badges show, saying nothing
    /// of a failure: nobody asked, and the next look tries again. One
    /// at a time; news that arrives meanwhile is read right after.
    func refreshNews() async {
        newsArrived = true
        if newsRefresh == nil {
            newsRefresh = Task { [weak self] in
                while let self, self.newsArrived {
                    self.newsArrived = false
                    await self.readNews()
                }
                self?.newsRefresh = nil
            }
        }
        await newsRefresh?.value
    }

    private func readNews() async {
        await loadHouseRecentMessages(quietly: true)
        await photoWall.refreshPhotoPosts()
        await calendar.loadEvents(quietly: true, allAnswers: false)
        refreshHouseBadges()
        guard !isClanFamily else { return }
        // The games on screen are read every few seconds already.
        if !gameRoom.isPolling { await gameRoom.refreshGames() }
        await choreChart.loadChores(quietly: true)
        await loadDoorAndNeighborhoodActions()
    }

    /// Someone new wrote, or a group this phone has not heard of: its
    /// room is needed to show that. Asked once for each.
    private func loadRoomsOfNewSenders() async {
        let groups = Set(houseRecentMessages.compactMap { $0.header.groupId?.twHex })
            .subtracting(messages.groups.map(\.group_id)).subtracting(roomsAskedFor)
        let people = Set(houseRecentMessages.filter { $0.header.groupId == nil }
            .map { $0.header.senderPubkey.twHex })
            .subtracting(users.map(\.pubkey)).subtracting(roomsAskedFor)
        roomsAskedFor.formUnion(groups)
        roomsAskedFor.formUnion(people)
        if !groups.isEmpty { await messages.loadGroups() }
        if !people.isEmpty { await loadUsers() }
    }

    /// Recomputes every room badge from loaded data. First run
    /// for a family stamps each room's last-entered time with
    /// now, so no badge avalanche appears on upgrade.
    public func refreshHouseBadges(now: Date = Date()) {
        guard let familyId = houseFamilyId else {
            houseBadges = [:]
            return
        }
        let rooms = allHouseRooms
        houseBadgeStore.ensureInitialized(familyId: familyId, rooms: rooms, now: now)
        var badges: [HouseRoomID: Int] = [:]
        for door in houseLayout.bedrooms {
            let since = houseBadgeStore.lastEntered(familyId: familyId, room: door.room)
            badges[door.room] = HouseBadges.countNew(
                timestamps: HouseBadges.directTimestamps(
                    messages: houseRecentMessages,
                    partnerPubkeyHex: door.pubkeyHex, myPubkeyHex: myPubkeyHex),
                since: since)
        }
        for group in messages.groups {
            let room = HouseRoomID.group(group.group_id)
            badges[room] = HouseBadges.countNew(
                timestamps: HouseBadges.groupTimestamps(
                    messages: houseRecentMessages, groupId: group.group_id,
                    myPubkeyHex: myPubkeyHex),
                since: houseBadgeStore.lastEntered(familyId: familyId, room: room))
        }
        let kitchenSince = houseBadgeStore.lastEntered(familyId: familyId, room: .kitchen)
        badges[.kitchen] = HouseBadges.countNew(
            events: calendar.events.filter { $0.created_by != myPubkeyHex }, since: kitchenSince)
        houseBadges = badges
    }

    func tookChatLines(_ lines: [HouseRoomID: ChatLine]) {
        if lines != chatLines { chatLines = lines }
    }

    /// What is on screen in a room, up to its newest, has been seen.
    /// The newest thing shown counts, not the time on this phone's
    /// clock: something written before that and delivered after it is
    /// still new, and a sender's clock running ahead brings nothing
    /// back. Nothing is seen while the phone is locked.
    func sawHouseRoom(_ room: HouseRoomID, through newest: UInt64?) {
        guard let newest, let familyId = houseFamilyId,
              (home ?? self).phone?.voIPPushManager.isAppActive ?? true,
              houseBadgeStore.markSeen(familyId: familyId, room: room, through: newest)
        else { return }
        refreshHouseBadges()
    }

    func sawCalendar() {
        sawHouseRoom(.kitchen, through: calendar.events.map { max($0.created_at, $0.updated_at) }.max())
    }

    /// Loads recent messages for badge counting (the threads
    /// themselves still load on entry, as before).
    public func loadHouseRecentMessages(quietly: Bool = false) async {
        guard let client = signedClient, let me = myPubkeyHex else { return }
        do {
            let fetched = try await client.getRecentMessages(userPubkeyHex: me, limit: 100)
            guard client === signedClient else { return }
            houseRecentMessages = fetched
            refreshChatLines()
            if quietly { await loadRoomsOfNewSenders() }
            refreshHouseBadges()
        } catch {
            guard !quietly else { return }
            // Badges are derived from this list; the threads
            // themselves surface their own errors on entry, so a
            // failed badge fetch is a warning, not an error.
            couldNotLoad(error, "New messages", warning: "Could not load new-message counts.", again: nil)
            refreshHouseBadges()
        }
        await missedCalls.refreshMissedNotes()
    }

    // MARK: Who this phone is, and the banners

    public var pairingCode: String? { meta?.code }

    public var myPubkeyHex: String? { meta?.memberPubkey }
    /// This phone's own device pubkey, from the app identity.
    public var myDevicePubkeyHex: String? {
        signedClient?.identity?.devicePubkeyHex ?? meta?.devicePubkey
    }
    /// True when `device` is the device this phone is using.
    public func isThisPhone(_ device: NodeDevice) -> Bool {
        guard let mine = myDevicePubkeyHex, !mine.isEmpty else { return false }
        return mine.lowercased() == device.device_pubkey.lowercased()
    }
    public var visibleFeatures: [TinyWebFeature] {
        FeatureRegistry.visibleFeatures(
            config: familyConfig, isEnrolled: hasEnrolledFamily)
    }

    public func userName(forPubkeyHex hex: String) -> String {
        memberName(hex) ?? TinyWebHex.short(hex)
    }

    /// Nil for someone who is not on the family's list of people.
    public func memberName(_ hex: String) -> String? {
        users.first { $0.pubkey == hex }?.username
    }

    public func showError(_ message: String) { errorMessage = FriendlyError.sanitized(message) }
    public func dismissError() { errorMessage = nil }
    public func dismissWarning() { warningMessage = nil }
    public func dismissBoxAway() { boxAway = nil }

    func surface(_ error: Error) {
        // Store-open failures block the app; they are never a
        // per-action banner over an assumed-empty store.
        if let failure = error as? FamilyStoreOpenException {
            enterStoreFatal(failure)
            return
        }
        // The person left the screen that was loading: that says nothing
        // about the box, and nobody waits for the answer.
        if Task.isCancelled {
            RefreshStepContext.record(error: error, message: nil)
            return
        }
        // Every path goes through FriendlyError: raw bodies, status
        // codes and Swift descriptions are logged, never shown.
        // The specific good copy below is already plain words.
        if let joinError = error as? ApproveJoinError {
            errorMessage = LettingInModel.joinApprovalMessage(joinError)
        } else if let enrollmentError = error as? EnrollmentError, enrollmentError == .missingDeviceCert {
            errorMessage = "Ask to join again to try again."
        } else if let exchangeError = error as? PresenceExchangeError {
            errorMessage = exchangeError.plainMessage
        } else {
            errorMessage = FriendlyError.message(for: error)
        }
        RefreshStepContext.record(error: error, message: errorMessage)
    }

    /// Legacy clan migration failure (bootstrap): the switcher
    /// hides clan records and no membership was written, so
    /// without this surface the neighborhood tile would simply
    /// never appear — no signal, retrying silently each launch.
    /// Loud instead: plain words now, retried next launch.
    private func surfaceMigrationError(_ error: Error) {
        errorMessage = "Your neighborhood could not be moved onto this phone's home screen. Reopen the app to try again. \(FriendlyError.message(for: error))"
        RefreshStepContext.record(error: error, message: errorMessage)
    }

    /// Transport/trust failures are the ones a wrong pin can
    /// cause: any `TinyWebClientError.transport`, plus direct
    /// `URLError`s. Node/decoding errors never trigger a heal.
    static func isTransportOrTrustFailure(_ error: Error) -> Bool {
        if let clientError = error as? TinyWebClientError {
            if case .transport = clientError { return true }
            if case .transportURLError = clientError { return true }
            return false
        }
        if error is URLError { return true }
        let ns = error as NSError
        return ns.domain == NSURLErrorDomain
    }

    // MARK: Bootstrap + enrollment

    /// Blocks the app on a store-open failure: stops every producer
    /// this model owns (both polls, game poll, parent invite,
    /// presence, location), drops the signed client, and sets the
    /// gate `AppShell` renders full-screen. Technical detail stays
    /// in the log; the screen shows only the blocking message.
    func enterStoreFatal(_ failure: FamilyStoreOpenException) {
        // The store is the phone's: every family stops, whichever
        // model found it unreadable.
        if let phone = phone ?? home?.phone {
            phone.storeBecameFatal(failure)
        } else {
            blockOnUnreadableStore(failure)
        }
    }

    func blockOnUnreadableStore(_ failure: FamilyStoreOpenException) {
        Self.storeLog.error(
            "family store could not be opened; blocking: \(failure.causeDescription, privacy: .public)")
        joining.cancelPolling()
        calls.stopCallPolling()
        gameRoom.stopGamePolling()
        lettingIn.stopParentInvite()
        joining.stopJoinerPresence()
        lettingIn.stopNearbyPresenceScan()
        locationPublisher.stop()
        signedClient = nil
        missedCalls.voiceNoteOffer = nil
        errorMessage = nil
        storeFatalMessage = FamilyStoreOpenException.blockingMessage
    }

    /// Re-open the persisted store after a fatal open failure (Retry
    /// on the blocking screen). Success clears the gate and restores
    /// the session exactly like launch; failure stays blocked.
    public func retryStoreOpen() async {
        do {
            try familyStore.reopen()
        } catch let failure as FamilyStoreOpenException {
            enterStoreFatal(failure)
            return
        } catch {
            enterStoreFatal(FamilyStoreOpenException(cause: error))
            return
        }
        storeFatalMessage = nil
        await bootstrap()
    }

    public func bootstrap() async {
        guard storeFatalMessage == nil else { return }
        _ = SodiumKit.initialize()
        #if DEBUG
        if let documentsDirectory = FileManager.default.urls(
            for: .documentDirectory, in: .userDomainMask).first {
            _ = SimSeedImporter.importIfPresent(
                documentsDirectory: documentsDirectory, familyStore: familyStore)
        }
        #endif
        // VoIP registry early in the lifecycle: a wake can be
        // what launched the app, so this precedes enrollment.
        voIPPushManager.isAppActive =
            UIApplication.shared.applicationState == .active
        voIPPushManager.start()
        // An existing single enrollment becomes record #1
        // before anything reads it (same keys, same meta). An
        // unreadable legacy record is a store-open fatal: block
        // visibly instead of proceeding on an assumed identity.
        // Migration runs only when a build URL names its box;
        // never against an invented host.
        if let baseURL = configuration.baseURL {
            do {
                _ = try familyStore.migrateIfNeeded(
                    defaultNodeURL: baseURL)
            } catch let failure as FamilyStoreOpenException {
                enterStoreFatal(failure)
                return
            } catch {
                // Persist failure while migrating is not unreadable:
                // surface it and fall through on the legacy identity
                // itself (migration retried next launch). The open
                // failure above is the only fatal class here.
                surface(error)
            }
        }
        let migrationError: Error?
        do {
            try NeighborhoodMembershipStore.migrateLegacyClanRecords(in: familyStore)
            migrationError = nil
        } catch {
            migrationError = error
            surfaceMigrationError(error)
        }
        // The store has settled which family this launch shows.
        familyId = familyStore.activeFamilyId
        phone?.adopt(self)
        locationSharingStore.adoptPhoneWideChoice(familyId: familyId)
        location.settled(familyId: familyId)
        if let active = activeFamily {
            configuration = TinyWebClientConfiguration(
                baseURL: active.nodeURL, apiKey: configuration.apiKey,
                tlsCertSha256: active.meta.tlsCertSha256)
        }
        // Rebind to the active record through the one guarded
        // accessor (no-op when already scoped to it, and when no
        // family exists yet): configuration, group sessions and
        // meta follow the same record the manager is scoped to.
        _ = currentEnrollmentManager()
        do {
            meta = try currentEnrollmentManager().meta()
        } catch { surface(error); return }
        switch meta?.phase {
        case .enrolled:
            joining.statusText = "Enrolled."
            buildSignedClient()
            await refreshAll()
            // The launch refresh clears errorMessage on success;
            // a migration failure must survive it to be seen.
            if let migrationError { surfaceMigrationError(migrationError) }
        case .pending:
            joining.statusText = "Waiting for approval…"
            joining.startPolling()
        case .keys:
            joining.statusText = "Keys created — begin enrollment to get a pairing code."
        case nil:
            joining.statusText = "Not enrolled yet."
        }
    }

    func buildSignedClient() {
        // While the persisted store is unreadable no wire identity
        // may be built on an assumed store.
        guard storeFatalMessage == nil else { return }
        // Unconfigured (no family box URL named): refuse visibly.
        // No signed wire/push identity is built against an
        // unnamed box, and the person sees why (CB-7).
        guard configuration.baseURL != nil else {
            signedClient = nil
            errorMessage = TinyWebClientConfiguration.missingBaseURLMessage
            return
        }
        do {
            signedClient = try currentEnrollmentManager().signedClient(configuration: configuration)
            // Phone-wide services belong to the family model.
            guard neighborhood == nil else { return }
            // A rebuild can follow a healed TLS pin, which the
            // neighborhood clients carry too.
            for hood in neighborhoodModels.values { hood.buildSignedClient() }
            if isOnScreen { calls.startCallPolling() }
            phone?.applyLocationSharing()
            // Enrollment now exists: register any token that
            // arrived earlier, and re-register the current one
            // (every launch, every family switch, token change).
            wakes.registerCurrentPushToken()
        } catch { surface(error) }
    }

    // MARK: Family record

    /// The group-session state file for one family, named by the
    /// family's id alone: never by which family was active at launch
    /// or which came first, so ratchet state never leaks between
    /// households and forgetting one never deletes another's.
    func groupStateFile(for familyId: String) -> URL {
        let directory = groupStateBaseFile.deletingLastPathComponent()
        let baseName = groupStateBaseFile.deletingPathExtension().lastPathComponent
        return directory.appendingPathComponent("\(baseName)-\(familyId).json")
    }

    /// Group sessions over `record`'s own file: the one place a
    /// family's sessions are opened. Coming from the unbound file
    /// (launch, or the first family made), its contents are adopted
    /// first, while no family's file is open in memory. A failure
    /// leaves the unbound file in place for the next launch.
    private func boundGroupSessions(
        for record: FamilyRecord, manager: EnrollmentManager
    ) -> GroupSessionManager {
        if groupSessions.stateFileURL == groupStateBaseFile {
            do {
                try GroupKeyFileAdoption.adopt(
                    unboundFile: groupStateBaseFile,
                    owners: familyStore.families.map {
                        guard let seed = try familyStore.store(for: $0.id).loadDeviceSeed()
                        else { throw EnrollmentError.keysNotLoaded }
                        return GroupKeyFileOwner(
                            memberHex: $0.meta.memberPubkey, deviceHex: $0.meta.devicePubkey,
                            stateFileURL: groupStateFile(for: $0.id),
                            fileKey: GroupSessionFile.key(deviceSeed: seed))
                    })
            } catch {
                Self.groupLog.error(
                    "Group keys from the unbound file could not be adopted; kept for the next launch: \(error.localizedDescription, privacy: .public)")
            }
        }
        return GroupSessionManager(
            identityProvider: { try manager.identity() },
            stateFileURL: groupStateFile(for: record.id))
    }

    /// Mirrors the current manager's identity into the family
    /// registry: updates the active record in place, or — on
    /// the first-ever setup/join, when no record exists yet —
    /// creates record #1 at the current box. Scoped managers
    /// already write through to the store; this keeps the
    /// registry exact for managers built over the legacy store.
    /// This reads the raw manager (not the guarded accessor)
    /// because completion paths call it before they rebind —
    /// but it mirrors ONLY from the manager scoped to the
    /// active record (or, with no record yet, into record #1):
    /// a legacy, temp, or other-family manager never overwrites
    /// another record's registered identity. Internal for the
    /// identfix gate test; production callers are the
    /// enrollment-completion paths.
    func syncActiveRecordFromManager() {
        let currentMeta: EnrollmentMeta
        do {
            guard let loadedMeta = try enrollmentManager.meta() else { return }
            currentMeta = loadedMeta
        } catch let failure as FamilyStoreOpenException {
            enterStoreFatal(failure)
            return
        } catch { return }
        let seeds: (member: Data?, device: Data?)
        do {
            seeds = (member: try enrollmentManager.memberKeyPair()?.seed,
                     device: try enrollmentManager.deviceKeyPair()?.seed)
        } catch {
            seeds = (member: nil, device: nil)
        }
        let memberSeed = seeds.member
        let deviceSeed = seeds.device
        if var record = activeFamily {
            // Only the manager scoped to this record may mirror
            // into it: a legacy, temp, or other-family manager
            // must never overwrite the active record's
            // registered identity (one writer per record).
            guard (enrollmentManager.store as? FamilyRecordStore)?.familyId == record.id else {
                return
            }
            record.meta = currentMeta
            if let memberSeed { record.memberSeed = memberSeed }
            if let deviceSeed { record.deviceSeed = deviceSeed }
            do {
                try familyStore.updateFamily(record)
            } catch { surface(error) }
        } else if familyId == nil,
                  let nodeURLString = configuration.baseURL?.absoluteString {
            // Never for a family forgotten meanwhile: late work must
            // not put its record back. With no box named, a record
            // cannot be created either (enrollment via a scanned
            // code creates it instead, with that code's URL).
            let record = FamilyRecord(
                nodeURLString: nodeURLString,
                meta: currentMeta,
                memberSeed: memberSeed,
                deviceSeed: deviceSeed
            )
            do {
                // Its keys also sit in the legacy accounts, so
                // forgetting the record must clear those too.
                try familyStore.addFamily(
                    record,
                    fromLegacyAccounts: !(enrollmentManager.store is FamilyRecordStore))
                familyId = record.id
                phone?.adopt(self)
            } catch { surface(error) }
        }
    }

    /// Joining or founding moved this family on: its record follows,
    /// and the manager is rebound to that record, so every client
    /// built next carries this family's keys in the same session.
    func took(_ newMeta: EnrollmentMeta?) {
        meta = newMeta
        syncActiveRecordFromManager()
        _ = currentEnrollmentManager()
    }

    /// Builds one `FamilyRecord` from a finished temp-store
    /// flow (fresh keys for the new family, read back whole).
    func newFamilyRecord(
        nodeURL: URL, tempStore: InMemoryEnrollmentStore,
        kind: FamilyKind? = nil
    ) throws -> FamilyRecord {
        guard let newMeta = try tempStore.loadMeta() else {
            throw EnrollmentError.noIdentity
        }
        return FamilyRecord(
            nodeURLString: nodeURL.absoluteString,
            meta: newMeta,
            memberSeed: try tempStore.loadMemberSeed(),
            deviceSeed: try tempStore.loadDeviceSeed(),
            kind: kind ?? FamilyRecord.kind(forNodeURL: nodeURL)
        )
    }

    /// Caches the node-side household name on the active record
    /// so the switcher can name it after a switch or relaunch.
    /// The family has this name on its box now.
    func tookFamilyName(_ saved: FamilyConfig) {
        familyConfig = saved
        persistHouseholdName(saved.trimmedHouseholdName)
    }

    private func persistHouseholdName(_ name: String?) {
        guard let name, var record = activeFamily,
              record.householdName != name else { return }
        record.householdName = name
        do { try familyStore.updateFamily(record) } catch { surface(error) }
    }

    /// Caches this phone's membership kind on the active record
    /// so the helper caption survives a switch or relaunch.
    func persistMyMembershipKind(_ kind: String?) {
        guard var record = activeFamily,
              record.myMembershipKind != kind else { return }
        record.myMembershipKind = kind
        do { try familyStore.updateFamily(record) } catch { surface(error) }
    }

    // MARK: Leaving a family

    /// Leaves this family on this phone: its record is forgotten
    /// (the node-side enrollment is untouched) and `PhoneModel`
    /// shows the first one remaining, or the gate.
    public func resetEnrollment() {
        joining.cancelPolling()
        joining.stopJoinerPresence()
        lettingIn.stopNearbyPresenceScan()
        lettingIn.stopParentInvite()
        // Capture the removed id and any graceful ends BEFORE the
        // rebuild (FamilyStateManifest brief): ends are signed and
        // submitted under the family being left, from this
        // captured snapshot. The lobby leave needs no snapshot —
        // `LobbySession` captured its client at join — and is
        // launched by `leaveScreen()` below.
        let removedFamilyId = familyId
        let leaveEnds = capturedFamilyLeaveEnds()
        do {
            if storeFatalMessage != nil {
                // The blocking screen's explicit erase: discard the
                // unreadable record at its owner, then fall through
                // to the normal fresh-start cleanup below.
                try familyStore.eraseAll()
            }
            // Forgetting goes through the guarded accessor: with
            // an active record it is scoped to that record, so the
            // scoped reset removes the record (and mirrors the
            // legacy accounts for record #1). With no active
            // record it resets the current (unscoped) manager.
            // Either way, what remains afterwards is rebound
            // below — never the forgotten family's manager.
            try currentEnrollmentManager().reset()
            try groupSessions.resetAllState()
        } catch { surface(error); return }
        // Record is gone: now post the captured ends (best-effort;
        // the old box also converges via roster/timeout if a post
        // fails) and erase the removed family's manifest state.
        // The persisted parent invite dies with the manifest erase
        // below; a merely closed card keeps it (see
        // `stopParentInvite`).
        if !leaveEnds.isEmpty {
            Task { for end in leaveEnds { await end.post() } }
        }
        leaveScreen()
        retire()
        storeFatalMessage = nil
        if let removedFamilyId {
            FamilyStateManifest.eraseFamilyDurableState(
                defaults: .standard, familyId: removedFamilyId)
        }
        familyId = nil
        selectedFeatureId = FeatureRegistry.peopleId
        joining.statusText = "Not enrolled yet."
        phone?.familyLeft(self)
    }

    /// End signals for every call of the family being left: the 1:1
    /// call (when addressed) and every group pair, each with the
    /// client and identity that own them now.
    private func capturedFamilyLeaveEnds() -> [CallLeaveEnd] {
        guard let client = signedClient, let identity = try? activeIdentity() else { return [] }
        return calls.leaveEnds(client: client, identity: identity)
            + groupCalls.leaveEnds(client: client, identity: identity)
    }

    /// Neighborhoods whose requests go to the same box as the family's.
    var neighborhoodsOnSameBox: [AppModel] {
        guard let base = configuration.baseURL?.absoluteString else { return [] }
        return neighborhoodModels.filter { BoxBase.box($0.key) == BoxBase.box(base) }.map(\.value)
    }

    // MARK: Refresh

    /// Refreshes every loader. A call while one is already in
    /// flight awaits that refresh instead of starting a competing
    /// chain (pull-to-refresh during the launch refresh).
    public func refreshAll() async {
        if let inFlightRefresh {
            await inFlightRefresh.value
            return
        }
        let task = Task { await self.performRefreshAll() }
        inFlightRefresh = task
        await task.value
        inFlightRefresh = nil
    }

    /// One named refresh step plus its idempotent (read-only
    /// GET) tag, kept so the post-pass can re-run a failed step
    /// in the same relative order it first ran.
    private struct RefreshStepWork {
        let name: String
        let idempotent: Bool
        let run: () async -> Void
    }

    private func performRefreshAll() async {
        guard signedClient != nil else { return }
        beginLoading(); defer { endLoading() }
        // Asked for by nobody, because the box is back: what stands there
        // about something the person did stays.
        let byItself = BoxAway.isAskingAgain
        answersAtFirstFailure = nil
        loaderErrors = [:]
        loaderErrorKinds = [:]
        refreshStepErrors = [:]
        // One step-list rule, owned here. The model's own dataset
        // decides the steps: a neighborhood model runs only hood
        // steps — no Family settings, no Household members (their
        // /household/* routes are absent or wrong on the hood
        // dataset) — while the family model runs the full house
        // load-set. No other type keeps a second copy of the rule.
        let inNeighborhoodView = isClanFamily
        // Every step below is a read-only GET except Games, whose
        // refresh can post a game finish/duties for an open game,
        // so Games alone keeps the default (no extended retry).
        let familyStep: RefreshStepWork? = inNeighborhoodView ? nil : RefreshStepWork(name: "Family settings", idempotent: true, run: { await self.refreshFamilyConfig() })
        let householdStep: RefreshStepWork? = inNeighborhoodView ? nil : RefreshStepWork(name: "Household members", idempotent: true, run: { await self.loadHouseholdMembers() })
        let announcementsStep = RefreshStepWork(name: "Announcements", idempotent: true) {
            await self.intercom.loadAnnouncements()
        }
        var parallelSteps: [RefreshStepWork] = [
            RefreshStepWork(name: "People", idempotent: true) { await self.loadUsers() },
            RefreshStepWork(name: "Conversations", idempotent: true) { await self.messages.loadConversations() },
            RefreshStepWork(name: "Groups", idempotent: true) { await self.messages.loadGroups() },
            RefreshStepWork(name: "Events", idempotent: true) { await self.calendar.loadEvents() },
            RefreshStepWork(name: "New messages", idempotent: true) { await self.loadHouseRecentMessages() },
        ]
        if let householdStep { parallelSteps.append(householdStep) }
        parallelSteps.append(announcementsStep)
        parallelSteps.append(RefreshStepWork(name: "People & permissions", idempotent: true) { await self.people.loadFamilyPermissions() })
        parallelSteps.append(RefreshStepWork(name: "Photos", idempotent: true) { await self.photoWall.refreshPhotoPosts() })
        if !inNeighborhoodView {
            parallelSteps.append(RefreshStepWork(name: "Neighborhoods", idempotent: true) { await self.loadNeighborhoods() })
            parallelSteps.append(RefreshStepWork(name: "Family id", idempotent: true) { await self.giveFamilyItsId() })
            // Household operations stay home (Dec 3): no chores,
            // games or locations refresh against the clan dataset.
            parallelSteps.append(RefreshStepWork(name: "Locations", idempotent: true) { await self.location.loadLocations() })
            parallelSteps.append(RefreshStepWork(name: "Chores", idempotent: true) { await self.choreChart.loadChores() })
            parallelSteps.append(RefreshStepWork(name: "Games", idempotent: false) { await self.gameRoom.refreshGames() })
        }
        // Family settings runs alone first (home context only):
        // its TLS self-heal can rebuild `signedClient`, and every
        // other loader captures the client at entry and drops its
        // result if the client changed — running it concurrently
        // would discard their work. The heal therefore stays
        // ordered before the rest.
        if let familyStep {
            await refreshStep(familyStep.name, idempotent: familyStep.idempotent, familyStep.run)
        }
        // The remaining steps publish disjoint state and run
        // concurrently. At home, Announcements stays ordered after
        // Household members in one chain: it resolves announcer
        // member keys from the loaded household roster. In the
        // neighborhood view there is no household step, so
        // Announcements runs in that chain alone.
        await withTaskGroup(of: Void.self) { group in
            for step in parallelSteps
            where step.name != householdStep?.name && step.name != announcementsStep.name {
                group.addTask {
                    await self.refreshStep(step.name, idempotent: step.idempotent, step.run)
                }
            }
            group.addTask {
                if let householdStep {
                    await self.refreshStep(
                        householdStep.name, idempotent: householdStep.idempotent, householdStep.run)
                }
                await self.refreshStep(
                    announcementsStep.name,
                    idempotent: announcementsStep.idempotent, announcementsStep.run)
            }
        }
        // Post-pass: one more single attempt for each idempotent
        // step that still has a recorded error, in the same
        // relative order the steps ran (Family settings first,
        // Household members before Announcements), before the
        // banner is composed. Success clears the recorded error.
        var orderedSteps: [RefreshStepWork] = []
        if let familyStep { orderedSteps.append(familyStep) }
        orderedSteps.append(contentsOf: parallelSteps)
        for step in orderedSteps
        where step.idempotent && refreshStepErrors[step.name] != nil {
            await refreshStepOnce(step.name, step.run)
        }
        refreshHouseBadges()
        Task { [weak self] in await self?.loadDoorAndNeighborhoodActions() }
        let isMine = !byItself || errorMessage == nil || errorMessage == refreshSummary
        let summary: String?
        if boxAnswers == answersAtFirstFailure, let error = refreshStepErrors.values.first,
           refreshStepErrors.values.allSatisfy(FriendlyError.boxIsAway) {
            // The box has answered nothing since: one message, and all of
            // it again when it is back.
            summary = nil
            boxWasAway(error, "Everything") { [weak self] in await self?.refreshAll() }
        } else if !loaderErrors.isEmpty {
            let entries = loaderErrors.keys.sorted().map { name in
                if let kind = loaderErrorKinds[name] {
                    return "\(name) (\(kind))"
                }
                return name
            }.joined(separator: ", ")
            summary = "Some things could not be loaded: \(entries). Pull to refresh to try again."
        } else {
            summary = nil
        }
        refreshSummary = summary
        if isMine { errorMessage = summary }
        if !byItself { warningMessage = nil }
    }

    /// Which neighborhoods the family is in, from its own box, so
    /// everyone in the family sees them whoever founded or joined
    /// them. Until the box answers, the saved ones stay.
    /// The neighborhoods list the phone already holds stays on a
    /// failure; the banner says it could not be checked.
    private func loadNeighborhoods() async {
        do {
            try await frontDoor.loadNeighborhoods()
        } catch {
            couldNotLoad(
                error, "Neighborhoods",
                warning: "Could not check which neighborhoods your family is in.", again: nil)
        }
    }

    /// A family made before families had ids gets one the next time its
    /// founder's phone connects: every family needs one to join a
    /// neighborhood. Only the phone that speaks for the family tries.
    private func giveFamilyItsId() async {
        guard houseCan.may(.representFamily),
              let identity = try? currentEnrollmentManager().identity() else { return }
        let asked = signedClient
        await request(failing: { error in
            guard asked === signedClient else { return }
            couldNotLoad(
                error, "Family id",
                warning: "Could not give your family its id, which joining a neighborhood needs.", again: nil)
        }) { client in
            _ = try await FamilyIds.ensure(client: client, founder: identity)
        }
    }

    /// Home-dataset step: the neighborhood view's step list in
    /// `performRefreshAll` omits it, so it never reads the hood
    /// dataset. Its read is authoritative, empty included.
    /// Failure sets a warning and falls back to unrestricted —
    /// features are never hidden on an error.
    public func refreshFamilyConfig() async {
        guard let client = signedClient else { return }
        do {
            let fetched = try await client.fetchFamilyConfig()
            guard client === signedClient else { return }
            familyConfig = fetched
            houseCan = fetched.can
            persistHouseholdName(fetched.trimmedHouseholdName)
            configWarning = nil
        } catch {
            guard client === signedClient else { return }
            // Bounded self-heal: a transport/trust failure may be a
            // wrong stored pin. At most one heal attempt per call;
            // if it heals, rebuild the signed client and retry once.
            var healed = false
            if Self.isTransportOrTrustFailure(error) {
                healed = await currentEnrollmentManager().healTlsPinIfRejected()
            }
            if healed {
                buildSignedClient()
                if let retryClient = signedClient {
                    do {
                        let retried = try await retryClient.fetchFamilyConfig()
                        familyConfig = retried
                        houseCan = retried.can
                        persistHouseholdName(retried.trimmedHouseholdName)
                        configWarning = nil
                        if !visibleFeatures.contains(where: { $0.id == selectedFeatureId }) {
                            selectedFeatureId = visibleFeatures.first?.id ?? FeatureRegistry.peopleId
                        }
                        return
                    } catch {
                        familyConfig = .unrestricted
                        configWarning = "Could not load family configuration; showing all apps. \(FriendlyError.message(for: error))"
                        RefreshStepContext.record(error: error, message: nil)
                        if !visibleFeatures.contains(where: { $0.id == selectedFeatureId }) {
                            selectedFeatureId = visibleFeatures.first?.id ?? FeatureRegistry.peopleId
                        }
                        return
                    }
                }
            }
            familyConfig = .unrestricted
            configWarning = "Could not load family configuration; showing all apps. \(FriendlyError.message(for: error))"
            RefreshStepContext.record(error: error, message: nil)
        }
        // Keep the selected feature valid under the new visibility.
        // The tabs follow `familyConfig` by themselves (`shownTab`).
        if !visibleFeatures.contains(where: { $0.id == selectedFeatureId }) {
            selectedFeatureId = visibleFeatures.first?.id ?? FeatureRegistry.peopleId
        }
    }

    /// A wake fetched the people before anything else had.
    func tookUsers(_ fetched: [NodeUser]) { users = fetched }

    public func loadUsers() async {
        guard let client = signedClient else { return }
        do {
            let fetched = try await client.getUsers()
            guard client === signedClient else { return }
            users = fetched
        } catch {
            guard client === signedClient else { return }
            couldNotLoad(error, "People") { [weak self] in await self?.loadUsers() }
        }
    }

    /// Loads box sync status for the Utility Room. Failures are
    /// surfaced on the card only — they do not use the global banner.
    public func loadSyncStatus() async {
        guard let client = signedClient else { return }
        do {
            let fetched = try await client.getSyncStatus()
            guard client === signedClient else { return }
            syncStatus = fetched
            syncStatusError = nil
        } catch {
            guard client === signedClient else { return }
            syncStatus = nil
            syncStatusError = "Couldn't reach the box to check sync."
        }
    }

    // MARK: People & permissions

    /// The roles list this phone's own role is read from: the family's.
    /// A neighborhood dataset has no users of its own, so its
    /// `/family/roles` is always empty; on a neighborhood model a
    /// person's standing is their role in their own family (the box
    /// judges neighborhood actions by family founder and family roster
    /// too). Empty until the family's list has loaded.
    private var myFamilyRolesList: [FamilyMemberRole] {
        neighborhood == nil ? people.familyRoles : (home?.people.familyRoles ?? [])
    }

    /// This phone's own household role, once roles are loaded.
    public var myFamilyRole: FamilyRole? {
        guard let me = myPubkeyHex else { return nil }
        return FamilyPermissions.role(of: me, in: myFamilyRolesList)
    }

    /// This phone's own entry in the roles list.
    public var myFamilyMemberRole: FamilyMemberRole? {
        guard let me = myPubkeyHex else { return nil }
        return FamilyPermissions.entry(for: me, in: myFamilyRolesList)
    }

    /// This family's founder, from the family's own member list on
    /// its box. A neighborhood names each member family by its
    /// founder's key, so this (not this phone's key) is what to look
    /// for in a neighborhood's member list. A neighborhood model reads
    /// its family model's list: its own `familyRoles` come from the
    /// neighborhood dataset. nil until the family list has loaded.
    var familyFounderPubkeyHex: String? {
        let family = neighborhood == nil ? self : home
        return family?.people.familyRoles.first(where: { $0.role == .founder })?.member
    }

    /// The box's own family's founder; the box decides again when asked.
    var mayChangeBoxAddress: Bool {
        guard neighborhood == nil, let me = myPubkeyHex else { return false }
        return familyFounderPubkeyHex == me
    }

    /// This family's box is at another address now, already in its record.
    /// Nothing under way in the family is touched: a client still holding
    /// the old address is led to the new one (`BoxRoutes`).
    func boxMoved(to record: FamilyRecord) {
        configuration.baseURL = record.nodeURL
        configuration.tlsCertSha256 = record.meta.tlsCertSha256
        meta = record.meta
        if signedClient != nil { _ = try? activeSignedClient() }
        // Made for the old address; the next use makes them for the new one.
        neighborhoodModels.values.forEach { $0.retire() }
        neighborhoodModels = [:]
    }

    /// Asks the box again what this person may do, in the house and
    /// in its neighborhoods: on coming back to the app, after a
    /// refusal, and when their role changes. It touches no error
    /// spot, so a refusal on screen stays there to be read; a failed
    /// read leaves the last answer.
    public func refreshPermissions() {
        let house = home ?? self
        house.rereadPermissions()
        house.neighborhoodModels.values.forEach { $0.rereadPermissions() }
    }

    private func rereadPermissions() {
        guard let client = signedClient else { return }
        permissionsTask?.cancel()
        permissionsTask = Task { [weak self] in await self?.rereadPermissions(with: client) }
    }

    private func rereadPermissions(with client: TinyWebClient) async {
        if let read = await reread("announcements", client, { try await $0.getAnnouncements() }) {
            intercom.boxSays(read.can)
        }
        if let hood {
            if let read = await reread("member families", client, { try await $0.getNeighborhoodMembers() }) {
                hood.take(read)
            }
            if !Task.isCancelled { await hood.refreshHostPendingVisits() }
            return
        }
        if let read = await reread("roles", client, { try await $0.getFamilyRoles() }) {
            people.take(roles: read)
        }
        _ = await reread("neighborhoods", client) { _ in try await self.frontDoor.loadNeighborhoods() }
        if let read = await reread("chores", client, { try await $0.getChores() }) {
            choreChart.take(read)
        }
        if let read = await reread("family settings", client, { try await $0.fetchFamilyConfig() }) {
            houseCan = read.can
        }
        if let read = await reread("remote invites", client, { try await $0.getRemoteAdd() }) {
            remoteInvites.take(read)
        }
        if let monitoring = await reread("monitoring", client, { try await $0.getFamilyMonitoring() }) {
            people.take(monitoring: monitoring)
            if let read = await reread("visibility", client, { try await self.people.visibilityReply($0, monitoring: monitoring) }),
               let reply = read {
                people.take(visibility: reply)
            }
        }
    }

    /// One answer, or nil when it did not come or is no longer wanted.
    private func reread<Answer>(
        _ what: String, _ client: TinyWebClient,
        _ read: @MainActor (TinyWebClient) async throws -> Answer
    ) async -> Answer? {
        do {
            let answer = try await read(client)
            return client === signedClient && !Task.isCancelled ? answer : nil
        } catch {
            Self.permissionsLog.error(
                "\(what, privacy: .public) not read again: \(FriendlyError.detail(for: error), privacy: .public)")
            return nil
        }
    }

    /// This person is out of the group: its chat closes wherever it is
    /// open, which is in the family's tabs.
    func closeGroup(_ groupId: String) {
        let closed = destination(.group(groupId))
        (home ?? self).closeScreens { $0 == closed }
    }

    func nextStamp() -> UInt64 {
        monotonicStamper.next(now: UInt64(Date().timeIntervalSince1970))
    }

    // MARK: Household devices

    /// Refreshes parent detection and the device cache used for TV remote pass.
    /// House-only: the route is absent in a neighborhood.
    public func loadHouseholdMembers() async {
        guard !isClanFamily else { return }
        guard let client = signedClient else { return }
        do {
            let members = try await client.getHouseholdDevices()
            guard client === signedClient else { return }
            householdMembers = members
            if let familyId = activeFamilyId {
                FamilyStateManifest.eraseBlobCacheEntries(
                    cache: &householdDeviceCache, familyId: familyId)
                for member in members {
                    let key = FamilyStateManifest.blobCacheKey(
                        familyId: familyId, blobId: member.member)
                    householdDeviceCache[key] = member.devices
                        .filter { $0.status == "active" }.map(\.device_pubkey)
                }
            }
        } catch {
            guard client === signedClient else { return }
            // Keep the last good members and device cache: clearing
            // them on a transient failure flips parent gating and
            // breaks call diagnosis. Surface the failure instead.
            couldNotLoad(error, "Household members", warning: "Could not load household members.") { [weak self] in
                await self?.loadHouseholdMembers()
            }
        }
    }

    /// Devices the box lists for `member`, for the founder
    /// revoke list in their permissions sheet.
    public func householdDevices(forMember member: String) -> [NodeDevice] {
        householdMembers.first {
            $0.member.caseInsensitiveCompare(member) == .orderedSame
        }?.devices ?? []
    }

    func devices(forMemberHex memberHex: String) async -> [String] {
        guard activeFamilyId != nil else { return [] }
        let known = knownDevices(forMemberHex: memberHex)
        if !known.isEmpty { return known }
        // Cache miss: the roster may have changed since it was last
        // loaded — this member may have joined after that load, so a
        // non-empty roster proves nothing about them. Reload once
        // through the cache's sole writer and look again. Exactly
        // once per lookup: no loop, no poll. A second miss (or a
        // failed reload, surfaced via `warningMessage` by
        // `loadHouseholdMembers`) returns empty and the caller
        // refuses the call honestly. In a clan family
        // `loadHouseholdMembers` keeps its `isClanFamily` guard and
        // does not fetch, so this still returns empty there.
        await loadHouseholdMembers()
        return knownDevices(forMemberHex: memberHex)
    }

    /// The same, from what is already loaded.
    func knownDevices(forMemberHex memberHex: String) -> [String] {
        guard let familyId = activeFamilyId else { return [] }
        return householdDeviceCache[
            FamilyStateManifest.blobCacheKey(familyId: familyId, blobId: memberHex)] ?? []
    }

    // MARK: Games

    /// The game room's tables. What changes there changes this model,
    /// so screens that watch the model see it.
    public let gameRoom = GamesModel()
    public let blockBuilder = BlockBuilderModel()

    // MARK: Formatting helpers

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

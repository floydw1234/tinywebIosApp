import AVFoundation
import Combine
import Foundation
import os
import UIKit
import WebRTC

/// Which top-level shell the app shows. Joining is a gate,
/// not a tab: before enrollment the gate fills the screen,
/// while pending it shows the waiting screen, and only an
/// enrolled phone sees the tab bar.
public enum AppShellRoute: Equatable {
    case startGate
    case pendingGate
    case house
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
    public var replyTo: String?

    public init(id: String, text: String?, error: String?, isMine: Bool, senderHex: String, timestamp: UInt64, replyTo: String? = nil) {
        self.id = id
        self.text = text
        self.error = error
        self.isMine = isMine
        self.senderHex = senderHex
        self.timestamp = timestamp
        self.replyTo = replyTo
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
    // Host services (exposed to features via FeatureHostServices)
    /// Manager for the ACTIVE family. Derived session state:
    /// read it through `currentEnrollmentManager()` /
    /// `activeIdentity()`, which rebind it to the active record
    /// whenever it has fallen behind (founding, switching,
    /// forgetting, or any missed path).
    @Published public private(set) var enrollmentManager: EnrollmentManager
    /// Group sessions for the ACTIVE family; rebuilt on switch
    /// with that family's own state file.
    @Published public private(set) var groupSessions: GroupSessionManager
    /// Every family on this phone, plus which one is active.
    public let familyStore: FamilyStore
    /// Where this phone talks. Starts from the build settings and
    /// follows any code the person scans; `baseURL == nil` while
    /// neither names a box (unconfigured — wire/push refuse).
    public private(set) var configuration: TinyWebClientConfiguration
    /// Signed client, built once enrollment is approved/loaded.
    @Published public private(set) var signedClient: TinyWebClient?

    // Dataset scope. One model talks to ONE dataset for its whole
    // life: the app's model to the family's primary dataset, and a
    // neighborhood model (made only by `neighborhoodModel(...)`) to
    // that neighborhood's. Client, loaded data, errors and refresh
    // all live on the model, so nothing is swapped when a screen
    // opens or closes and neither context can read or write the
    // other's dataset.
    /// The neighborhood this model is fixed to; nil on the family's.
    public let neighborhood: NeighborhoodMembership?
    /// The family whose membership a neighborhood model was made
    /// for. Fixed, so late work never follows a family switch.
    private let neighborhoodFamilyId: String?
    /// The family model that owns this neighborhood model. It alone
    /// writes the family record and the navigation path.
    private weak var home: AppModel?
    /// This family's neighborhood models by hood base URL, kept
    /// while the family is active; dropped with its projection.
    private var neighborhoodModels: [String: AppModel] = [:]
    /// Monotonic counter bumped whenever the active family
    /// changes (switch or leave). Loaders capture it (with the
    /// client) at entry and drop results that arrive after a
    /// change, so an in-flight refresh from the old family can
    /// never land in the new one.
    public private(set) var familyGeneration: Int = 0

    // Enrollment
    @Published public private(set) var meta: EnrollmentMeta?
    @Published public private(set) var statusText: String = "Not enrolled yet."
    @Published public var displayNameDraft: String = ""
    @Published public var deviceLabelDraft: String = "iPhone"

    // First-run founder setup
    /// Last `GET /setup/status` answer; nil until fetched (or after
    /// a failed fetch, which falls back to the join flow).
    @Published public private(set) var setupStatus: SetupStatus?

    // First-scan entry (no codes typed anywhere)
    /// Where the code the person just scanned leads, if anywhere.
    @Published public private(set) var entryRoute: EntryRoute?
    /// Short message for a code that could not be used.
    @Published public private(set) var scanMessage: String?
    /// Message from the last Settings scan (a bad code), shown
    /// on Settings.
    @Published public private(set) var settingsScanMessage: String?

    // Parent-side join approval (in person, with presence proof)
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
    private let parentInviteDefaults: UserDefaults
    private let parentInviteNow: () -> Date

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

    // Bluetooth presence-proof joining
    /// Joiner side: advertises this phone while it waits.
    public let presenceAdvertiser = PresenceAdvertiser()
    /// Parent side: scans for joining phones while approving.
    public let presenceScanner = PresenceScanner()
    /// GATT presence exchange seam: nil runs the real exchange
    /// on `presenceScanner`; tests inject a fake exchange so the
    /// approval flow can run without Bluetooth hardware.
    public typealias PresenceExchangeHandler =
        (UUID, Data, Data?) async throws -> PresenceExchangeResult
    private let presenceExchangeHandler: PresenceExchangeHandler?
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
    private var presenceCancellables: Set<AnyCancellable> = []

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

    // People & permissions (Utility Room)
    @Published public private(set) var familyRoles: [FamilyMemberRole] = []
    @Published public private(set) var familyVisibility: [FamilyVisibilitySetting] = []
    @Published public private(set) var familyMonitoring: FamilyMonitoring?
    /// `monitoring_enabled` as the visibility responses report
    /// it — the dormancy truth for the Monitored controls.
    @Published public private(set) var familyVisibilityMonitoringEnabled: Bool?
    /// Plain note (not an error) when the box refuses a
    /// visibility write because household monitoring is off.
    @Published public private(set) var familyVisibilityNotice: String?
    /// Plain-words failure for the People & permissions card or
    /// detail sheet; nil when the last load/change succeeded.
    @Published public private(set) var familyPermissionsError: String?
    @Published public private(set) var isLoadingFamilyPermissions: Bool = false
    /// True while a monitoring toggle write is in flight; toggle
    /// writes are serialized so quick flips cannot race.
    @Published public private(set) var isChangingFamilyMonitoring: Bool = false

    // Remote invites (link + 3 words)
    @Published public private(set) var remoteAddEnabled: Bool?
    @Published public private(set) var remoteInviteStatus: RemoteInviteStatus?
    /// The 3 words for a just-created invite. Cleared when the
    /// founder leaves the create screen or hides them; never stored.
    @Published public var remoteInviteWords: [String]?
    @Published public private(set) var remoteInviteLink: String?
    @Published public private(set) var remoteInviteError: String?
    @Published public private(set) var isRemoteInviteBusy: Bool = false
    /// Joiner side: the parsed link waiting for words.
    @Published public var remoteJoinLink: RemoteInviteLink?
    @Published public var remoteJoinError: String?
    @Published public private(set) var remoteJoinPreview: RemoteSealedPayload?
    @Published public private(set) var remoteJoinPreviewFailed: Bool = false

    // Neighborhood founding (Front Door + clan membership)
    @Published public private(set) var foundingError: String?
    @Published public private(set) var foundingNotice: String?
    @Published public private(set) var isFoundingBusy: Bool = false
    @Published public private(set) var frontDoorInbox: FrontDoorInboxResponse?
    @Published public private(set) var frontDoorInboxError: String?
    @Published public private(set) var neighborhoodMembers: [NeighborhoodMemberRow] = []
    @Published public private(set) var neighborhoodMembersError: String?
    @Published public private(set) var lastInviteTransportMessage: String?
    @Published public var foundingInviteWords: [String]?
    @Published public private(set) var foundingInviteLink: String?
    @Published public var inviteTargetBoxURL: String = ""
    @Published public var redeemFoundingWords: String = ""
    /// The received founding invite link the invited founder holds
    /// (never this phone's last issued invite link).
    @Published public var redeemFoundingLink: String = ""
    @Published public private(set) var neighborhoodMembersNotice: String?
    /// Last roster-push failure, shown in People & permissions
    /// with a Retry button. Never set for non-founders.
    @Published public private(set) var rosterPushError: String?
    @Published public private(set) var isRosterPushing: Bool = false
    /// Monotonic `updated_at` for roster pushes: the server
    /// refuses a push that is not newer than the stored roster
    /// (409), so two pushes in the same second must not collide.
    private var lastRosterUpdatedAt: UInt64 = 0
    // Street guest visits (knock/admit/deny + host knocks)
    @Published public private(set) var streetVisit: NeighborhoodGuestVisit?
    @Published public private(set) var streetVisitBusy: Bool = false
    @Published public private(set) var streetVisitError: String?
    @Published public private(set) var streetVisitNotice: String?
    @Published public private(set) var hostPendingVisits: [NeighborhoodGuestVisit] = []

    // Data (in-memory only, modest server limits)
    @Published public private(set) var users: [NodeUser] = []
    @Published public private(set) var conversations: [ConversationSummary] = []
    @Published public private(set) var groups: [NodeGroup] = []
    @Published public private(set) var events: [NodeEvent] = []
    /// Latest RSVP per member for each event, by event id hex.
    @Published public private(set) var rsvpsByEvent: [String: [NodeEventRsvp]] = [:]
    /// Plain-words failure loading or posting RSVPs for one
    /// event, by event id hex; nil when that event last loaded fine.
    @Published public private(set) var rsvpErrorsByEvent: [String: String] = [:]
    /// Event ids whose own RSVP answer is currently being posted.
    @Published public private(set) var rsvpPostingEventIds: Set<String> = []
    @Published public private(set) var directThread: [DecodedDirectMessage] = []
    @Published public private(set) var groupThread: [GroupThreadItem] = []
    /// Resolved reactions for the open thread, by target id.
    @Published public private(set) var reactionsByTarget: [String: [ReactionBadge]] = [:]
    @Published public private(set) var resolvedReactions: [NodeReaction] = []
    private var lastReactionUpdatedAt: [String: UInt64] = [:]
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

    private func beginLoading() {
        loadingCount += 1
        isLoading = true
    }

    private func endLoading() {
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
    @Published public var selectedFeatureId: String = FeatureRegistry.peopleId
    @Published public var selectedPartnerHex: String?
    @Published public var selectedGroupId: String?
    @Published public var chatPath: [ChatDestination] = []

    // House
    /// Last-entered bookkeeping for room badges (per family, on
    /// this phone). Injectable for tests.
    public let houseBadgeStore: HouseBadgeStore
    /// Navigation path inside the House (rooms, groups).
    @Published public var housePath: [HouseDestination] = []
    /// Badge counts by room, recomputed from loaded data; a room
    /// absent here (or at zero) shows no badge.
    @Published public private(set) var houseBadges: [HouseRoomID: Int] = [:]
    /// Recent messages (direct + group) used only to count what
    /// is new in each room since it was last entered.
    @Published public private(set) var houseRecentMessages: [Message] = []

    // Location sharing (per-device opt-in; current location only)
    /// Latest fetched locations: only members currently sharing.
    @Published public private(set) var locations: [NodeLocation] = []
    /// This phone's sharing choice (mode + precise/approximate).
    @Published public private(set) var locationPreferences: LocationSharingPreferences
    public let locationSharingStore: LocationSharingStore
    /// Significant-change publisher while sharing is on.
    public let locationPublisher: LocationPublisher
    private var locationCancellables: Set<AnyCancellable> = []

    // Watch (living-room TV: browse + play + progress)
    @Published public private(set) var watchItems: [NodeWatchItem] = []
    @Published public private(set) var watchProgress: [NodeWatchProgress] = []
    /// Poster bytes fetched whole from /blobs, cached in memory.
    private var posterCache: [String: Data] = [:]
    /// Stamps every timestamp-versioned submission from this
    /// device (progress, TV state, seats, chat) with a strictly
    /// increasing stamp (see MonotonicStamper).
    private var monotonicStamper = MonotonicStamper()

    // Watch Together (the one living-room TV)
    @Published public private(set) var tvState: NodeTVState?
    @Published public private(set) var couchSeats: [NodeCouchSeat] = []
    @Published public private(set) var couchChatLines: [NodeCouchChatLine] = []
    /// Brief, plain server answer for a TV action (e.g. a 403
    /// refusal); shown once in the TV UI, never during playback
    /// as raw noise. Poll failures never touch it.
    @Published public var tvNotice: String?
    private var couchChatCursor: UInt64 = 0
    /// Pending standby auto-off, keyed to the TV state it was scheduled for.
    private var tvAutoOffTask: Task<Void, Never>?
    private var tvAutoOffKey: String?
    /// Progress saves are best-effort: failures are logged here,
    /// never shown in the user-facing banner.
    private static let watchProgressLog = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "TinyWeb", category: "WatchProgress")
    private static let presenceLog = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "TinyWeb", category: "Presence")
    private static let groupLog = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "TinyWeb", category: "Groups")
    private static let storeLog = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "TinyWeb", category: "FamilyStore")

    // Calls (1:1 voice/video on the call-signal rails)
    @Published public var callPhase: CallPhase = .idle
    @Published public private(set) var isMuted = false
    @Published public private(set) var isSpeakerOn = false
    @Published public private(set) var isCameraOn = true
    @Published public private(set) var localVideoTrack: RTCVideoTrack?
    @Published public private(set) var remoteVideoTrack: RTCVideoTrack?
    public let missedCallStore = MissedCallStore()
    @Published public var missedNotes: [NodeMissedNote] = []
    @Published public var voiceNoteOffer: VoiceNoteOffer?
    public let voiceNotePlayer = VoiceNotePlayer()
    /// PushKit + CallKit for call wakes; hooks wired in `init`.
    public let voIPPushManager = VoIPPushManager()
    /// Token that arrived before enrollment existed; registered
    /// as soon as a signed client is built.
    private var pendingPushTokenHex: String?
    private var callEngine: CallEngine?
    private var callPollTask: Task<Void, Never>?
    private var callRingTask: Task<Void, Never>?
    private var callCursor: UInt64 = 0
    /// Signals already handled; the poll steps its `since` back
    /// one second from `callCursor` (see `Calls.pollSince`), so
    /// re-delivered signals from that second are skipped here.
    private var handledCallSignals = CallSignalHandledSet()
    /// Call id whose answer is already in flight. Claimed
    /// synchronously at the top of `answerCall` (before any
    /// await), so a second tap — or a CallKit answer racing an
    /// in-app answer — can never post a second accept or create
    /// a second peer connection for the same call. Cleared when
    /// the call is torn down, or when answering is abandoned
    /// before the call leaves the ringing phase (e.g. a denied
    /// microphone permission, where a retry must stay possible).
    private var answeringCallIdHex: String?
    /// True while an outgoing call is being set up. `startCall`
    /// only leaves `.idle` after permission and device lookups,
    /// so without this claim a double-tap in that window would
    /// post two invites under two different call ids.
    private var isStartingOutgoingCall = false
    /// Test seams (nil in production): a counting factory lets
    /// tests assert exactly one peer connection is created, and
    /// a permission stub avoids the system permission prompt.
    var callEngineFactory: (() -> CallEngine)?
    var mediaPermissionRequester: ((AVMediaType) async -> Bool)?
    private var activeCallIdHex: String?
    private var activePeerMemberHex: String?
    private var activePeerDeviceHex: String?
    /// Every device of the partner this outgoing call invited
    /// (same call_id to each). A decline from one device must
    /// not end the call while another is still ringing.
    private var invitedPeerDeviceHexes: [String] = []
    private var declinedPeerDeviceHexes: Set<String> = []
    /// The device whose `accept` pinned this call, once accepted.
    /// Later candidates from any other device are dropped.
    private var acceptedPeerDeviceHex: String?
    private var pendingOfferSDP: String?
    private var pendingOfferFingerprint: String?
    private var pendingOfferFromDeviceHex: String?
    private var queuedCandidates: [String] = []
    /// Local candidates gathered before the call was addressed
    /// (peer/call id not set yet); flushed as soon as it is.
    private var queuedLocalCandidates: [String] = []
    /// Remote candidates that arrived before their invite,
    /// with sender device + arrival second so stale entries can
    /// expire (ring window) and per-call entries can be capped
    /// instead of growing for the life of the process.
    private var earlyRemoteCandidates: [String: [(payload: String, fromDevice: String, createdAt: UInt64)]] = [:]
    private static let maxEarlyCandidatesPerCall = 32
    private var localCandidatesSent = 0
    private var remoteCandidatesReceived = 0
    private var callConnected = false
    /// Shown in the call screen while ICE is recovering; the
    /// call itself stays up (same call id, media continues).
    @Published public private(set) var isReconnecting = false
    /// Latest sampled connection quality, for the call screen.
    @Published public private(set) var callQuality: CallQuality = .good
    /// TURN credentials cached per family (`FamilyStateManifest`
    /// owns the map): one family's relay servers can never be
    /// served to another family's call setup.
    public let turnCaches = FamilyStateManifest.TurnCaches()
    private var restartMachine = CallRestartStateMachine(isCaller: true)
    private var isOriginalCaller = true
    private var reconnectTask: Task<Void, Never>?
    private var restartOfferTask: Task<Void, Never>?
    private var callStatsTask: Task<Void, Never>?
    private var callStartedAt: Date?
    private var lastCallStats: CallStatsSnapshot?
    private var callStatsPosted = false
    private static let callsLog = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "TinyWeb", category: "Calls")
    private var householdDeviceCache: [String: [String]] = [:]
    @Published public private(set) var householdMembers: [HouseholdMember] = []

    // Your devices (Settings: read-only list of my own devices)
    /// My own devices from `GET /devices?member=`; last good list
    /// is kept on a failed reload so a failure never looks empty.
    /// There is no revoke action here: only the founder can
    /// revoke a device, and never their own.
    @Published public private(set) var myDevices: [NodeDevice] = []
    /// Plain-words failure for the Your devices section (a failed
    /// load); nil when the last one worked.
    @Published public private(set) var myDevicesError: String?
    /// Plain-words failure for the last founder revoke attempt
    /// (local gating refusal or a box refusal); nil when the
    /// last one worked. Never silent.
    @Published public private(set) var deviceRevokeError: String?
    /// True while `loadMyDevices()` is in flight.
    @Published public private(set) var isLoadingMyDevices: Bool = false

    // Backup key (Utility Room identity settings, brief BK2)
    /// The box's registered backup-key state; nil until loaded.
    @Published public private(set) var backupKeyStatus: BackupKeyStatus?
    /// Plain-words failure for the Backup key section; nil when
    /// the last backup action worked.
    @Published public private(set) var backupKeyError: String?
    /// True while a backup-key load/create/remove is in flight.
    @Published public private(set) var isBackupKeyBusy: Bool = false
    /// The newly made backup file that still has to be saved.
    /// Non-nil means registration happened but the save step is
    /// outstanding: success is only declared once the member
    /// confirms the file is saved.
    @Published public private(set) var pendingBackupFileData: Data?
    /// On-disk copy of the pending backup file for ShareLink.
    @Published public private(set) var pendingBackupFileURL: URL?
    /// Plain-words failure of the last recovery attempt.
    @Published public private(set) var backupRecoveryError: String?
    /// True while a recovery attempt is in flight.
    @Published public private(set) var isRecoveringWithBackup: Bool = false
    @Published public private(set) var announcements: [NodeAnnouncement] = []
    /// Plain failure for the intercom composer (post refused, etc.).
    @Published public var intercomNotice: String?
    public let announcementDismissStore: AnnouncementDismissStore

    // Chore chart (Kitchen fridge; definitions 181, updates 182)
    /// The folded chart from `GET /chores`, in the box's order.
    @Published public private(set) var chores: [NodeChore] = []
    /// Last chore-chart fetch failure, shown on the chart itself;
    /// known-good chores are kept on failure so a transient outage
    /// never renders as an empty chart.
    @Published public private(set) var choresError: String?
    /// Plain failure for the last chore action (add, mark done,
    /// confirm, send back, delete), shown on the chart; nil when
    /// the last action the person took went through.
    @Published public var choreNotice: String?

    // Group calls (mesh v1): rosters folded from group-session
    // notes, plus my per-pair engines while I am in a call.
    /// Folded rosters by group id hex, in start order.
    @Published public private(set) var groupCallRostersByGroup: [String: [GroupCallRoster]] = [:]
    /// My mesh state while in a group call; nil when not in one.
    @Published public private(set) var groupCallMesh: GroupCallMesh?
    /// The group my current group call belongs to.
    @Published public private(set) var groupCallGroupId: String?
    @Published public private(set) var groupCallMedia: CallMedia = .voice
    /// Remote video tracks by peer member hex, for the tile grid.
    @Published public private(set) var groupCallRemoteTracks: [String: RTCVideoTrack] = [:]
    private var groupCallEngines: [String: CallEngine] = [:]
    /// The group call's one shared camera source (H18), created
    /// when a video group call starts/joins and fanned out to
    /// every pair engine; self-preview reads its stable track.
    private var groupSharedVideo: SharedLocalVideo?
    private var groupCallPeerDeviceHex: [String: String] = [:]
    private var groupCallPendingOffers: [String: (sdp: String, fingerprint: String, fromDeviceHex: String)] = [:]
    private var groupCallQueuedCandidates: [String: [String]] = [:]
    private var groupCallRestartMachines: [String: CallRestartStateMachine] = [:]
    private var groupCallStartedAt: Date?

    // Game-room voice lobby (177/178 + LobbySession; not a call).
    @Published public private(set) var gameRoomLobbyOccupants: [NodeLobbyOccupant] = []
    @Published public private(set) var isInGameRoomLobby = false
    @Published public private(set) var gameRoomLobbyMuted = false
    private var gameRoomLobbySession: LobbySession!
    private static let lobbyLog = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "TinyWeb", category: "Lobby")

    private var pollTask: Task<Void, Never>?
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
        presenceExchangeHandler: PresenceExchangeHandler? = nil,
        neighborhood: NeighborhoodMembership? = nil,
        neighborhoodFamilyId: String? = nil
    ) {
        self.neighborhood = neighborhood
        self.neighborhoodFamilyId = neighborhoodFamilyId
        self.enrollmentManager = enrollmentManager
        self.groupSessions = groupSessions
        self.configuration = configuration
        self.presenceExchangeHandler = presenceExchangeHandler
        self.houseBadgeStore = houseBadgeStore
        self.announcementDismissStore = announcementDismissStore
        self.locationSharingStore = locationSharingStore
        self.parentInviteDefaults = parentInviteDefaults
        self.parentInviteNow = parentInviteNow
        self.locationPreferences = locationSharingStore.load()
        self.locationPublisher = LocationPublisher()
        self.groupStateBaseFile = groupSessions.stateFileURL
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
        if let failure = resolvedStore.openFailure {
            storeFatalMessage = failure.errorDescription
                ?? FamilyStoreOpenException.blockingMessage
        }
        // Views observe this model, so republish when either
        // Bluetooth role reports a change (sightings, radio
        // state, advertising, a signing failure).
        presenceScanner.$discoveries
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &presenceCancellables)
        presenceScanner.$bluetoothState
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &presenceCancellables)
        presenceScanner.$recentEvents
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
        locationPublisher.$authorizationStatus
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &locationCancellables)
        locationPublisher.$isPublishing
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &locationCancellables)
        voIPPushManager.onToken = { [weak self] hex in
            Task { @MainActor in self?.pushTokenUpdated(hex) }
        }
        voIPPushManager.onTokenInvalidated = { [weak self] in
            Task { @MainActor in self?.pushTokenInvalidated() }
        }
        voIPPushManager.wakeHandler = { [weak self] in
            await self?.handleVoIPWake() ?? .reportPlaceholder
        }
        voIPPushManager.onAnswer = { [weak self] callId in
            Task { @MainActor in self?.answerFromCallKit(callId: callId) }
        }
        voIPPushManager.onEnd = { [weak self] callId in
            Task { @MainActor in self?.endFromCallKit(callId: callId) }
        }
        voIPPushManager.onProviderReset = { [weak self] in
            Task { @MainActor in
                guard let self, self.callPhase.isActive else { return }
                self.teardownCall(reason: "CallKit reset")
            }
        }
        gameRoomLobbySession = LobbySession(
            client: { [weak self] in self?.signedClient },
            identity: { [weak self] in
                guard let self else { return nil }
                return try? self.activeIdentity()
            },
            iceServers: { [weak self] in
                await self?.relayIceServers() ?? CallIceConfiguration.servers(relay: [])
            },
            onError: { [weak self] message in
                // A leave landing after a family switch (captured
                // client posts to the old box) must not paint its
                // error onto the new family's fresh state.
                guard let self, self.isInGameRoomLobby else { return }
                self.errorMessage = message
            }
        )
        // A neighborhood model shares its family's sessions, already
        // bound, and letting people in is the family model's job.
        if neighborhood == nil {
            if let active = resolvedStore.activeRecord {
                self.groupSessions = boundGroupSessions(for: active, manager: enrollmentManager)
            }
            restorePersistedParentInvite()
        }
    }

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
            parentInviteDefaults: home.parentInviteDefaults,
            neighborhood: neighborhood,
            neighborhoodFamilyId: familyId)
        self.home = home
        refreshStepSleep = home.refreshStepSleep
        meta = home.meta
        buildSignedClient()
    }

    /// The navigation value for a room in THIS model's context, so
    /// a room opened from a neighborhood stays in the neighborhood.
    public func destination(_ room: HouseDestination) -> HouseDestination {
        guard let neighborhood else { return room }
        return .inNeighborhood(neighborhood.hoodBaseURLString, room)
    }

    /// Which rooms may show is the family's own setting for this
    /// phone, and it applies in a neighborhood too.
    public var roomVisibilityConfig: FamilyConfig { home?.familyConfig ?? familyConfig }

    // MARK: Parent invite persistence

    /// Storage scope for the current invite: the active family
    /// when there is one, otherwise this phone's family box, so
    /// one family's invite never appears in another family.
    /// `nil` when neither exists: there is no box to scope an
    /// invite to, so nothing is persisted, loaded, or cleared —
    /// never an invented placeholder scope.
    private var parentInviteFamilyKey: String? {
        familyStore.activeFamilyId
            ?? configuration.baseURL?.absoluteString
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
    private func restorePersistedParentInvite() {
        guard parentInviteId == nil else { return }
        guard let persisted = loadPersistedParentInvite() else { return }
        guard isParentInviteFresh(createdAt: persisted.createdAt, now: parentInviteNow()) else {
            clearPersistedParentInvite()
            return
        }
        // No box named: no payload to show (a QR against an
        // unnamed box must never be minted).
        guard let nodeBase = configuration.baseURL?.absoluteString else { return }
        parentInviteId = persisted.id
        parentInviteCreatedAt = persisted.createdAt
        parentInvitePayload = EntryCode.inviteString(
            nodeBase: nodeBase, inviteId: persisted.id)
    }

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

    deinit { pollTask?.cancel(); tvAutoOffTask?.cancel() }

    // MARK: Active-family accessor (stale-manager rebind)

    /// The one place that replaces the stored enrollment manager
    /// after init: a new manager scoped to `record`, group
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
        if let active = familyStore.activeRecord,
           (enrollmentManager.store as? FamilyRecordStore)?.familyId != active.id {
            rebindEnrollmentManager(to: active)
        }
        return enrollmentManager
    }

    /// This phone's identity in the ACTIVE family, via the
    /// guarded accessor. Throws `keysNotLoaded` when no family is
    /// active but the stored manager is still scoped to a
    /// (forgotten) family's store — fail closed rather than ever
    /// returning that family's keys.
    public func activeIdentity() throws -> TinyWebIdentity {
        if familyStore.activeFamilyId == nil,
           enrollmentManager.store is FamilyRecordStore {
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
    public var activeFamilyId: String? { neighborhoodFamilyId ?? familyStore.activeFamilyId }
    public var activeFamily: FamilyRecord? {
        if let neighborhoodFamilyId { return familyStore.record(id: neighborhoodFamilyId) }
        return familyStore.activeRecord
    }
    /// True when any family on this phone is enrolled (the
    /// active one may still be waiting to join).
    public var hasEnrolledFamily: Bool {
        familyStore.hasEnrolledFamily || isEnrolled
    }
    /// The node has no household yet: "Set up a new family" is
    /// the primary action on Join.
    public var isFreshHousehold: Bool { setupStatus?.fresh == true }
    /// The shell route for the current enrollment state. The
    /// pre-enrollment gate appears only when this phone has
    /// zero families (or none enrolled and the active one is
    /// not yet waiting): once any family is enrolled the House
    /// stay up, even while a newly added family waits for
    /// approval in Settings.
    public var shellRoute: AppShellRoute {
        if isEnrolled { return .house }
        if hasEnrolledFamily { return .house }
        if isPending { return .pendingGate }
        return .startGate
    }
    /// True while the full-screen gate (start or pending)
    /// replaces the House.
    public var showsEnrollmentGate: Bool { shellRoute != .house }

    public static func shellRouteForEnrollment(isEnrolled: Bool, isPending: Bool) -> AppShellRoute {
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
        isHelperMembership ? "you help run this house" : nil
    }

    /// Whether the bedroom rooms show for the active family:
    /// the family-config rule, and never for a helper, who has
    /// no bedroom in a house they only help run.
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

    /// This phone's role in the ACTIVE family's roster. For a
    /// clan record that is the clan roster — authorization in
    /// the neighborhood never reads a home roster.
    public var isClanAdmin: Bool { isClanFamily && isFamilyAdmin }

    /// Who may post an announcement in the active space:
    /// household parents at home, clan admins in the clan.
    public var canPostAnnouncement: Bool {
        NeighborhoodPolicy.canPostAnnouncement(
            isClan: isClanFamily, role: myFamilyRole)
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
            users: users, groups: groups, conversations: conversations,
            myPubkeyHex: myPubkeyHex,
            includeBedrooms: !isHelperMembership && !isClanFamily)
    }

    /// True when this member is a household parent: a founder or
    /// super user under the box's flat roles. Used for intercom
    /// publish and matches the node's parent-only rules. Parent
    /// links are ignored by the box and never used here.
    public var iAmHouseholdParent: Bool {
        guard let me = myPubkeyHex else { return false }
        return HouseholdMembers.isParent(memberHex: me, in: familyRoles)
    }

    /// Newest announcement to show on the house home screen, or nil
    /// when there is none or the user dismissed the current one.
    public var houseAnnouncementBanner: NodeAnnouncement? {
        guard let familyId = houseFamilyId else { return nil }
        let dismissed = announcementDismissStore.dismissedAnnouncementId(familyId: familyId)
        return HouseAnnouncements.bannerCandidate(
            announcements: announcements, dismissedId: dismissed)
    }

    /// Every room that can carry a badge for the active family.
    public var allHouseRooms: [HouseRoomID] {
        [.livingRoom, .kitchen, .frontDoor, .utilityRoom, .gameRoom]
            + users.map { HouseRoomID.bedroom($0.pubkey) }
    }

    public func badge(for room: HouseRoomID) -> Int {
        houseBadges[room] ?? 0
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
        let livingSince = houseBadgeStore.lastEntered(familyId: familyId, room: .livingRoom)
        var livingTimestamps: [UInt64] = []
        for group in groups {
            livingTimestamps += HouseBadges.groupTimestamps(
                messages: houseRecentMessages, groupId: group.group_id,
                myPubkeyHex: myPubkeyHex)
        }
        badges[.livingRoom] = HouseBadges.countNew(timestamps: livingTimestamps, since: livingSince)
        let kitchenSince = houseBadgeStore.lastEntered(familyId: familyId, room: .kitchen)
        badges[.kitchen] = HouseBadges.countNew(events: events, since: kitchenSince)
        badges[.frontDoor] = 0
        badges[.utilityRoom] = 0
        badges[.gameRoom] = 0
        houseBadges = badges
    }

    /// Entering a room stamps its last-entered time with now and
    /// recomputes badges, clearing that room's badge.
    public func enterHouseRoom(_ room: HouseRoomID, at date: Date = Date()) {
        guard let familyId = houseFamilyId else { return }
        houseBadgeStore.markEntered(familyId: familyId, room: room, at: date)
        refreshHouseBadges(now: date)
    }

    /// Loads recent messages for badge counting (the threads
    /// themselves still load on entry, as before).
    public func loadHouseRecentMessages() async {
        guard let client = signedClient, let me = myPubkeyHex else { return }
        do {
            houseRecentMessages = try await client.getRecentMessages(
                userPubkeyHex: me, limit: 100)
            refreshHouseBadges()
        } catch {
            // Badges are derived from this list; the threads
            // themselves surface their own errors on entry, so a
            // failed badge fetch is a warning, not an error.
            warningMessage = "Could not load new-message counts. \(FriendlyError.message(for: error))"
            RefreshStepContext.record(error: error, message: warningMessage)
            refreshHouseBadges()
        }
        await refreshMissedNotes()
    }

    // MARK: Missed-call voice notes

    /// Fetches the missed-call notes addressed to me (newest
    /// first). Failures are silent: the room banner simply
    /// shows the plain local missed-call note, with no voice
    /// attachment.
    public func refreshMissedNotes() async {
        guard let client = signedClient else { return }
        do {
            missedNotes = try await client.getMissedNotes()
        } catch {
            Self.callsLog.error("Missed-note fetch failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// The voice note attached to the missed call showing in
    /// this person's room, if the caller left one around the
    /// time of the miss. Matched by caller and time: the
    /// caller posts the note seconds after the call ends,
    /// while my missed mark lands when the ring times out or
    /// I decline, so the window runs either side of the mark.
    public func voiceNote(forPartnerHex partnerHex: String) -> NodeMissedNote? {
        guard let familyId = houseFamilyId,
              let missedAt = missedCallStore.missedAt(familyId: familyId, memberHex: partnerHex)
        else { return nil }
        let mark = UInt64(missedAt.timeIntervalSince1970)
        return missedNotes.first {
            $0.caller_member_pubkey == partnerHex && $0.hasVoice
                && $0.created_at + 300 >= mark && $0.created_at <= mark + 3600
        }
    }

    /// Plays or stops the voice note on a missed-call banner.
    public func toggleVoiceNotePlayback(_ note: NodeMissedNote) {
        if voiceNotePlayer.playingCallId == note.call_id {
            voiceNotePlayer.stop()
            return
        }
        guard let client = signedClient else { return }
        Task {
            do {
                let data = try await client.fetchBlob(blobId: note.voice_blob_id)
                voiceNotePlayer.play(data: data, callId: note.call_id)
            } catch { surface(error) }
        }
    }

    /// Uploads the recording as a blob and posts the signed
    /// missed-call note that carries it. The offer clears
    /// either way; a failure surfaces in plain words.
    public func sendVoiceNote(offer: VoiceNoteOffer, audio: Data, durationSeconds: UInt64) async {
        defer { voiceNoteOffer = nil }
        guard let client = signedClient else { return }
        do {
            let identity = try activeIdentity()
            let blobIdHex = try await client.uploadBlob(audio)
            let bytes = try MissedNotes.buildEnvelope(
                callId: try TinyWebHex.decode(offer.callIdHex),
                calleeMemberPubkey: try TinyWebHex.decode(offer.partnerHex),
                voiceBlobId: try TinyWebHex.decode(blobIdHex),
                voiceDurationSeconds: durationSeconds,
                voiceFormat: "m4a",
                identity: identity
            )
            try await client.submitContent(bytes)
            Self.callsLog.info("Voice note left in a room (call \(String(offer.callIdHex.prefix(8)), privacy: .public))")
        } catch { surface(error) }
    }

    public func dismissVoiceNoteOffer() { voiceNoteOffer = nil }

    public var pairingCode: String? { meta?.code }

    /// Plain-words failure of the last Allow attempt for one
    /// nearby joiner, shown on their row; nil when none.
    public func joinApprovalError(for nearby: NearbyJoiner) -> String? {
        joinApprovalErrors[nearby.pending.approvalKey]
    }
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
    public var hostServices: FeatureHostServices { FeatureHostServices(model: self) }
    public var visibleFeatures: [TinyWebFeature] {
        FeatureRegistry.visibleFeatures(
            config: familyConfig, isEnrolled: hasEnrolledFamily)
    }

    public func userName(forPubkeyHex hex: String) -> String {
        users.first { $0.pubkey == hex }?.username ?? TinyWebHex.short(hex)
    }

    public func showError(_ message: String) { errorMessage = FriendlyError.sanitized(message) }
    public func dismissError() { errorMessage = nil }
    public func dismissWarning() { warningMessage = nil }

    private func surface(_ error: Error) {
        // Store-open failures block the app; they are never a
        // per-action banner over an assumed-empty store.
        if let failure = error as? FamilyStoreOpenException {
            enterStoreFatal(failure)
            return
        }
        // Every path goes through FriendlyError: raw bodies, status
        // codes and Swift descriptions are logged, never shown.
        // The specific good copy below is already plain words.
        if let joinError = error as? ApproveJoinError {
            errorMessage = Self.joinApprovalMessage(joinError)
        } else if let enrollmentError = error as? EnrollmentError, enrollmentError == .missingDeviceCert {
            errorMessage = "Ask to join again to try again."
        } else if let groupError = error as? GroupSessionError, case .sessionRetired = groupError {
            errorMessage = "group keys rotated — press Send again"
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

    /// Game set-out failures name the game and the failure in
    /// plain words (Game Room redesign, Nov 27, 2026), e.g.
    /// "Chess didn't set out — the box didn't answer." All other
    /// failures keep the existing `surface(_:)` wording.
    private func surfaceSetOutError(_ error: Error, gameName: String) {
        let friendly = FriendlyError.message(for: error)
        let reason: String
        switch friendly {
        case FriendlyError.boxNotAnswering:
            reason = "the box didn't answer"
        case FriendlyError.cantReachBox:
            reason = "the family box can't be reached"
        case FriendlyError.notPartOfFamily:
            reason = "this phone isn't part of the family yet"
        case FriendlyError.somethingWentWrong:
            reason = "something went wrong"
        default:
            var text = friendly
            while text.hasSuffix(".") { text.removeLast() }
            if let first = text.first {
                text = first.lowercased() + text.dropFirst()
            }
            reason = text
        }
        errorMessage = "\(gameName) didn't set out — \(reason)."
    }

    /// True while a loader's captured family is still the one on
    /// screen: same generation and same signed client object.
    private func isCurrentFamily(generation: Int, client: TinyWebClient) -> Bool {
        generation == familyGeneration && client === signedClient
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

    private static func joinApprovalMessage(_ error: ApproveJoinError) -> String {
        switch error {
        case .notEnrolled: return "You need to finish joining before you can approve someone else."
        case .codeUnknownOrExpired(let message):
            return FriendlyError.plainServerReason(message) ?? FriendlyError.somethingWentWrong
        case .codeAlreadyUsed: return "They have already joined — nothing left to approve."
        }
    }

    // MARK: Bootstrap + enrollment

    /// Blocks the app on a store-open failure: stops every producer
    /// this model owns (both polls, game poll, parent invite,
    /// presence, location), drops the signed client, and sets the
    /// gate `AppShell` renders full-screen. Technical detail stays
    /// in the log; the screen shows only the blocking message.
    private func enterStoreFatal(_ failure: FamilyStoreOpenException) {
        Self.storeLog.error(
            "family store could not be opened; blocking: \(failure.causeDescription, privacy: .public)")
        cancelPolling()
        stopCallPolling()
        stopGamePolling()
        stopParentInvite()
        stopJoinerPresence()
        stopNearbyPresenceScan()
        locationPublisher.stop()
        signedClient = nil
        voiceNoteOffer = nil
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
        if let active = familyStore.activeRecord {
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
            statusText = "Enrolled."
            buildSignedClient()
            await refreshAll()
            // The launch refresh clears errorMessage on success;
            // a migration failure must survive it to be seen.
            if let migrationError { surfaceMigrationError(migrationError) }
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
            applyLocationSharing()
            startCallPolling()
            // Enrollment now exists: register any token that
            // arrived earlier, and re-register the current one
            // (every launch, every family switch, token change).
            if let hex = voIPPushManager.currentTokenHex ?? pendingPushTokenHex {
                pendingPushTokenHex = hex
                registerPendingPushToken()
            }
        } catch { surface(error) }
    }

    // MARK: Families (switching + registry sync)

    /// The group-session state file for one family, named by the
    /// family's id alone: never by which family was active at launch
    /// or which came first, so ratchet state never leaks between
    /// households and forgetting one never deletes another's.
    private func groupStateFile(for familyId: String) -> URL {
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
                        GroupKeyFileOwner(
                            memberHex: $0.meta.memberPubkey, deviceHex: $0.meta.devicePubkey,
                            stateFileURL: groupStateFile(for: $0.id))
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
        if var record = familyStore.activeRecord {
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
        } else if let nodeURLString = configuration.baseURL?.absoluteString {
            // No box named: a registry record cannot be created
            // without its box (enrollment via a scanned code
            // creates the record instead, with that code's URL).
            let record = FamilyRecord(
                nodeURLString: nodeURLString,
                meta: currentMeta,
                memberSeed: memberSeed,
                deviceSeed: deviceSeed
            )
            do {
                try familyStore.addFamily(record)
            } catch { surface(error) }
        }
    }

    /// FamilyStateManifest, projection half (brief
    /// `briefs/BRIEF-shim-switchforget-ios`): drops everything that
    /// belongs to the family on screen. Every per-family
    /// `@Published` field is assigned its declaration default here
    /// exactly once. Declared keepers are NOT touched:
    /// `enrollmentManager`/`groupSessions`/`signedClient`/`meta`/
    /// `statusText` (rebuilt/re-derived by `activateFamily` right
    /// after this runs), `displayNameDraft`/`deviceLabelDraft`
    /// (setup-form drafts), `selectedFeatureId` (navigation;
    /// `resetEnrollment` resets it explicitly), `locationPreferences`
    /// (device-global opt-in), and `remoteJoin*` (pre-join flow).
    /// Owner-keyed caches (`posterCache`, `wallPhotoImageCache`,
    /// `householdDeviceCache`) are deliberately not wiped: they
    /// survive a switch unreachable under the new family and are
    /// erased on forget (`eraseBlobCaches(forFamilyId:)`).
    /// Engine teardowns below are the existing stop sites, kept
    /// here because this reset is where engines die.
    private func resetPerFamilyProjection() {
        // Engine teardowns: stop them under the OLD family first.
        if callPhase.isActive || activeCallIdHex != nil {
            teardownCall(reason: "family switch")
        }
        teardownGroupCallLocally()
        if gameRoomLobbySession.isJoined {
            Task { await gameRoomLobbySession.leave() }
        }
        voiceNotePlayer.stop()
        cancelTVStandbyAutoOff()
        locationPublisher.stop()
        stopGamePolling()
        parentInviteTask?.cancel(); parentInviteTask = nil
        FamilyStateManifest.deleteBackupTempFile()

        // Per-family projection back to declaration defaults.
        users = []; conversations = []; groups = []; events = []
        rsvpsByEvent = [:]; rsvpErrorsByEvent = [:]; rsvpPostingEventIds = []
        directThread = []; groupThread = []
        selectedPartnerHex = nil; selectedGroupId = nil
        chatPath = []
        housePath = []; houseBadges = [:]; houseRecentMessages = []
        householdMembers = []
        myDevices = []; myDevicesError = nil; isLoadingMyDevices = false
        deviceRevokeError = nil
        backupKeyStatus = nil; backupKeyError = nil; isBackupKeyBusy = false
        pendingBackupFileData = nil; pendingBackupFileURL = nil
        backupRecoveryError = nil; isRecoveringWithBackup = false
        announcements = []; intercomNotice = nil
        chores = []; choresError = nil; choreNotice = nil
        locations = []
        watchItems = []; watchProgress = []
        wallPosts = []; feedComments = [:]; feedCommentErrors = [:]; unseenPhotoCount = 0
        photoWallError = nil; wallPhotoFailedIds = []; isPostingWallPhoto = false
        wallPhotoPostError = nil
        tvState = nil; couchSeats = []; couchChatLines = []; tvNotice = nil
        couchChatCursor = 0
        pendingJoiner = nil; joinApprovalStatus = nil
        knownPendingJoiners = []
        joinApprovalErrors = [:]; approvingJoinerCode = nil
        isCheckingJoin = false
        isPresenceApproving = false
        parentInviteId = nil; parentInvitePayload = nil; parentInviteCreatedAt = nil
        familyConfig = .unrestricted; configWarning = nil
        setupStatus = nil
        entryRoute = nil; scanMessage = nil; settingsScanMessage = nil
        familyRoles = []; familyVisibility = []; familyMonitoring = nil
        familyVisibilityMonitoringEnabled = nil; familyVisibilityNotice = nil
        familyPermissionsError = nil; isLoadingFamilyPermissions = false
        isChangingFamilyMonitoring = false
        monitoringFlagCounts = [:]
        remoteAddEnabled = nil; remoteInviteStatus = nil; remoteInviteWords = nil
        remoteInviteLink = nil; remoteInviteError = nil; isRemoteInviteBusy = false
        syncStatus = nil; syncStatusError = nil
        games = []; openGameIdHex = ""; gameChatLines = []
        neighborhoodMembers = []; neighborhoodMembersError = nil
        neighborhoodMembersNotice = nil; cachedClanConfig = nil
        neighborhoodModels = [:]
        groupCallRostersByGroup = [:]
        groupCallMesh = nil; groupCallGroupId = nil; groupCallMedia = .voice
        groupCallRemoteTracks = [:]; groupCallMinimized = false
        gameRoomLobbyOccupants = []; isInGameRoomLobby = false
        gameRoomLobbyMuted = false
        streetVisit = nil
        streetVisitBusy = false
        streetVisitError = nil
        streetVisitNotice = nil
        hostPendingVisits = []
        reactionsByTarget = [:]; resolvedReactions = []; lastReactionUpdatedAt = [:]
        // Call projection (engines torn down above; defaults are
        // re-asserted so no teardown path can leave stale fields).
        callPhase = .idle; isMuted = false; isSpeakerOn = false; isCameraOn = true
        localVideoTrack = nil; remoteVideoTrack = nil
        missedNotes = []; voiceNoteOffer = nil; isReconnecting = false
        callQuality = .good
        // Presentation / loader state from the old family.
        errorMessage = nil; warningMessage = nil
        loaderErrors = [:]; loaderErrorKinds = [:]; refreshStepErrors = [:]
        isLoading = false; loadingCount = 0
    }

    /// Tears the current session down and builds it for
    /// `record`: new manager over that family's scoped store,
    /// new group sessions over its own state file, box and
    /// signing identity following the record. Synchronous —
    /// `switchFamily(id:)` adds the reload on top.
    private func activateFamily(_ record: FamilyRecord) {
        familyGeneration += 1
        cancelPolling()
        stopJoinerPresence()
        stopNearbyPresenceScan()
        resetPerFamilyProjection()
        // The one rebind: manager, group sessions, configuration
        // and meta all follow `record` together.
        rebindEnrollmentManager(to: record)
        switch record.meta.phase {
        case .enrolled:
            statusText = "Enrolled."
            buildSignedClient()
        case .pending:
            statusText = "Waiting for a parent to let you in…"
        case .keys:
            statusText = "Keys created — begin enrollment to get a pairing code."
        }
    }

    /// Forgets one family on this phone, per family (Settings):
    /// its record — keys and TLS pin included — goes through
    /// `FamilyStore.removeFamily`, and the node-side enrollment
    /// is untouched. Forgetting a family that is not on screen
    /// leaves the active family alone; forgetting the active one
    /// hands over to the first remaining family (or, with none
    /// left, returns to the gate).
    public func forgetFamily(id: String) async {
        guard familyStore.record(id: id) != nil else { return }
        let wasActive = familyStore.activeFamilyId == id
        do {
            try familyStore.removeFamily(id: id)
        } catch { surface(error); return }
        try? FileManager.default.removeItem(at: groupStateFile(for: id))
        // The forgotten family's manifest state dies with its
        // record: invite keys, game secrets, TURN cache and
        // blob-cache entries — whether or not it was on screen.
        FamilyStateManifest.eraseFamilyDurableState(defaults: .standard, familyId: id)
        turnCaches.eraseFamily(id)
        eraseBlobCaches(forFamilyId: id)
        objectWillChange.send()
        guard wasActive else { return }
        if let next = familyStore.activeRecord {
            activateFamily(next)
            switch next.meta.phase {
            case .enrolled:
                await refreshAll()
            case .pending:
                startPolling()
            case .keys:
                break
            }
        } else {
            // No family remains to rebind to: the manager's
            // scoped store lost its record with the removal, so
            // identity access fails closed rather than signing
            // with the forgotten family's keys.
            cancelPolling()
            familyGeneration += 1
            signedClient = nil
            meta = nil
            resetPerFamilyProjection()
            selectedFeatureId = FeatureRegistry.peopleId
            statusText = "Not enrolled yet."
        }
    }

    /// Switches the phone to another family it already holds:
    /// tear down, rebuild for the chosen record, clear
    /// per-family UI state, reload. A pending family resumes
    /// waiting; an enrolled one loads its people and events.
    public func switchFamily(id: String) async {
        guard id != familyStore.activeFamilyId else {
            _ = currentEnrollmentManager()
            return
        }
        guard let record = familyStore.record(id: id) else {
            errorMessage = "That family is no longer on this phone."
            return
        }
        guard !record.isClan else {
            errorMessage = "That neighborhood entry is no longer used. Open it from the home screen."
            return
        }
        // Graceful network leaves while the OLD family's client and
        // identity are still the active ones (manifest brief);
        // local engine teardown happens in the projection reset.
        await leaveEnginesForFamilyChange()
        do {
            try familyStore.setActive(id: id)
        } catch { surface(error); return }
        guard let activeRecord = familyStore.record(id: id) else { return }
        activateFamily(activeRecord)
        switch activeRecord.meta.phase {
        case .enrolled:
            await refreshAll()
        case .pending:
            startPolling()
        case .keys:
            break
        }
    }

    /// Graceful network leaves run before a family switch rebuilds
    /// anything: lobby leave, group-call leave, and the 1:1 end
    /// signal all post through the OLD family's client/identity.
    /// Each branch is a no-op when its engine is idle, so switching
    /// with nothing live changes no behavior. Local teardown
    /// (engines, CallKit) happens synchronously in
    /// `resetPerFamilyProjection`.
    private func leaveEnginesForFamilyChange() async {
        if isInGameRoomLobby {
            await leaveGameRoomLobby()
        }
        if groupCallMesh != nil {
            await leaveGroupCall()
        }
        if callPhase.isActive {
            await sendSignalToPeer(kind: "end")
        }
    }

    // MARK: First-run founder setup

    /// Fetches `GET /setup/status` when Join opens while not
    /// enrolled. A failure is surfaced like every other error and
    /// leaves `setupStatus` nil, so Join falls back to the
    /// existing pairing-code flow.
    public func loadSetupStatus() async {
        guard !isEnrolled else { return }
        do {
            setupStatus = try await currentEnrollmentManager().setupStatus()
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

    /// Submits the "Set up a new family" form. On success the
    /// identity is already persisted as enrolled (see
    /// `EnrollmentManager.setupFounder`) and setup is complete:
    /// the enrolled state takes over at once and the House opens,
    /// with no further step. On failure (e.g. the 409 for an
    /// already-set-up household) the error is surfaced and Join
    /// returns to the join flow.
    public func submitFounderSetup() async {
        let name = displayNameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let label = deviceLabelDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { errorMessage = "Enter your name."; return }
        beginLoading(); defer { endLoading() }
        do {
            let outcome = try await currentEnrollmentManager().setupFounder(
                displayName: name, deviceLabel: AppModel.sanitizedDeviceLabel(label)
            )
            meta = outcome.meta
            syncActiveRecordFromManager()
            // Founding completion makes (or updates) the active
            // record: rebind eagerly through the accessor so the
            // manager on the model is that family's, not the
            // pre-founding one — signed calls use the founder keys
            // in-session, no relaunch needed.
            _ = currentEnrollmentManager()
            statusText = "Enrolled."
            buildSignedClient()
        } catch {
            setupStatus = nil
            surface(error)
        }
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

    /// Builds one `FamilyRecord` from a finished temp-store
    /// flow (fresh keys for the new family, read back whole).
    private func newFamilyRecord(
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
    private func persistHouseholdName(_ name: String?) {
        guard let name, let activeId = familyStore.activeFamilyId,
              var record = familyStore.record(id: activeId),
              record.householdName != name else { return }
        record.householdName = name
        try? familyStore.updateFamily(record)
    }

    /// Caches this phone's membership kind on the active record
    /// so the helper caption survives a switch or relaunch.
    private func persistMyMembershipKind(_ kind: String?) {
        guard let activeId = familyStore.activeFamilyId,
              var record = familyStore.record(id: activeId),
              record.myMembershipKind != kind else { return }
        record.myMembershipKind = kind
        try? familyStore.updateFamily(record)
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
        guard let route = entryRoute else { return }
        let name = displayNameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { errorMessage = "Enter your name."; return }
        let label = Self.currentDeviceLabel()
        beginLoading(); defer { endLoading() }
        switch route {
        case .clanSetup(let nodeURL):
            let primaryString = NeighborhoodFoundingURLs.primaryBase(from: nodeURL.absoluteString)
            guard let primaryURL = URL(string: primaryString) else {
                errorMessage = "That neighborhood address is not valid."
                return
            }
            let hoodBase = nodeURL.absoluteString
            let tempStore = InMemoryEnrollmentStore()
            let tempManager = currentEnrollmentManager().managerForFamily(
                store: tempStore, nodeURL: primaryURL)
            do {
                _ = try tempManager.createIdentity(
                    displayName: name, deviceLabel: label
                )
                // Persist-first, like the setup branch: the staged
                // record (plus its membership row) exists before
                // the box registers anything, and founding runs
                // through the saved family's manager, so the
                // registered identity lands straight in the
                // record's own store.
                let record = try newFamilyRecord(
                    nodeURL: primaryURL, tempStore: tempStore)
                try familyStore.addFamily(record, makeActive: false)
                do {
                    try upsertNeighborhoodMembership(
                        hoodBaseURL: hoodBase,
                        neighborhoodName: nil,
                        dataset: FamilyRecord.hostedDatasetName(forNodeURL: nodeURL),
                        on: record.id)
                    let savedManager = currentEnrollmentManager().managerForFamily(
                        store: familyStore.store(for: record.id), nodeURL: primaryURL)
                    _ = try await savedManager.setupFounder(
                        displayName: name, deviceLabel: label
                    )
                } catch {
                    // Founding failed: the staged record (and its
                    // membership row, which lives on the record)
                    // goes too, so a failure stores nothing.
                    try? familyStore.removeFamily(id: record.id)
                    throw error
                }
                await switchFamily(id: record.id)
                if familyStore.activeFamilyId == record.id {
                    entryRoute = nil
                }
            } catch {
                surface(error)
            }
        case .clanInvite(let nodeURL, let inviteId):
            let primaryString = NeighborhoodFoundingURLs.primaryBase(from: nodeURL.absoluteString)
            guard let primaryURL = URL(string: primaryString) else {
                errorMessage = "That neighborhood address is not valid."
                return
            }
            let hoodBase = nodeURL.absoluteString
            let tempStore = InMemoryEnrollmentStore()
            let tempManager = currentEnrollmentManager().managerForFamily(
                store: tempStore, nodeURL: primaryURL)
            do {
                _ = try tempManager.createIdentity(
                    displayName: name, deviceLabel: label
                )
                let record = try newFamilyRecord(
                    nodeURL: primaryURL, tempStore: tempStore)
                try familyStore.addFamily(record, makeActive: false)
                try upsertNeighborhoodMembership(
                    hoodBaseURL: hoodBase,
                    neighborhoodName: nil,
                    dataset: FamilyRecord.hostedDatasetName(forNodeURL: nodeURL),
                    on: record.id)
                let savedManager = currentEnrollmentManager().managerForFamily(
                    store: familyStore.store(for: record.id), nodeURL: primaryURL)
                _ = try await savedManager.begin(inviteId: inviteId)
                await switchFamily(id: record.id)
                if familyStore.activeFamilyId == record.id {
                    entryRoute = nil
                }
            } catch {
                surface(error)
            }
        case .setup(let nodeURL):
            let tempStore = InMemoryEnrollmentStore()
            let tempManager = currentEnrollmentManager().managerForFamily(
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
                let record = try newFamilyRecord(
                    nodeURL: nodeURL, tempStore: tempStore)
                try familyStore.addFamily(record, makeActive: false)
                do {
                    let savedManager = currentEnrollmentManager().managerForFamily(
                        store: familyStore.store(for: record.id), nodeURL: nodeURL)
                    _ = try await savedManager.setupFounder(
                        displayName: name, deviceLabel: label
                    )
                } catch {
                    // Founding failed: the staged record goes too, so
                    // a failure stores nothing — the throwaway
                    // property the temp-store flow used to give. The
                    // original error surfaces, not the cleanup's.
                    try? familyStore.removeFamily(id: record.id)
                    throw error
                }
                await switchFamily(id: record.id)
                // Clear the route only once the switch actually
                // landed, so a failed switch can be retried from
                // the same scan instead of re-scanning.
                if familyStore.activeFamilyId == record.id {
                    entryRoute = nil
                }
            } catch {
                surface(error)
            }
        case .invite(let nodeURL, let inviteId):
            let tempStore = InMemoryEnrollmentStore()
            let tempManager = currentEnrollmentManager().managerForFamily(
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
                let record = try newFamilyRecord(
                    nodeURL: nodeURL, tempStore: tempStore)
                try familyStore.addFamily(record, makeActive: false)
                let savedManager = currentEnrollmentManager().managerForFamily(
                    store: familyStore.store(for: record.id), nodeURL: nodeURL)
                _ = try await savedManager.begin(inviteId: inviteId)
                await switchFamily(id: record.id)
                if familyStore.activeFamilyId == record.id {
                    entryRoute = nil
                }
            } catch {
                surface(error)
            }
        }
    }

    public func createIdentityAndBegin(inviteId: String? = nil) async {
        let name = displayNameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let label = deviceLabelDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { errorMessage = "Enter your name."; return }
        beginLoading(); defer { endLoading() }
        do {
            let manager = currentEnrollmentManager()
            _ = try manager.createIdentity(
                displayName: name, deviceLabel: AppModel.sanitizedDeviceLabel(label)
            )
            _ = try await manager.begin(inviteId: inviteId)
            meta = try manager.meta()
            syncActiveRecordFromManager()
            // Joining completion rebinds (see submitFounderSetup).
            _ = currentEnrollmentManager()
            statusText = "Waiting for approval…"
            startPolling()
        } catch { surface(error) }
    }

    /// Cancellable polling via EnrollmentManager.pollUntilApproved.
    public func startPolling() {
        // Unconfigured: polling an unnamed box is refused
        // visibly, never spun against an invented host.
        guard configuration.baseURL != nil else {
            errorMessage = TinyWebClientConfiguration.missingBaseURLMessage
            return
        }
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await self.currentEnrollmentManager().pollUntilApproved(
                    intervalSeconds: 2, timeoutSeconds: 600
                )
                if Task.isCancelled { return }
                await self.handleEnrollmentCheck(result, fromPolling: true)
            } catch is CancellationError {
                // Cancelled on reset/new begin: nothing to surface.
            } catch let failure as FamilyStoreOpenException {
                if !Task.isCancelled { self.enterStoreFatal(failure) }
            } catch {
                if !Task.isCancelled { self.surface(error) }
            }
        }
    }

    public func cancelPolling() { pollTask?.cancel(); pollTask = nil }

    public func checkNow() async {
        do {
            let result = try await currentEnrollmentManager().check()
            await handleEnrollmentCheck(result)
        } catch { surface(error) }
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
        guard let code = meta?.code, !code.isEmpty else { return true }
        guard let expiresAt = meta?.expiresAt else { return false }
        return expiresAt <= UInt64(Date().timeIntervalSince1970)
    }

    /// Abandons the pending join request: stops waiting (polling
    /// and the joiner presence advertiser), clears the pending
    /// enrollment from the store, and returns to the entry (scan)
    /// screen. Reuses the existing reset machinery, scoped by the
    /// `isPending` guard so an enrolled family is never touched.
    /// Safe to call when not pending (a no-op then).
    public func abandonPendingJoin() {
        guard isPending else { return }
        cancelPolling()
        stopJoinerPresence()
        resetEnrollment()
    }

    private func handleEnrollmentCheck(
        _ result: EnrollmentCheck, fromPolling: Bool = false
    ) async {
        do { meta = try currentEnrollmentManager().meta() } catch { surface(error) }
        syncActiveRecordFromManager()
        // Approval completion rebinds (see submitFounderSetup):
        // the signed client built below carries this family's
        // keys, never a previous family's.
        _ = currentEnrollmentManager()
        switch result {
        case .approved:
            cancelPolling()
            stopJoinerPresence()
            statusText = "Enrolled."
            buildSignedClient()
            await refreshAll()
        case .pending(let expiresAt):
            statusText = "Waiting for approval… (expires \(Self.formatTime(expiresAt)))"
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

    // MARK: Parent-side join approval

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
        guard configuration.baseURL != nil else {
            parentInviteTask?.cancel()
            parentInviteTask = nil
            errorMessage = TinyWebClientConfiguration.missingBaseURLMessage
            return
        }
        Self.presenceLog.info("Presence parent invite flow starting")
        parentInviteTask?.cancel()
        restorePersistedParentInvite()
        let now = parentInviteNow()
        if let inviteId = parentInviteId, let createdAt = parentInviteCreatedAt,
           isParentInviteFresh(createdAt: createdAt, now: now) {
            Self.presenceLog.info(
                "Presence reusing fresh parent invite id=\(inviteId, privacy: .public)")
            persistParentInvite(id: inviteId, createdAt: createdAt)
        } else {
            let inviteId = EntryCode.makeInviteId()
            Self.presenceLog.info(
                "Presence minting new parent invite id=\(inviteId, privacy: .public)")
            parentInviteId = inviteId
            parentInviteCreatedAt = now
            persistParentInvite(id: inviteId, createdAt: now)
            knownPendingJoiners = []
            joinApprovalErrors = [:]
            pendingJoiner = nil
        }
        if let inviteId = parentInviteId,
           let nodeBase = configuration.baseURL?.absoluteString {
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
        guard let inviteId = parentInviteId else { return }
        isCheckingJoin = true; defer { isCheckingJoin = false }
        do {
            let found = try await currentEnrollmentManager().lookupPendingJoins(inviteId: inviteId)
            Self.presenceLog.info(
                "Presence pending lookup for invite id=\(inviteId, privacy: .public) found=\(found.count)")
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
            enterStoreFatal(failure)
        } catch {
            Self.presenceLog.error(
                "Presence pending lookup failed, will retry: \(error.localizedDescription, privacy: .public)")
            // Keep watching: the next poll retries.
        }
    }

    /// Remembers one pending enrollment so the identity read
    /// over GATT from a nearby phone can be matched to it.
    public func rememberPendingJoiner(_ pending: PendingJoiner) {
        Self.presenceLog.info(
            "Presence remembering pending joiner name=\(pending.displayName, privacy: .public) device=\(pending.deviceLabel, privacy: .public) watched=\(self.knownPendingJoiners.count + 1)")
        knownPendingJoiners.removeAll { $0.approvalKey == pending.approvalKey }
        knownPendingJoiners.append(pending)
        presenceScanner.updateWatchedPending(knownPendingJoiners, inviteId: parentInviteId)
    }

    // MARK: Bluetooth presence-proof joining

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

    /// Joiner side: advertise while the waiting screen is open.
    public func startJoinerPresence() {
        do {
            let identityToken = try currentEnrollmentManager().presenceIdentityToken()
            let displayName = try currentEnrollmentManager().presenceDisplayName()
            let manager = currentEnrollmentManager()
            presenceAdvertiser.start(
                displayName: displayName, identityToken: identityToken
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
        Self.presenceLog.info(
            "Presence parent scan starting watched=\(self.knownPendingJoiners.count) invite=\(self.parentInviteId ?? "none", privacy: .public)")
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
        Self.presenceLog.info("Presence exchange step: fetching challenge")
        let challenge = try await currentEnrollmentManager().presenceChallenge(for: nearby.pending)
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
        _ = try await currentEnrollmentManager().approvePendingJoin(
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
        if role == .superUser, !isFamilyFounder {
            joinApprovalErrors[nearby.pending.approvalKey] =
                "Only the founder can add a super user."
            return
        }
        Self.presenceLog.info(
            "Presence approve started name=\(nearby.pending.displayName, privacy: .public) peripheral=\(nearby.peripheralId.uuidString, privacy: .public)")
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
                    "Presence approve failed name=\(nearby.pending.displayName, privacy: .public): \(error.localizedDescription, privacy: .public)")
                joinApprovalErrors[nearby.pending.approvalKey] = plainPresenceFailure(error)
                return
            }
            Self.presenceLog.info("Presence approve retrying with a fresh challenge")
            do {
                try await presenceApproveAttempt(
                    nearby, role: role, fledglingSponsorMemberPubkey: fledglingSponsorMemberPubkey)
            } catch {
                Self.presenceLog.error(
                    "Presence approve failed after retry name=\(nearby.pending.displayName, privacy: .public): \(error.localizedDescription, privacy: .public)")
                joinApprovalErrors[nearby.pending.approvalKey] = plainPresenceFailure(error)
                return
            }
        }
        Self.presenceLog.info(
            "Presence approve succeeded name=\(nearby.pending.displayName, privacy: .public)")
        joinApprovalErrors[nearby.pending.approvalKey] = nil
        // Approval does not consume the invite: another family
        // member may still join with the same showing.
        knownPendingJoiners.removeAll { $0.approvalKey == nearby.pending.approvalKey }
        if pendingJoiner?.approvalKey == nearby.pending.approvalKey { pendingJoiner = nil }
        joinApprovalStatus =
            "\(nearby.pending.displayName) can now open the app on their \(nearby.pending.deviceLabel)."
        await loadUsers()
        await pushFamilyRosterToNeighborhoods()
    }

    /// Leaves the ACTIVE family on this phone: its record is
    /// forgotten (the node-side enrollment is untouched) and,
    /// when other families remain, the first of them takes
    /// over. With none left the gate returns.
    public func resetEnrollment() {
        cancelPolling()
        stopJoinerPresence()
        stopNearbyPresenceScan()
        stopParentInvite()
        // Capture the removed id and any graceful ends BEFORE the
        // rebuild (FamilyStateManifest brief): ends are signed and
        // submitted under the family being left, from this
        // captured snapshot, never under the next family. The
        // lobby leave needs no snapshot — `LobbySession` captured
        // its client at join — and is launched by the projection
        // reset below.
        let removedFamilyId = familyStore.activeFamilyId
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
        if let leaveEnds {
            Task { await Self.postCapturedFamilyLeaveEnds(leaveEnds) }
        }
        familyGeneration += 1
        signedClient = nil
        meta = nil
        storeFatalMessage = nil
        resetPerFamilyProjection()
        if let removedFamilyId {
            FamilyStateManifest.eraseFamilyDurableState(
                defaults: .standard, familyId: removedFamilyId)
            turnCaches.eraseFamily(removedFamilyId)
            eraseBlobCaches(forFamilyId: removedFamilyId)
        }
        selectedFeatureId = FeatureRegistry.peopleId
        statusText = "Not enrolled yet."
        if let next = familyStore.activeRecord {
            activateFamily(next)
            if next.meta.phase == .enrolled {
                Task { await refreshAll() }
            } else if next.meta.phase == .pending {
                startPolling()
            }
        }
    }

    /// Erases one family's entries from every owner-keyed in-memory
    /// blob cache (forget path; switch keeps them unreachable).
    private func eraseBlobCaches(forFamilyId familyId: String) {
        FamilyStateManifest.eraseBlobCacheEntries(cache: &posterCache, familyId: familyId)
        FamilyStateManifest.eraseBlobCacheEntries(
            cache: &wallPhotoImageCache, familyId: familyId)
        FamilyStateManifest.eraseBlobCacheEntries(
            cache: &householdDeviceCache, familyId: familyId)
    }

    /// End signals captured under the family being left: the 1:1
    /// call (when addressed) and every group pair, each with the
    /// client+identity that owned them at capture time.
    private struct CapturedFamilyLeaveEnds {
        struct End {
            var client: TinyWebClient
            var identity: TinyWebIdentity
            var callId: Data
            var toMember: Data
            var toDevice: Data
        }
        var ends: [End] = []
    }

    private func capturedFamilyLeaveEnds() -> CapturedFamilyLeaveEnds? {
        guard let client = signedClient,
              let identity = try? activeIdentity() else { return nil }
        var snapshot = CapturedFamilyLeaveEnds()
        if callPhase.isActive,
           let activeCallIdHex, let activePeerMemberHex, let activePeerDeviceHex,
           let callId = try? TinyWebHex.decode(activeCallIdHex),
           let toMember = try? TinyWebHex.decode(activePeerMemberHex),
           let toDevice = try? TinyWebHex.decode(activePeerDeviceHex) {
            snapshot.ends.append(CapturedFamilyLeaveEnds.End(
                client: client, identity: identity, callId: callId,
                toMember: toMember, toDevice: toDevice))
        }
        if let mesh = groupCallMesh {
            for pairId in mesh.pairCallIds {
                guard let peer = mesh.peerByPair[pairId],
                      let pairData = try? TinyWebHex.decode(pairId),
                      let memberData = try? TinyWebHex.decode(peer) else { continue }
                let deviceHex = groupCallPeerDeviceHex[pairId]
                    ?? activeFamilyId.flatMap { familyId in
                        householdDeviceCache[FamilyStateManifest.blobCacheKey(
                            familyId: familyId, blobId: peer)]?.first
                    }
                guard let deviceHex,
                      let deviceData = try? TinyWebHex.decode(deviceHex) else { continue }
                snapshot.ends.append(CapturedFamilyLeaveEnds.End(
                    client: client, identity: identity, callId: pairData,
                    toMember: memberData, toDevice: deviceData))
            }
        }
        return snapshot.ends.isEmpty ? nil : snapshot
    }

    /// Posts captured end signals. Failures are logged, never
    /// surfaced: the family is already forgotten locally and the
    /// old box converges without them.
    private static func postCapturedFamilyLeaveEnds(
        _ snapshot: CapturedFamilyLeaveEnds
    ) async {
        for end in snapshot.ends {
            do {
                let bytes = try Calls.buildSignalEnvelope(
                    callId: end.callId, kind: "end",
                    toMemberPubkey: end.toMember, toDevicePubkey: end.toDevice,
                    mediaFingerprint: "", payload: "", identity: end.identity)
                try await end.client.submitCallSignal(bytes)
            } catch {
                Self.callsLog.error(
                    "Family-leave end signal could not be sent: \(error.localizedDescription, privacy: .public)")
            }
        }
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
            await self.loadAnnouncements()
        }
        var parallelSteps: [RefreshStepWork] = [
            RefreshStepWork(name: "People", idempotent: true) { await self.loadUsers() },
            RefreshStepWork(name: "Conversations", idempotent: true) { await self.loadConversations() },
            RefreshStepWork(name: "Groups", idempotent: true) { await self.loadGroups() },
            RefreshStepWork(name: "Events", idempotent: true) { await self.loadEvents() },
            RefreshStepWork(name: "New messages", idempotent: true) { await self.loadHouseRecentMessages() },
        ]
        if let householdStep { parallelSteps.append(householdStep) }
        parallelSteps.append(announcementsStep)
        parallelSteps.append(RefreshStepWork(name: "People & permissions", idempotent: true) { await self.loadFamilyPermissions() })
        parallelSteps.append(RefreshStepWork(name: "Photo wall", idempotent: true) { await self.refreshPhotoPosts() })
        if !inNeighborhoodView {
            // Household operations stay home (Dec 3): no chores,
            // games or locations refresh against the clan dataset.
            parallelSteps.append(RefreshStepWork(name: "Locations", idempotent: true) { await self.loadLocations() })
            parallelSteps.append(RefreshStepWork(name: "Chores", idempotent: true) { await self.loadChores() })
            parallelSteps.append(RefreshStepWork(name: "Games", idempotent: false) { await self.refreshGames() })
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
        if !loaderErrors.isEmpty {
            let entries = loaderErrors.keys.sorted().map { name in
                if let kind = loaderErrorKinds[name] {
                    return "\(name) (\(kind))"
                }
                return name
            }.joined(separator: ", ")
            errorMessage = "Some things could not be loaded: \(entries). Pull to refresh to try again."
        } else {
            errorMessage = nil
        }
        warningMessage = nil
    }

    /// Home-dataset step: the neighborhood view's step list in
    /// `performRefreshAll` omits it, so it never reads the hood
    /// dataset. Its read is authoritative, empty included.
    /// Failure sets a warning and falls back to unrestricted —
    /// features are never hidden on an error.
    public func refreshFamilyConfig() async {
        guard let client = signedClient else { return }
        let generation = familyGeneration
        do {
            let fetched = try await client.fetchFamilyConfig()
            guard isCurrentFamily(generation: generation, client: client) else { return }
            familyConfig = fetched
            persistHouseholdName(fetched.trimmedHouseholdName)
            configWarning = nil
        } catch {
            guard isCurrentFamily(generation: generation, client: client) else { return }
            // Bounded self-heal: a transport/trust failure may be a
            // wrong stored pin. At most one heal attempt per call;
            // if it heals, rebuild the signed client and retry once.
            var healed = false
            if Self.isTransportOrTrustFailure(error) {
                healed = await currentEnrollmentManager().healTlsPinIfRejected()
            }
            if healed {
                buildSignedClient()
                if let retryClient = signedClient,
                   isCurrentFamily(generation: generation, client: retryClient) {
                    do {
                        let retried = try await retryClient.fetchFamilyConfig()
                        guard generation == familyGeneration else { return }
                        familyConfig = retried
                        persistHouseholdName(retried.trimmedHouseholdName)
                        configWarning = nil
                        if !visibleFeatures.contains(where: { $0.id == selectedFeatureId }) {
                            selectedFeatureId = visibleFeatures.first?.id ?? FeatureRegistry.peopleId
                        }
                        return
                    } catch {
                        guard generation == familyGeneration else { return }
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
        // Keep the selected tab valid under the new visibility.
        // The House reads `familyConfig` through FeatureRegistry's
        // House helpers, so this assignment also re-gates its rooms.
        if !visibleFeatures.contains(where: { $0.id == selectedFeatureId }) {
            selectedFeatureId = visibleFeatures.first?.id ?? FeatureRegistry.peopleId
        }
    }

    public func loadUsers() async {
        guard let client = signedClient else { return }
        let generation = familyGeneration
        do {
            let fetched = try await client.getUsers()
            guard isCurrentFamily(generation: generation, client: client) else { return }
            users = fetched
        } catch {
            guard isCurrentFamily(generation: generation, client: client) else { return }
            surface(error)
        }
    }

    /// Loads box sync status for the Utility Room. Failures are
    /// surfaced on the card only — they do not use the global banner.
    public func loadSyncStatus() async {
        guard let client = signedClient else { return }
        let generation = familyGeneration
        do {
            let fetched = try await client.getSyncStatus()
            guard isCurrentFamily(generation: generation, client: client) else { return }
            syncStatus = fetched
            syncStatusError = nil
        } catch {
            guard isCurrentFamily(generation: generation, client: client) else { return }
            syncStatus = nil
            syncStatusError = "Couldn't reach the box to check sync."
        }
    }

    // MARK: People & permissions

    /// This phone's own household role, once roles are loaded.
    public var myFamilyRole: FamilyRole? {
        guard let me = myPubkeyHex else { return nil }
        return FamilyPermissions.role(of: me, in: familyRoles)
    }

    /// This phone's own entry in the roles list.
    public var myFamilyMemberRole: FamilyMemberRole? {
        guard let me = myPubkeyHex else { return nil }
        return FamilyPermissions.entry(for: me, in: familyRoles)
    }

    public var isFamilyAdmin: Bool { myFamilyRole?.isAdmin == true }
    public var isFamilyFounder: Bool { myFamilyRole == .founder }

    /// Household founder pubkey for visit knock signing (visitor side).
    private var visitorHouseholdFounderPubkeyHex: String {
        if let founder = familyRoles.first(where: { $0.role == .founder })?.member {
            return founder
        }
        return myPubkeyHex ?? ""
    }

    /// Host family founder when listing knocks at your door.
    private var hostHouseholdFounderPubkeyHex: String {
        if isFamilyFounder, let me = myPubkeyHex { return me }
        return visitorHouseholdFounderPubkeyHex
    }

    private func refreshHostPendingVisits() async {
        guard isClanFamily, isClanAdmin, let client = signedClient else {
            hostPendingVisits = []
            return
        }
        do {
            let reply = try await client.neighborhoodVisitsByHost(
                hostHouseholdFounderHex: hostHouseholdFounderPubkeyHex)
            hostPendingVisits = reply.visits.filter { $0.status == "pending" }
        } catch {
            hostPendingVisits = []
        }
    }

    public func beginStreetHouseVisit(hostHouseholdFounderHex: String) async {
        streetVisit = nil
        streetVisitError = nil
        guard let house = streetHouse(forFounderPubkey: hostHouseholdFounderHex),
              house.isVisitable else { return }
        await knockOnHouse(hostHouseholdFounderHex: hostHouseholdFounderHex)
    }

    public func knockOnHouse(hostHouseholdFounderHex: String) async {
        guard let client = signedClient,
              let identity = try? activeIdentity(),
              let visitorMember = myPubkeyHex else { return }
        let visitorFounder = visitorHouseholdFounderPubkeyHex
        if hostHouseholdFounderHex.caseInsensitiveCompare(visitorFounder) == .orderedSame { return }
        streetVisitBusy = true
        streetVisitError = nil
        defer { streetVisitBusy = false }
        do {
            let knockedAt = UInt64(Date().timeIntervalSince1970)
            let sig = try NeighborhoodVisitWire.signKnock(
                identity: identity,
                visitorMemberHex: visitorMember,
                visitorHouseholdFounderHex: visitorFounder,
                hostHouseholdFounderHex: hostHouseholdFounderHex,
                knockedAt: knockedAt)
            let body = NeighborhoodVisitWire.knockBody(
                visitorMemberHex: visitorMember,
                visitorHouseholdFounderHex: visitorFounder,
                hostHouseholdFounderHex: hostHouseholdFounderHex,
                knockedAt: knockedAt,
                knockSignatureHex: sig)
            streetVisit = try await client.neighborhoodVisitKnock(body: body)
            streetVisitNotice = nil
        } catch {
            streetVisitError = FriendlyError.message(for: error)
        }
    }

    public func admitHostVisit(_ visit: NeighborhoodGuestVisit) async {
        guard let client = signedClient,
              let identity = try? activeIdentity() else { return }
        streetVisitBusy = true
        streetVisitNotice = nil
        defer { streetVisitBusy = false }
        do {
            let admittedAt = UInt64(Date().timeIntervalSince1970)
            let sig = try NeighborhoodVisitWire.signAdmit(
                identity: identity, visit: visit, admittedAt: admittedAt, expiresAt: nil)
            let body = NeighborhoodVisitWire.admitBody(
                visitId: visit.visit_id, admittedAt: admittedAt,
                admitSignatureHex: sig, expiresAt: nil)
            _ = try await client.neighborhoodVisitAdmit(body: body)
            streetVisitNotice = "Guest admitted for the day."
            await loadNeighborhoodMembers()
        } catch {
            streetVisitNotice = FriendlyError.message(for: error)
        }
    }

    public func denyHostVisit(_ visit: NeighborhoodGuestVisit) async {
        guard let client = signedClient else { return }
        streetVisitBusy = true
        streetVisitNotice = nil
        defer { streetVisitBusy = false }
        do {
            _ = try await client.neighborhoodVisitDeny(visitId: visit.visit_id)
            streetVisitNotice = "Knock declined."
            await loadNeighborhoodMembers()
        } catch {
            streetVisitNotice = FriendlyError.message(for: error)
        }
    }

    /// This phone's own monitoring level, when the box sent it.
    public var myVisibilityLevel: FamilyVisibilityLevel? {
        guard let me = myPubkeyHex else { return nil }
        return FamilyPermissions.visibilityLevel(for: me, in: familyVisibility)
    }

    /// This phone's own visibility row (kid read-only section).
    public var myVisibilitySetting: FamilyVisibilitySetting? {
        guard let me = myPubkeyHex else { return nil }
        return FamilyPermissions.setting(for: me, in: familyVisibility)
    }

    /// Dormancy truth: the visibility responses' own
    /// `monitoring_enabled`, falling back to the monitoring row.
    public var visibilityMonitoringEnabled: Bool {
        familyVisibilityMonitoringEnabled ?? familyMonitoring?.enabled ?? false
    }

    public func visibilityPresentation(for member: String) -> FamilyVisibilityPresentation {
        FamilyPermissions.presentation(
            for: member, in: familyVisibility,
            monitoringEnabled: visibilityMonitoringEnabled)
    }

    /// Loads roles, visibility and household monitoring for the
    /// People & permissions section, atomically: either the whole
    /// fresh trio is published or the previous trio stays, flagged
    /// stale by `familyPermissionsError`.
    public func loadFamilyPermissions() async {
        guard let client = signedClient else { return }
        // Coalesce concurrent callers (Settings view + embedded
        // card): one fetch trio in flight at a time.
        guard !isLoadingFamilyPermissions else { return }
        let generation = familyGeneration
        isLoadingFamilyPermissions = true
        defer { isLoadingFamilyPermissions = false }
        // Atomic: fetch all three into locals and publish them
        // together only when every fetch succeeded, so the pickers
        // never pair roles from one time with visibility from
        // another. On any failure the previous trio stays, flagged
        // stale by `familyPermissionsError` (views disable actions
        // while it is set).
        var firstError: String?
        var firstErrorObject: Error?
        var fetchedRoles: [FamilyMemberRole]?
        var fetchedVisibility: [FamilyVisibilitySetting]?
        var fetchedVisibilityMonitoringEnabled: Bool?
        var fetchedMonitoring: FamilyMonitoring?
        do { fetchedRoles = try await client.getFamilyRoles() } catch {
            if firstError == nil { firstError = FriendlyError.message(for: error) }
            if firstErrorObject == nil { firstErrorObject = error }
        }
        if isClanFamily {
            // Clan: roster only. No visibility/monitoring fetch —
            // there are no monitoring concepts in the neighborhood,
            // and a home visibility level never leaks in here (the
            // Dec 9 carry rule lives in NeighborhoodPolicy).
            guard isCurrentFamily(generation: generation, client: client) else { return }
            if let firstError {
                familyPermissionsError = firstError
                if let firstErrorObject {
                    RefreshStepContext.record(error: firstErrorObject, message: nil)
                }
                return
            }
            if let fetchedRoles {
                familyRoles = fetchedRoles
                familyVisibility = []
                familyMonitoring = nil
                familyVisibilityMonitoringEnabled = nil
                // The membership kind on the family record is the
                // FAMILY roster's answer; never written from here.
            }
            familyPermissionsError = nil
            return
        }
        do {
            // Admins list every setting; anyone else may only
            // read their own via the box's `?member=` form (a bare
            // list from a non-admin is 403).
            if isFamilyAdmin {
                let reply = try await client.getFamilyVisibilityResponse()
                fetchedVisibility = reply.settings
                fetchedVisibilityMonitoringEnabled = reply.monitoringEnabled
            } else if let me = myPubkeyHex {
                let reply = try await client.getMyFamilyVisibility(member: me)
                fetchedVisibility = reply.settings
                fetchedVisibilityMonitoringEnabled = reply.monitoringEnabled
            }
        } catch {
            if firstError == nil { firstError = FriendlyError.message(for: error) }
            if firstErrorObject == nil { firstErrorObject = error }
        }
        do { fetchedMonitoring = try await client.getFamilyMonitoring() } catch {
            if firstError == nil { firstError = FriendlyError.message(for: error) }
            if firstErrorObject == nil { firstErrorObject = error }
        }
        guard isCurrentFamily(generation: generation, client: client) else { return }
        if let firstError {
            familyPermissionsError = firstError
            if let firstErrorObject {
                RefreshStepContext.record(error: firstErrorObject, message: nil)
            }
            return
        }
        if let fetchedRoles, let fetchedVisibility, let fetchedMonitoring {
            familyRoles = fetchedRoles
            familyVisibility = fetchedVisibility
            familyMonitoring = fetchedMonitoring
            familyVisibilityMonitoringEnabled = fetchedVisibilityMonitoringEnabled
            persistMyMembershipKind(myFamilyMemberRole?.membershipKind)
        }
        familyPermissionsError = nil
    }

    /// A box refusal of a visibility write: the master-off 403
    /// becomes the plain dormant note; anything else is an error.
    private func surfaceVisibilityRefusal(_ error: Error) {
        let message = FriendlyError.message(for: error)
        if message == "Monitoring is disabled" {
            familyVisibilityNotice = FamilyVisibilityPresentation.dormantNote
            familyPermissionsError = nil
        } else {
            familyPermissionsError = message
        }
    }

    private func applyVisibilityWrite(_ result: FamilyVisibilityWriteResult) {
        guard let index = familyVisibility.firstIndex(where: {
            $0.member.caseInsensitiveCompare(result.memberPubkey) == .orderedSame
        }) else { return }
        familyVisibility[index].level = result.level
        familyVisibility[index].monitored = result.monitored
    }

    /// Sets a member's role, then re-fetches so the screen shows
    /// the box's state, not just the local pick.
    public func setFamilyRole(
        member: String, role: FamilyRole,
        fledglingSponsorMemberPubkey: String? = nil
    ) async {
        guard let client = signedClient else { return }
        familyPermissionsError = nil
        do {
            try await client.setFamilyRole(
                member: member, role: role,
                fledglingSponsorMemberPubkey: fledglingSponsorMemberPubkey)
        } catch {
            familyPermissionsError = FriendlyError.message(for: error)
            return
        }
        await loadFamilyPermissions()
        await pushFamilyRosterToNeighborhoods()
    }

    /// Sets a member's visibility level (omits `monitored`, so
    /// the box keeps the switch), then re-reads the stored state.
    public func setFamilyVisibility(member: String, level: FamilyVisibilityLevel) async {
        guard let client = signedClient else { return }
        familyPermissionsError = nil
        familyVisibilityNotice = nil
        do {
            let written = try await client.setFamilyVisibility(
                member: member, level: level, monitored: nil)
            applyVisibilityWrite(written)
        } catch {
            surfaceVisibilityRefusal(error)
            return
        }
        await loadFamilyPermissions()
    }

    /// Flips a kid's Monitored switch: the PUT carries the kid's
    /// current stored level with the new switch value, then the
    /// confirmed stored state is re-read.
    public func setFamilyMonitored(member: String, monitored: Bool) async {
        guard let client = signedClient else { return }
        guard let current = FamilyPermissions.storedVisibilityLevel(
            for: member, in: familyVisibility) else {
            familyPermissionsError = "That person's settings have not loaded yet."
            return
        }
        familyPermissionsError = nil
        familyVisibilityNotice = nil
        do {
            let written = try await client.setFamilyVisibility(
                member: member, level: current, monitored: monitored)
            applyVisibilityWrite(written)
        } catch {
            surfaceVisibilityRefusal(error)
            return
        }
        await loadFamilyPermissions()
    }

    /// Turns household monitoring on or off (founder only on the
    /// box), then re-fetches.
    public func setFamilyMonitoring(enabled: Bool) async {
        guard let client = signedClient else { return }
        // Serialize toggle writes: a flip while one is in flight
        // is dropped rather than racing a second concurrent PUT.
        guard !isChangingFamilyMonitoring else { return }
        guard enabled != (familyMonitoring?.enabled ?? false) else { return }
        isChangingFamilyMonitoring = true
        defer { isChangingFamilyMonitoring = false }
        familyPermissionsError = nil
        do {
            try await client.setFamilyMonitoring(enabled: enabled)
        } catch {
            familyPermissionsError = FriendlyError.message(for: error)
            return
        }
        await loadFamilyPermissions()
    }

    // MARK: Remote invites

    /// Box refusal text verbatim when it is a node error, else plain words.
    static func remoteBoxMessage(for error: Error) -> String {
        if let clientError = error as? TinyWebClientError {
            if case .node(_, let message) = clientError {
                let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
            if let status = clientError.status, status == 409 {
                return FriendlyError.message(for: error)
            }
        }
        return FriendlyError.message(for: error)
    }

    public func loadRemoteInviteState() async {
        guard isFamilyFounder, let client = signedClient else { return }
        isRemoteInviteBusy = true; defer { isRemoteInviteBusy = false }
        remoteInviteError = nil
        do { remoteAddEnabled = try await client.getRemoteAdd().enabled }
        catch { remoteInviteError = Self.remoteBoxMessage(for: error); return }
        await refreshRemoteInviteStatus()
    }

    public func refreshRemoteInviteStatus() async {
        guard let client = signedClient else { return }
        do {
            let status = try await client.getRemoteInviteStatus()
            remoteInviteStatus = status.hasInvite ? status : nil
            if let status = remoteInviteStatus, let sealed = status.sealed_payload,
               let inviteId = status.invite_id,
               let nodeBase = configuration.baseURL?.absoluteString {
                remoteInviteLink = RemoteInviteLinkCodec.buildLink(
                    nodeBase: nodeBase,
                    inviteId: inviteId, sealedPayload: sealed)
            }
        } catch let error as TinyWebClientError where error.status == 404 {
            remoteInviteStatus = nil
        } catch {
            // A status refresh failure keeps the last known card.
            if remoteInviteStatus == nil {
                remoteInviteError = Self.remoteBoxMessage(for: error)
            }
        }
    }

    public func setRemoteAdd(enabled: Bool) async {
        guard let client = signedClient else { return }
        isRemoteInviteBusy = true; defer { isRemoteInviteBusy = false }
        remoteInviteError = nil
        do {
            try await client.setRemoteAdd(enabled: enabled)
            remoteAddEnabled = enabled
        } catch { remoteInviteError = Self.remoteBoxMessage(for: error) }
    }

    public func createRemoteInvite(
        role: FamilyRole, kind: RemoteInviteKind, sponsorHex: String?
    ) async {
        guard let client = signedClient, let me = myPubkeyHex else { return }
        if role == .fledgling, (sponsorHex ?? "").isEmpty {
            remoteInviteError = "Pick a sponsor for the fledgling first."
            return
        }
        isRemoteInviteBusy = true; defer { isRemoteInviteBusy = false }
        remoteInviteError = nil
        do {
            let identity = try activeIdentity()
            let inviteId = try RemoteInviteCrypto.makeInviteId()
            let inviteIdHex = inviteId.twHex
            let words = RemoteInviteWords.pickThree()
            guard words.count == 3 else {
                remoteInviteError = "The word list is missing. Reinstall the app and try again."
                return
            }
            let normalized = RemoteInviteWords.normalize(words: words)
            let wordKey = RemoteInviteCrypto.wordKey(inviteId: inviteId, normalizedWords: normalized)
            let verifier = RemoteInviteCrypto.verifierHash(wordKey: wordKey)
            let householdId = activeFamilyId ?? me
            let sponsor = role == .fledgling ? (sponsorHex ?? "") : me
            guard let sponsorData = try? TinyWebHex.decode(sponsor), sponsorData.count == 32 else {
                remoteInviteError = "The sponsor is not valid. Pick a sponsor from the list."
                return
            }
            let expiresAt = UInt64(Date().timeIntervalSince1970) + RemoteInviteCrypto.expirySeconds
            let digest = try RemoteInviteCrypto.founderDigest(
                inviteId: inviteId, role: role, sponsorPubkey: sponsorData,
                kind: kind, householdId: householdId,
                expiresAt: expiresAt, verifierHash: verifier)
            let signature = try SodiumKit.signDetached(
                message: digest, secretKey: identity.member.secretKey)
            let payload = RemoteSealedPayload(
                invite_id: inviteIdHex, household_id: householdId,
                role: role.rawValue, membership_kind: kind.rawValue,
                sponsor: sponsor, issuer: me,
                expires_at: expiresAt, signature: signature.twHex)
            let sealed = try RemoteInviteCrypto.seal(payload: payload, wordKey: wordKey)
            let body = RemoteInviteIssueBody(
                invite_id: inviteIdHex, role: role.rawValue,
                membership_kind: kind.rawValue,
                fledgling_sponsor_member_pubkey: role == .fledgling ? sponsor : nil,
                expires_at: expiresAt, signature: signature.twHex,
                household_id: householdId, verifier_hash: verifier.twHex,
                sealed_payload: sealed)
            try await client.issueRemoteInvite(body)
            remoteInviteWords = words
            if let nodeBase = configuration.baseURL?.absoluteString {
                remoteInviteLink = RemoteInviteLinkCodec.buildLink(
                    nodeBase: nodeBase,
                    inviteId: inviteIdHex, sealedPayload: sealed)
            }
            remoteInviteStatus = RemoteInviteStatus(
                invite_id: inviteIdHex, role: role.rawValue,
                membership_kind: kind.rawValue, sponsor: sponsor, issuer: me,
                household_id: householdId, expires_at: expiresAt,
                failed_attempts: 0, failed_attempts_max: 5,
                sealed_payload: sealed)
        } catch let error as TinyWebClientError where error.status == 409 {
            remoteInviteError = Self.remoteBoxMessage(for: error)
            await refreshRemoteInviteStatus()
        } catch {
            remoteInviteError = Self.remoteBoxMessage(for: error)
        }
    }

    public func cancelRemoteInvite() async {
        guard let client = signedClient,
              let inviteId = remoteInviteStatus?.invite_id else { return }
        isRemoteInviteBusy = true; defer { isRemoteInviteBusy = false }
        remoteInviteError = nil
        do {
            try await client.cancelRemoteInvite(inviteId: inviteId)
            remoteInviteStatus = nil
            remoteInviteLink = nil
            remoteInviteWords = nil
        } catch { remoteInviteError = Self.remoteBoxMessage(for: error) }
    }

    public func hideRemoteInviteWords() { remoteInviteWords = nil }

    // MARK: Neighborhood founding

    public var frontDoorInboxViewModel: FrontDoorInboxViewModel {
        FrontDoorInboxViewModel.make(
            isFamilyFounder: isFamilyFounder && !isClanFamily,
            inbox: frontDoorInbox)
    }

    /// Invite tools at the Front Door. Neighborhood invites check
    /// neighborhood founder status only (Williams ruling, Dec 15):
    /// family founder status must not matter, so the home side only
    /// requires a neighborhood record; the send itself enforces the
    /// neighborhood founder key on the clan config.
    public var showsNeighborhoodInviteTools: Bool {
        if isClanFamily { return isNeighborhoodFounder }
        return hasNeighborhoodMembership
    }

    /// True when this phone is the neighborhood founder for the
    /// neighborhood on screen (or the first membership at home).
    public var isNeighborhoodFounder: Bool {
        guard let me = myPubkeyHex else { return false }
        guard isClanFamily || hasNeighborhoodMembership else { return false }
        if let config = cachedClanConfig, config.neighborhood_founder_pubkey == me { return true }
        return neighborhoodMembers.contains {
            $0.household_founder_pubkey == me && $0.neighborhood_founder_pubkey == me
                && ($0.status == "active" || $0.status == "pending")
        }
    }

    public var canWithdrawFromNeighborhood: Bool {
        guard isClanFamily, isFamilyFounder, let me = myPubkeyHex else { return false }
        return neighborhoodMembers.contains {
            $0.household_founder_pubkey == me && $0.status == "active"
        }
    }

    /// Published so the Street redraws when the clan config lands
    /// after the roster in `loadNeighborhoodMembers()`: without a
    /// change notice the first paint keeps the stale title and can
    /// miss the founding mark until a later reload.
    @Published public private(set) var cachedClanConfig: ClanConfig?

    /// Neighborhood name from the loaded clan config, if any.
    public var neighborhoodName: String? { cachedClanConfig?.neighborhood_name }

    /// Houses on the Street: the neighborhood roster mapped by
    /// `StreetViewModel` (active families, founding and your own
    /// house marked). Empty outside a neighborhood.
    public var streetHouses: [StreetHouse] {
        guard isClanFamily else { return [] }
        return StreetViewModel.houses(
            members: neighborhoodMembers, clanConfig: cachedClanConfig,
            myPubkeyHex: myPubkeyHex)
    }

    public func streetHouse(forFounderPubkey pubkey: String) -> StreetHouse? {
        StreetViewModel.house(forFounderPubkey: pubkey, in: streetHouses)
    }

    public func loadFrontDoorInbox() async {
        guard isFamilyFounder, !isClanFamily else {
            frontDoorInbox = nil
            frontDoorInboxError = nil
            return
        }
        guard let client = try? primarySignedClient() else { return }
        isFoundingBusy = true
        defer { isFoundingBusy = false }
        foundingError = nil
        frontDoorInboxError = nil
        do {
            frontDoorInbox = try await client.getFrontDoorInbox()
        } catch {
            frontDoorInbox = nil
            frontDoorInboxError = Self.foundingBoxMessage(for: error)
        }
    }

    public func loadNeighborhoodMembers() async {
        // A neighborhood model loads its own neighborhood; the
        // family model loads its first membership, for the invite
        // tools at the family's Front Door.
        guard let membership = neighborhood
            ?? activeFamilyNeighborhoodMemberships.first else {
            neighborhoodMembers = []
            hostPendingVisits = []
            return
        }
        guard let client = try? signedClient(baseURLString: membership.hoodBaseURLString) else {
            neighborhoodMembers = []
            hostPendingVisits = []
            return
        }
        neighborhoodMembersError = nil
        do {
            let reply = try await client.getNeighborhoodMembers()
            let clanReply = try await client.getNeighborhoodClan()
            // Reconcile: both box answers arrived, so a box that
            // reports no neighborhood — or a member list without
            // this family on it — proves the local record is stale.
            // A failed load never reaches this check, so an
            // unreachable box can never wipe the phone's record.
            // Consult both rosters the box sent: the clan reply
            // carries its own member list, and either one showing
            // this family (or both being empty while a config is
            // present, e.g. mid-founding) proves the record live.
            if NeighborhoodStaleCheck.shouldForgetNeighborhood(
                clanConfig: clanReply.clan_config,
                members: reply.members + (clanReply.members ?? []),
                myHouseholdFounderPubkey: myPubkeyHex),
               let homeId = activeFamilyId {
                await removeLocalNeighborhoodMembership(
                    membership: membership,
                    familyId: homeId,
                    notice: "That neighborhood is no longer on your box, so it has been removed from this phone. You can start a new neighborhood or join one again from the Front Door.")
                return
            }
            neighborhoodMembers = reply.members.isEmpty
                ? (clanReply.members ?? reply.members) : reply.members
            if let clan = clanReply.clan_config {
                cachedClanConfig = clan
            }
            await refreshHostPendingVisits()
        } catch {
            neighborhoodMembersError = Self.foundingBoxMessage(for: error)
        }
    }

    /// True whenever a neighborhood is on screen: the local-forget
    /// action is offered for every neighborhood this phone displays,
    /// never gated on the box member list or box founder status —
    /// that gating is exactly what stranded a stale neighborhood.
    public var canForgetNeighborhoodLocally: Bool { isClanFamily }

    /// Local-forget button wording: the neighborhood founder sees
    /// the dissolve wording; the local behavior is identical.
    public var forgetNeighborhoodButtonTitle: String {
        isNeighborhoodFounder
            ? "Dissolve neighborhood"
            : "Delete this neighborhood from this phone"
    }

    /// Deletes the neighborhood from this phone only. The local
    /// record and every cached neighborhood surface go first, with
    /// no server round-trip; the best-effort server call
    /// (`POST /neighborhood/withdraw`, captured before the removal)
    /// fires afterwards and its failure is ignored — it can never
    /// block or roll back the local forget. `serverCall` is a test
    /// seam for that best-effort call.
    public func forgetNeighborhoodLocally(
        serverCall: (() async throws -> Void)? = nil
    ) async {
        guard let membership = neighborhood
            ?? activeFamilyNeighborhoodMemberships.first,
              let homeId = activeFamilyId else { return }
        let name = cachedClanConfig?.neighborhood_name ?? membership.neighborhoodName
        let bestEffort: () async -> Void
        if let serverCall {
            bestEffort = { try? await serverCall() }
        } else if let hood = try? signedClient(baseURLString: membership.hoodBaseURLString),
                  let me = myPubkeyHex,
                  let identity = try? currentEnrollmentManager().identity(),
                  let founder = cachedClanConfig?.neighborhood_founder_pubkey
                    ?? neighborhoodMembers.first?.neighborhood_founder_pubkey {
            bestEffort = {
                let removedAt = UInt64(Date().timeIntervalSince1970)
                guard let sig = try? NeighborhoodFoundingCrypto.withdrawSignature(
                    neighborhoodFounderHex: founder,
                    householdFounderHex: me,
                    removedAt: removedAt,
                    signer: identity) else { return }
                _ = try? await hood.withdrawNeighborhoodMember(
                    neighborhoodFounderPubkey: founder,
                    householdFounderPubkey: me,
                    removedAt: removedAt,
                    signature: sig)
            }
        } else {
            bestEffort = {}
        }
        let notice = name.map {
            "“\($0)” has been removed from this phone. You can start a new neighborhood or join one again from the Front Door."
        } ?? "The neighborhood has been removed from this phone. You can start a new neighborhood or join one again from the Front Door."
        await removeLocalNeighborhoodMembership(
            membership: membership, familyId: homeId, notice: notice)
        await bestEffort()
    }

    /// Removes one neighborhood membership from a home family, its
    /// model and the family's cached copy of it. Always runs on the
    /// family model, the one writer of the record and the path. The
    /// family's own data was never touched, so nothing reloads.
    private func removeLocalNeighborhoodMembership(
        membership: NeighborhoodMembership, familyId: String, notice: String
    ) async {
        if isClanFamily {
            await home?.removeLocalNeighborhoodMembership(
                membership: membership, familyId: familyId, notice: notice)
            return
        }
        if var record = familyStore.record(id: familyId) {
            record.neighborhoodMemberships.removeAll {
                $0.hoodBaseURLString == membership.hoodBaseURLString
            }
            do {
                try familyStore.updateFamily(record)
            } catch { surface(error); return }
        }
        // The answer may land after a switch: the record above is
        // the right one, but the screen is another family's now.
        guard familyId == activeFamilyId else { return }
        neighborhoodModels.removeValue(forKey: membership.hoodBaseURLString)
        neighborhoodMembers = []
        neighborhoodMembersError = nil
        neighborhoodMembersNotice = nil
        cachedClanConfig = nil
        housePath = []
        foundingError = nil
        foundingNotice = notice
    }

    private func upsertNeighborhoodMembership(
        hoodBaseURL: String,
        neighborhoodName: String?,
        dataset: String?,
        on familyId: String
    ) throws {
        guard var record = familyStore.record(id: familyId) else { return }
        let entry = NeighborhoodMembership(
            hoodBaseURLString: hoodBaseURL,
            neighborhoodName: neighborhoodName,
            datasetName: dataset)
        if let index = record.neighborhoodMemberships.firstIndex(where: {
            $0.hoodBaseURLString == hoodBaseURL
        }) {
            record.neighborhoodMemberships[index] = entry
        } else {
            record.neighborhoodMemberships.append(entry)
        }
        try familyStore.updateFamily(record)
    }

    /// Found a neighborhood. When the family has no name on the box
    /// yet, `familyName` is the name the founder typed right on the
    /// founding screen: it is saved to the box first
    /// (`POST /household/config`), and founding only proceeds with
    /// the saved name. A save failure stops founding and shows the
    /// box's reason — founding never dead-ends on an unnamed family.
    public func foundNeighborhood(named rawName: String, familyName inlineFamilyName: String? = nil) async {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            foundingError = "Enter a neighborhood name."
            return
        }
        guard isFamilyFounder, !isClanFamily else {
            foundingError = "Only a family founder can start a neighborhood from the front door."
            return
        }
        guard let home = activeFamily else {
            foundingError = "Your family is unavailable, so the neighborhood cannot be started."
            return
        }
        let household: String
        switch FoundingNamePlan.plan(
            currentHouseholdName: familyConfig.householdName,
            inlineFamilyName: inlineFamilyName) {
        case .foundWithSavedName(let saved):
            household = saved
        case .saveThenFound(let newName):
            guard let saver = try? primarySignedClient() else {
                foundingError = "Could not reach your box to save your family name."
                return
            }
            isFoundingBusy = true
            foundingError = nil
            foundingNotice = nil
            do {
                let saved = try await saver.setHouseholdName(newName)
                familyConfig = saved
                persistHouseholdName(saved.trimmedHouseholdName)
                household = saved.trimmedHouseholdName ?? newName
            } catch {
                isFoundingBusy = false
                foundingError = "Could not save your family name: \(Self.foundingBoxMessage(for: error))"
                return
            }
        case .refuseEmptyFamilyName:
            foundingError = "Give your family a name below, then found the neighborhood."
            return
        case .refuseFamilyNameTooLong:
            foundingError = "That family name is too long. Keep it to \(HouseholdNameRules.maxLength) characters or fewer."
            return
        }
        isFoundingBusy = true
        defer { isFoundingBusy = false }
        foundingError = nil
        foundingNotice = nil
        do {
            let identity = try currentEnrollmentManager().identity()
            let hoodBase = NeighborhoodFoundingURLs.hoodBase(from: home.nodeURLString)
            let hoodClient = try signedClient(baseURLString: hoodBase)
            let foundedAt = UInt64(Date().timeIntervalSince1970)
            let sigs = try NeighborhoodFoundingCrypto.clanFoundSignatures(
                identity: identity,
                neighborhoodName: name,
                foundingHouseholdName: household,
                foundedAt: foundedAt)
            let reply = try await hoodClient.foundNeighborhood(
                neighborhoodName: name,
                householdId: identity.memberPubkeyHex,
                foundingHouseholdName: household,
                foundedAt: foundedAt,
                signature: sigs.found,
                admitSignature: sigs.admit,
                acceptSignature: sigs.accept)
            if let serverError = reply.error {
                foundingError = serverError
                return
            }
            guard reply.clan_config != nil else {
                foundingError = "The box did not confirm the neighborhood was created."
                return
            }
            try upsertNeighborhoodMembership(
                hoodBaseURL: hoodBase,
                neighborhoodName: name,
                dataset: NeighborhoodFoundingURLs.defaultDatasetName,
                on: home.id)
            foundingNotice = "“\(name)” is ready."
            await loadNeighborhoodMembers()
        } catch {
            foundingError = Self.foundingBoxMessage(for: error)
        }
    }

    public func inviteFamilyToNeighborhood(
        targetBoxURL rawTarget: String
    ) async {
        let target = NeighborhoodFoundingURLs.normalizeBoxURL(rawTarget)
        guard !target.isEmpty else {
            foundingError = "Enter the other family’s box address."
            return
        }
        // Neighborhood founder status only (Williams ruling,
        // Dec 15): family founder status must not gate an invite.
        // The one gate is the neighborhood founder key check on
        // the clan config below ("Only the neighborhood founder
        // can send invites.").
        guard let identity = try? currentEnrollmentManager().identity(),
              let me = myPubkeyHex else {
            foundingError = "Your founder identity is unavailable, so the invite cannot be sent."
            return
        }
        // Box URL only (Williams decision, Dec 15, 2026):
        // neighborhood invites ask for the family's box URL and
        // nothing else. There is no name or founder-key entry:
        // the target box says who the family is when it answers.
        // Derive the hood base the same way founding does, for both
        // entry points (home Front Door and clan roster). Using the
        // active family's URL verbatim posts hood calls to the
        // primary dataset when starting from home.
        let dataset = (neighborhood ?? activeFamily?.neighborhoodMemberships.first)?.datasetName
            ?? activeFamily?.hostedDatasetName
            ?? NeighborhoodFoundingURLs.defaultDatasetName
        let hoodBase = activeFamily.map {
            NeighborhoodFoundingURLs.hoodBase(from: $0.nodeURLString, dataset: dataset)
        } ?? NeighborhoodFoundingURLs.hoodBase(
            from: families.first(where: { $0.kind == .home })?.nodeURLString ?? "",
            dataset: dataset)
        let primaryBase = NeighborhoodFoundingURLs.primaryBase(from: hoodBase)
        let foundingBox = primaryBase
        guard let hoodClient = try? signedClient(baseURLString: hoodBase),
              let primaryClient = try? signedClient(baseURLString: foundingBox) else {
            foundingError = "Could not reach your box."
            return
        }
        isFoundingBusy = true
        defer { isFoundingBusy = false }
        foundingError = nil
        foundingNotice = nil
        lastInviteTransportMessage = nil
        foundingInviteWords = nil
        foundingInviteLink = nil
        do {
            let clan = try await hoodClient.getNeighborhoodClan()
            guard let config = clan.clan_config else {
                foundingError = "Found a neighborhood on your box first."
                return
            }
            guard config.neighborhood_founder_pubkey == me else {
                foundingError = "Only the neighborhood founder can send invites."
                return
            }
            cachedClanConfig = config
            let members: [NeighborhoodMemberRow]
            if let clanMembers = clan.members {
                members = clanMembers
            } else {
                members = try await hoodClient.getNeighborhoodMembers().members
            }
            let memberFamilies = members
                .filter { $0.status == "active" || $0.status == "pending" }
                .map {
                    NeighborhoodMemberFamily(
                        household_founder_pubkey: $0.household_founder_pubkey,
                        household_name: $0.household_name)
                }
            let now = UInt64(Date().timeIntervalSince1970)
            let built = try NeighborhoodInviteBuilder.build(
                identity: identity,
                neighborhoodName: config.neighborhood_name,
                neighborhoodDataset: dataset,
                foundingBoxURL: foundingBox,
                targetBoxURL: target,
                memberFamilies: memberFamilies,
                now: now)
            let inviteReply = try await primaryClient.issueNeighborhoodInvite(body: built.body)
            if let err = inviteReply.error {
                foundingError = err
                return
            }
            foundingNotice = "Invite sent to \(target)."
            if inviteReply.transport == "direct", inviteReply.delivered == true {
                lastInviteTransportMessage =
                    "Delivered to their Front Door inbox. They can accept or decline there."
                foundingNotice = (foundingNotice ?? "") + " " + (lastInviteTransportMessage ?? "")
            } else {
                foundingInviteWords = built.words
                foundingInviteLink = built.link
                lastInviteTransportMessage =
                    "Could not deliver directly. Share the link and three words below."
            }
            await loadFrontDoorInbox()
            await loadNeighborhoodMembers()
        } catch {
            foundingError = Self.foundingBoxMessage(for: error)
        }
    }

    public func acceptFrontDoorInvite(_ invite: FrontDoorInvite) async {
        guard isFamilyFounder, let me = myPubkeyHex else {
            foundingError = "Only the invited family founder can accept."
            return
        }
        guard let invitedName = invite.invited_household_name,
              !invitedName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            foundingError = "This invitation does not name your household, so it cannot be accepted."
            return
        }
        guard let client = try? primarySignedClient(),
              let identity = try? currentEnrollmentManager().identity() else {
            foundingError = "Your founder identity or box connection is unavailable, so the invite cannot be accepted."
            return
        }
        isFoundingBusy = true
        defer { isFoundingBusy = false }
        foundingError = nil
        do {
            let acceptedAt = UInt64(Date().timeIntervalSince1970)
            let acceptSig = try NeighborhoodFoundingCrypto.acceptSignature(
                neighborhoodFounderHex: invite.neighborhood_founder_pubkey,
                householdFounderHex: me,
                householdName: invitedName,
                acceptedAt: acceptedAt,
                signer: identity)
            let reply = try await client.acceptFrontDoorInbox(
                inviteId: invite.invite_id,
                acceptedAt: acceptedAt,
                acceptSignature: acceptSig)
            if let err = reply.error {
                foundingError = err
                return
            }
            let hoodDataset = invite.neighborhood_dataset
                .flatMap { $0.isEmpty ? nil : $0 }
                ?? NeighborhoodFoundingURLs.defaultDatasetName
            guard let nodeBase = activeFamily?.nodeURLString ?? client.baseURLString else {
                foundingError = TinyWebClientConfiguration.missingBaseURLMessage
                return
            }
            let hoodBase = NeighborhoodFoundingURLs.hoodBase(
                from: nodeBase,
                dataset: hoodDataset)
            if let home = homeFamilyOnSameBox(as: activeFamily) ?? activeFamily {
                try upsertNeighborhoodMembership(
                    hoodBaseURL: hoodBase,
                    neighborhoodName: invite.neighborhood_name,
                    dataset: hoodDataset,
                    on: home.id)
            }
            foundingNotice = "You joined “\(invite.neighborhood_name)”."
            await loadFrontDoorInbox()
            await loadNeighborhoodMembers()
        } catch {
            foundingError = Self.foundingBoxMessage(for: error)
        }
    }

    public func declineFrontDoorInvite(_ invite: FrontDoorInvite) async {
        guard isFamilyFounder, let me = myPubkeyHex else {
            foundingError = "Only the invited family founder can decline."
            return
        }
        guard let client = try? primarySignedClient(),
              let identity = try? currentEnrollmentManager().identity() else {
            foundingError = "Your founder identity or box connection is unavailable, so the invite cannot be declined."
            return
        }
        isFoundingBusy = true
        defer { isFoundingBusy = false }
        foundingError = nil
        do {
            let declinedAt = UInt64(Date().timeIntervalSince1970)
            let sig = try NeighborhoodFoundingCrypto.declineSignature(
                neighborhoodFounderHex: invite.neighborhood_founder_pubkey,
                householdFounderHex: me,
                inviteId: invite.invite_id,
                declinedAt: declinedAt,
                signer: identity)
            let reply = try await client.declineFrontDoorInbox(
                inviteId: invite.invite_id,
                neighborhoodFounderPubkey: invite.neighborhood_founder_pubkey,
                householdFounderPubkey: me,
                declinedAt: declinedAt,
                signature: sig)
            if let err = reply.error {
                foundingError = err
                return
            }
            foundingNotice = "Declined the invitation to “\(invite.neighborhood_name)”."
            await loadFrontDoorInbox()
        } catch {
            foundingError = Self.foundingBoxMessage(for: error)
        }
    }

    public func redeemFoundingInviteWords() async {
        guard isFamilyFounder else {
            foundingError = "Only a family founder can redeem an invite."
            return
        }
        guard let client = try? primarySignedClient() else {
            foundingError = "Your box connection is unavailable, so the invite cannot be redeemed."
            return
        }
        let words = redeemFoundingWords.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else {
            foundingError = "Enter the three words from the invite."
            return
        }
        isFoundingBusy = true
        defer { isFoundingBusy = false }
        foundingError = nil
        do {
            let parts = words.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            guard parts.count == 3 else {
                foundingError = "Enter exactly three words."
                return
            }
            // Source the full founding payload from the RECEIVED
            // invite: the link the invited founder holds, or a
            // stored received invite in the inbox. Never from this
            // phone's last issued invite.
            let payload: FoundingInvitePayload
            let wordKeyHex: String
            let receivedLink: RemoteInviteLink?
            if !redeemFoundingLink.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                guard let parsed = try? RemoteInviteLinkCodec.parse(redeemFoundingLink) else {
                    foundingError = "That is not a complete founding invite link. Paste the whole received link and try again."
                    return
                }
                receivedLink = parsed
            } else {
                receivedLink = remoteJoinLink
            }
            if let receivedLink {
                do {
                    let derived = try FoundingInvitePayload.fromReceivedLink(
                        receivedLink, words: parts)
                    payload = derived.payload
                    wordKeyHex = derived.wordKeyHex
                } catch {
                    foundingError = "That link could not be opened with these words, or it does not carry the founding invite details. Paste the received founding link and check the three words."
                    return
                }
            } else if let stored = frontDoorInbox?.incoming.first(where: {
                $0.sealed_payload?.isEmpty == false
            }) {
                let key = try RemoteInviteCrypto.wordKey(
                    inviteIdHex: stored.invite_id, words: parts)
                guard let derived = FoundingInvitePayload.fromStoredInvite(
                    stored, wordKeyHex: key.twHex) else {
                    foundingError = "The stored invite is missing founding details, so it cannot be redeemed. Paste the received founding link instead."
                    return
                }
                payload = derived
                wordKeyHex = key.twHex
            } else {
                foundingError = "Paste the received founding invite link first, then the three words."
                return
            }
            let reply = try await client.redeemFrontDoorInbox(
                payload: payload, wordKeyHex: wordKeyHex)
            if let err = reply.error {
                foundingError = err
                return
            }
            foundingNotice = "Invite landed in your Front Door inbox."
            redeemFoundingWords = ""
            redeemFoundingLink = ""
            await loadFrontDoorInbox()
        } catch {
            foundingError = Self.foundingBoxMessage(for: error)
        }
    }

    public func removeNeighborhoodFamily(_ row: NeighborhoodMemberRow) async {
        guard isNeighborhoodFounder, let me = myPubkeyHex else {
            neighborhoodMembersError = "Only the neighborhood founder can remove a family."
            return
        }
        guard let client = signedClient,
              let identity = try? currentEnrollmentManager().identity() else {
            neighborhoodMembersError = "Your founder identity or box connection is unavailable, so the family cannot be removed."
            return
        }
        isFoundingBusy = true
        defer { isFoundingBusy = false }
        neighborhoodMembersError = nil
        neighborhoodMembersNotice = nil
        do {
            let removedAt = UInt64(Date().timeIntervalSince1970)
            let sig = try NeighborhoodFoundingCrypto.removeSignature(
                neighborhoodFounderHex: me,
                householdFounderHex: row.household_founder_pubkey,
                removedAt: removedAt,
                signer: identity)
            let peerNode = await peerNodePubkey(for: row)
            let reply = try await client.removeNeighborhoodMember(
                neighborhoodFounderPubkey: me,
                householdFounderPubkey: row.household_founder_pubkey,
                removedAt: removedAt,
                signature: sig,
                peerNodePubkey: peerNode)
            if let err = reply.error {
                neighborhoodMembersError = err
                return
            }
            if peerNode == nil {
                neighborhoodMembersNotice = "Removed \(row.household_name). This phone does not know that family’s box node key, so the founding box could not unpair it directly; the removal still applies and the removed box drops itself when it sees it."
            }
            await loadNeighborhoodMembers()
        } catch {
            neighborhoodMembersError = Self.foundingBoxMessage(for: error)
        }
    }

    public func withdrawFromNeighborhood() async {
        guard isClanFamily, isFamilyFounder, let me = myPubkeyHex,
              let nf = cachedClanConfig?.neighborhood_founder_pubkey
                ?? neighborhoodMembers.first?.neighborhood_founder_pubkey else {
            neighborhoodMembersError = "Only an active household founder can withdraw, and the neighborhood founder must be known."
            return
        }
        guard let client = signedClient,
              let identity = try? currentEnrollmentManager().identity() else {
            neighborhoodMembersError = "Your founder identity or box connection is unavailable, so your family cannot withdraw."
            return
        }
        isFoundingBusy = true
        defer { isFoundingBusy = false }
        neighborhoodMembersError = nil
        do {
            let removedAt = UInt64(Date().timeIntervalSince1970)
            let sig = try NeighborhoodFoundingCrypto.withdrawSignature(
                neighborhoodFounderHex: nf,
                householdFounderHex: me,
                removedAt: removedAt,
                signer: identity)
            let reply = try await client.withdrawNeighborhoodMember(
                neighborhoodFounderPubkey: nf,
                householdFounderPubkey: me,
                removedAt: removedAt,
                signature: sig)
            if let err = reply.error {
                neighborhoodMembersError = err
                return
            }
            foundingNotice = "Your family withdrew from the neighborhood."
            await loadNeighborhoodMembers()
        } catch {
            neighborhoodMembersError = Self.foundingBoxMessage(for: error)
        }
    }

    /// Best-known node pubkey for a member family's box, used as
    /// `peer_node_pubkey` on remove. The phone only knows a member
    /// box's address from the outgoing founding invite it sent to
    /// that family; the node key itself comes from that box's
    /// unsigned `/node/info`. Returns nil when neither is known.
    private func peerNodePubkey(for row: NeighborhoodMemberRow) async -> String? {
        var targetBoxURL = frontDoorInbox?.outgoing.first {
            $0.invited_household_founder_pubkey == row.household_founder_pubkey
        }?.target_box_url
        if targetBoxURL == nil, let primary = try? primarySignedClient(),
           let inbox = try? await primary.getFrontDoorInbox() {
            targetBoxURL = inbox.outgoing.first {
                $0.invited_household_founder_pubkey == row.household_founder_pubkey
            }?.target_box_url
        }
        guard let targetBoxURL, !targetBoxURL.isEmpty,
              let targetURL = URL(string: targetBoxURL),
              let signedClient else {
            return nil
        }
        // Unsigned `/node/info` on the other family's box: keep the
        // transport and clock, but not this box's TLS pin.
        let boxClient = signedClient.withConfiguration(
            TinyWebClientConfiguration(
                baseURL: targetURL, apiKey: signedClient.configuration.apiKey))
        guard let info = try? await boxClient.nodeInfo(),
              let nodePubkey = info.node_pubkey, !nodePubkey.isEmpty else {
            return nil
        }
        return nodePubkey
    }

    private func primarySignedClient() throws -> TinyWebClient {
        guard let record = activeFamily else {
            throw EnrollmentError.noIdentity
        }
        let primary = NeighborhoodFoundingURLs.primaryBase(from: record.nodeURLString)
        return try signedClient(baseURLString: primary)
    }

    private func signedClient(baseURLString: String) throws -> TinyWebClient {
        guard let url = URL(string: baseURLString) else {
            throw TinyWebClientError.invalidBaseURL(baseURLString)
        }
        var config = configuration
        config.baseURL = url
        return try currentEnrollmentManager().signedClient(configuration: config)
    }

    private func homeFamilyOnSameBox(as record: FamilyRecord?) -> FamilyRecord? {
        let anchor = record ?? activeFamily
        guard let anchor else { return nil }
        let primary = NeighborhoodFoundingURLs.primaryBase(from: anchor.nodeURLString)
        if anchor.kind == .home,
           NeighborhoodFoundingURLs.primaryBase(from: anchor.nodeURLString) == primary {
            return anchor
        }
        return families.first {
            $0.kind == .home
                && NeighborhoodFoundingURLs.primaryBase(from: $0.nodeURLString) == primary
        }
    }

    static func foundingBoxMessage(for error: Error) -> String {
        if let clientError = error as? TinyWebClientError {
            return remoteBoxMessage(for: clientError)
        }
        return FriendlyError.message(for: error)
    }

    // MARK: Joiner remote redeem

    public func handleRemoteInviteURL(_ url: URL) {
        handleRemoteInviteText(url.absoluteString)
    }

    public func handleRemoteInviteText(_ raw: String) {
        remoteJoinError = nil
        remoteJoinPreview = nil
        remoteJoinPreviewFailed = false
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
        remoteJoinPreview = nil
        remoteJoinPreviewFailed = false
    }

    /// Local unseal preview. Failure sets `remoteJoinPreviewFailed`
    /// but never blocks the redeem (the box counts the attempt).
    public func previewRemoteJoin(words: [String]) {
        guard let link = remoteJoinLink else { return }
        remoteJoinPreview = nil
        remoteJoinPreviewFailed = false
        do {
            let key = try RemoteInviteCrypto.wordKey(inviteIdHex: link.inviteId, words: words)
            remoteJoinPreview = try RemoteInviteCrypto.unseal(
                sealedPayload: link.sealedPayload, wordKey: key)
        } catch {
            remoteJoinPreviewFailed = true
        }
    }

    public func submitRemoteRedeem(words: [String], displayName: String) async {
        guard let link = remoteJoinLink else { return }
        let name = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { remoteJoinError = "Enter your name."; return }
        let trimmedWords = words.map { $0.trimmingCharacters(in: .whitespaces) }
        guard trimmedWords.count == 3, trimmedWords.allSatisfy({ !$0.isEmpty }) else {
            remoteJoinError = "Enter all three words."
            return
        }
        guard let nodeBase = link.nodeBase, let nodeURL = URL(string: nodeBase),
              nodeURL.scheme == "http" || nodeURL.scheme == "https" else {
            remoteJoinError = "That link does not say where the family box is. Paste the whole link and try again."
            return
        }
        beginLoading(); defer { endLoading() }
        remoteJoinError = nil
        let label = Self.currentDeviceLabel()
        let tempStore = InMemoryEnrollmentStore()
        let tempManager = currentEnrollmentManager().managerForFamily(store: tempStore, nodeURL: nodeURL)
        do {
            let wordKey = try RemoteInviteCrypto.wordKey(inviteIdHex: link.inviteId, words: trimmedWords)
            _ = try tempManager.createIdentity(displayName: name, deviceLabel: label)
            let cert = try tempManager.buildDeviceCertificate()
            guard let meta = try tempStore.loadMeta() else { throw EnrollmentError.noIdentity }
            let result = try await tempManager.client.remoteRedeem(
                inviteId: link.inviteId, wordKeyHex: wordKey.twHex,
                memberPubkey: meta.memberPubkey, devicePubkey: meta.devicePubkey,
                displayName: name, deviceCertHex: cert.encoded().twHex)
            try tempManager.markEnrolledAfterRemoteRedeem()
            var record = try newFamilyRecord(nodeURL: nodeURL, tempStore: tempStore)
            record.myMembershipKind = result.membership_kind
            try familyStore.addFamily(record, makeActive: false)
            await switchFamily(id: record.id)
            if familyStore.activeFamilyId == record.id {
                clearRemoteJoin()
                displayNameDraft = ""
            }
        } catch {
            // Box refusal text is shown verbatim (expired, used,
            // cancelled, burned, wrong words).
            remoteJoinError = Self.remoteBoxMessage(for: error)
        }
    }

    // MARK: Parent monitoring (brief A2)

    /// Flag counts per kid member for the member-row badge.
    @Published public private(set) var monitoringFlagCounts: [String: Int] = [:]

    /// Loads flag counts for every `user`-role member (best
    /// effort: a 403 simply leaves no badge).
    public func loadMonitoringFlagCounts() async {
        guard !isClanFamily else { monitoringFlagCounts = [:]; return }
        guard let client = signedClient else { return }
        let generation = familyGeneration
        var counts: [String: Int] = [:]
        for entry in familyRoles where entry.role == .user {
            if let reply = try? await client.getMonitoringFlags(member: entry.member) {
                counts[entry.member] = reply.flags.count
            }
        }
        guard isCurrentFamily(generation: generation, client: client) else { return }
        monitoringFlagCounts = counts
    }

    public func monitoringConversations(member: String) async throws -> MonitoringConversationsResponse {
        guard let client = signedClient else { throw TinyWebClientError.missingIdentity }
        return try await client.getMonitoringConversations(member: member)
    }

    public func monitoringFlags(member: String) async throws -> MonitoringFlagsResponse {
        guard let client = signedClient else { throw TinyWebClientError.missingIdentity }
        return try await client.getMonitoringFlags(member: member)
    }

    public func monitoringMessages(member: String) async throws -> MonitoringMessagesResponse {
        guard let client = signedClient else { throw TinyWebClientError.missingIdentity }
        return try await client.getMonitoringMessages(member: member)
    }

    public func monitoringThread(member: String, group: String, before: Int64? = nil) async throws -> MonitoringThreadResponse {
        guard let client = signedClient else { throw TinyWebClientError.missingIdentity }
        return try await client.getMonitoringThread(member: member, group: group, before: before)
    }

    /// Decrypts one monitoring record by reusing the existing
    /// chat path: the envelope is rebuilt as the existing
    /// `Message` wire type, then decrypted with
    /// `Messaging.decryptText` (keywrap records) or
    /// `GroupSessionManager.decryptGroupMessage` (sender-session
    /// records). Returns nil when the record cannot be decrypted
    /// with held keys — callers render a placeholder, never drop.
    public func decryptMonitoringText(_ record: MonitoringRecord) -> String? {
        guard let message = try? record.envelope.makeMessage() else { return nil }
        if message.sessionId.isEmpty {
            guard let identity = try? activeIdentity() else { return nil }
            guard let raw = Messaging.decryptText(of: message, ourKeyPair: identity.member) else { return nil }
            return MessagePayload.decode(raw).text
        }
        let result = groupSessions.decryptGroupMessage(message)
        guard let raw = result.text else { return nil }
        return MessagePayload.decode(raw).text
    }

    /// Removes a member from the household, then re-fetches.
    /// Returns true when the box accepted the removal.
    @discardableResult
    public func removeFamilyMember(member: String) async -> Bool {
        guard let client = signedClient else { return false }
        familyPermissionsError = nil
        do {
            try await client.removeFamilyMember(member: member)
        } catch {
            familyPermissionsError = FriendlyError.message(for: error)
            return false
        }
        await loadFamilyPermissions()
        await pushFamilyRosterToNeighborhoods()
        return true
    }

    // MARK: Neighborhood roster push

    /// Neighborhoods (clan records) this phone pushes the home
    /// family's roster to. Empty when the family belongs to none.
    public var rosterPushNeighborhoods: [NeighborhoodMembership] {
        activeFamilyNeighborhoodMemberships
    }

    /// Pushes the current home-family roster to every neighborhood
    /// the family belongs to, signed with the founder member key
    /// (`POST /neighborhood/roster` on each hood dataset). Founder
    /// only, and only while managing the home family: non-founders
    /// and clan-family views never push. Roles are re-fetched first
    /// so the roster is the box's confirmed state. If that re-fetch
    /// fails, the push aborts: a roster built from stale roles is
    /// never signed, because the hood accepts any newer stamp and
    /// stale membership would grant or revoke access wrongly. Any
    /// failure is kept in `rosterPushError` for the Retry button —
    /// never silent — and never fails the membership change itself.
    public func pushFamilyRosterToNeighborhoods() async {
        guard isFamilyFounder, !isClanFamily else { return }
        let neighborhoods = rosterPushNeighborhoods
        guard !neighborhoods.isEmpty else { return }
        guard let identity = try? currentEnrollmentManager().identity() else {
            rosterPushError = "Your founder identity is unavailable, so the neighborhood roster could not be updated. Tap Retry."
            return
        }
        await loadFamilyPermissions()
        // `loadFamilyPermissions` publishes fresh roles only when
        // the whole fetch succeeded; on failure the previous roles
        // stay in place, flagged by `familyPermissionsError`.
        // Signing those stale roles would push wrong membership
        // with a newer `updated_at`, so abort before building,
        // stamping, or signing anything.
        if let loadError = familyPermissionsError {
            rosterPushError = "Your family changed, but the neighborhood roster could not be updated: \(loadError) Tap Retry to push it again."
            return
        }
        let now = UInt64(Date().timeIntervalSince1970)
        let updatedAt = max(now, lastRosterUpdatedAt + 1)
        lastRosterUpdatedAt = updatedAt
        let body: [String: Any]
        do {
            body = try FamilyRosterBuilder.body(
                identity: identity, roles: familyRoles, updatedAt: updatedAt)
        } catch {
            rosterPushError = "The neighborhood roster could not be built. Tap Retry."
            return
        }
        isRosterPushing = true
        defer { isRosterPushing = false }
        var failures: [String] = []
        for neighborhood in neighborhoods {
            do {
                let hoodClient = try signedClient(
                    baseURLString: neighborhood.hoodBaseURLString)
                let reply = try await hoodClient.pushNeighborhoodRoster(body: body)
                if let serverError = reply.error {
                    failures.append(serverError)
                }
            } catch {
                failures.append(Self.foundingBoxMessage(for: error))
            }
        }
        if failures.isEmpty {
            rosterPushError = nil
        } else {
            rosterPushError = "Your family changed, but the neighborhood roster could not be updated: \(failures[0]) Tap Retry to push it again."
        }
    }

    /// Retry button: re-pushes the current roster (fresh
    /// `updated_at`, re-fetched roles).
    public func retryRosterPush() async {
        await pushFamilyRosterToNeighborhoods()
    }

    public func loadConversations() async {
        guard let client = signedClient, let me = myPubkeyHex else { return }
        let generation = familyGeneration
        do {
            let fetched = try await client.getConversations(userPubkeyHex: me)
            guard isCurrentFamily(generation: generation, client: client) else { return }
            // A conversation with yourself is never surfaced.
            conversations = fetched.filter { $0.partnerPubkeyHex != me }
        } catch {
            guard isCurrentFamily(generation: generation, client: client) else { return }
            surface(error)
        }
    }

    public func loadGroups() async {
        guard let client = signedClient else { return }
        let generation = familyGeneration
        do {
            let fetched = try await client.getGroups()
            guard isCurrentFamily(generation: generation, client: client) else { return }
            groups = fetched
            for group in groups { groupSessions.noteGroupMembers(group) }
        } catch {
            guard isCurrentFamily(generation: generation, client: client) else { return }
            surface(error)
        }
    }

    /// Loads [now, now+30d].
    public func loadEvents() async {
        guard let client = signedClient else { return }
        let generation = familyGeneration
        let now = Int64(Date().timeIntervalSince1970)
        do {
            let fetched = try await client.getEvents(from: now, to: now + 30 * 86_400)
            guard isCurrentFamily(generation: generation, client: client) else { return }
            events = fetched
        } catch {
            guard isCurrentFamily(generation: generation, client: client) else { return }
            surface(error)
            return
        }
        await loadRsvpsForLoadedEvents()
    }

    private static func rsvpKey(forEventId eventIdHex: String) -> String {
        eventIdHex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// Resolved RSVPs (latest per member) already loaded for one event.
    public func rsvps(forEventId eventIdHex: String) -> [NodeEventRsvp] {
        rsvpsByEvent[Self.rsvpKey(forEventId: eventIdHex)] ?? []
    }

    /// Plain-words RSVP failure for one event, if the last load
    /// or post for it failed.
    public func rsvpError(forEventId eventIdHex: String) -> String? {
        rsvpErrorsByEvent[Self.rsvpKey(forEventId: eventIdHex)]
    }

    /// This phone's current answer for one event: "yes", "no",
    /// or nil when there is no response yet.
    public func myRsvpStatus(forEventId eventIdHex: String) -> String? {
        EventRsvps.myStatus(in: rsvps(forEventId: eventIdHex), myMemberHex: myPubkeyHex)
    }

    public func isPostingRsvp(forEventId eventIdHex: String) -> Bool {
        rsvpPostingEventIds.contains(Self.rsvpKey(forEventId: eventIdHex))
    }

    /// Fetches RSVPs for one event and folds them latest-per-member.
    /// A failure is recorded per event, never shown as an empty list.
    public func loadRsvps(forEventId eventIdHex: String) async {
        guard let client = signedClient else { return }
        let generation = familyGeneration
        let key = Self.rsvpKey(forEventId: eventIdHex)
        do {
            let fetched = try await client.getEventRsvps(eventIdHex: key)
            guard isCurrentFamily(generation: generation, client: client) else { return }
            rsvpsByEvent[key] = EventRsvps.resolve(fetched)
            rsvpErrorsByEvent[key] = nil
        } catch {
            guard isCurrentFamily(generation: generation, client: client) else { return }
            rsvpErrorsByEvent[key] = FriendlyError.message(for: error)
        }
    }

    /// Refreshes RSVPs for every loaded event, one event at a time.
    public func loadRsvpsForLoadedEvents() async {
        for event in events {
            await loadRsvps(forEventId: event.event_id)
        }
    }

    // MARK: People / direct messages

    public func selectPerson(_ user: NodeUser) async {
        // You cannot open your own room.
        guard user.pubkey != myPubkeyHex else { return }
        housePath = [.bedroom(user.pubkey)]
        chatPath = [.direct(user.pubkey)]
        await loadDirectThread(partnerHex: user.pubkey)
    }

    public func loadDirectThread(partnerHex: String) async {
        guard let client = signedClient, let me = myPubkeyHex else { return }
        let generation = familyGeneration
        do {
            let identity = try activeIdentity()
            let messages = try await client.getConversation(
                userPubkeyHex: me, withPubkeyHex: partnerHex
            )
            let decoded = Messaging.decodeDirect(messages: messages, ourKeyPair: identity.member)
            guard isCurrentFamily(generation: generation, client: client) else { return }
            // Set the "current" pointer only on success, so a
            // failed load never shows the previous person's
            // messages under the new name.
            selectedPartnerHex = partnerHex
            directThread = decoded
            await loadReactions(context: partnerHex)
        } catch {
            guard isCurrentFamily(generation: generation, client: client) else { return }
            surface(error)
        }
    }

    public func sendDirectMessage(to partnerHex: String, text: String, replyTo: String? = nil) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let client = signedClient else { return }
        do {
            let identity = try activeIdentity()
            let message = try Messaging.makeDirectMessage(
                recipientPubkey: TinyWebHex.decode(partnerHex),
                text: trimmed, identity: identity, replyTo: replyTo
            )
            try await client.submitMessage(message.encoded())
            await loadDirectThread(partnerHex: partnerHex)
        } catch { surface(error) }
    }

    // MARK: Reactions

    public func loadReactions(context: String) async {
        guard let client = signedClient else { return }
        do {
            let fetched = try await client.getReactions(context: context)
            resolvedReactions = Reactions.resolve(fetched)
            var byTarget: [String: [ReactionBadge]] = [:]
            for targetId in Set(resolvedReactions.map(\.target_id)) {
                byTarget[targetId] = Reactions.badges(for: targetId, in: resolvedReactions, myMemberHex: myPubkeyHex)
            }
            reactionsByTarget = byTarget
            for reaction in resolvedReactions where reaction.actor_member_pubkey == myPubkeyHex {
                lastReactionUpdatedAt[reaction.target_id] = max(lastReactionUpdatedAt[reaction.target_id] ?? 0, reaction.updated_at)
            }
        } catch { surface(error) }
    }

    public func badges(for targetId: String) -> [ReactionBadge] { reactionsByTarget[targetId] ?? [] }

    public func myReactionEmoji(for targetId: String) -> String? {
        Reactions.myEmoji(for: targetId, in: resolvedReactions, myMemberHex: myPubkeyHex)
    }

    /// Tapping your own existing reaction removes it; any other
    /// pick sets (or replaces) yours on that message.
    public func toggleReaction(targetId: String, context: String, emoji: String) async {
        guard let client = signedClient else { return }
        do {
            let identity = try activeIdentity()
            let removing = myReactionEmoji(for: targetId) == emoji
            let now = UInt64(Date().timeIntervalSince1970)
            let updatedAt = max(now, (lastReactionUpdatedAt[targetId] ?? 0) + 1)
            lastReactionUpdatedAt[targetId] = updatedAt
            let bytes = try Reactions.buildReactionEnvelope(
                targetId: targetId, context: context,
                emoji: removing ? "" : emoji, removed: removing,
                identity: identity, now: updatedAt
            )
            try await client.submitReaction(bytes)
            await loadReactions(context: context)
        } catch { surface(error) }
    }

    // MARK: Location sharing

    /// The fetched location for one member, if they are sharing.
    public func location(forMemberHex memberHex: String) -> NodeLocation? {
        Locations.location(forMemberHex: memberHex, in: locations)
    }

    /// Fetches `GET /locations`. Only sharing members come back;
    /// a failure warns instead of blocking the House.
    public func loadLocations() async {
        guard !isClanFamily else { return } // house-only route
        guard let client = signedClient else { return }
        do {
            locations = try await client.getLocations()
        } catch {
            warningMessage = "Could not load locations. \(FriendlyError.message(for: error))"
            RefreshStepContext.record(error: error, message: warningMessage)
        }
    }

    /// Starts or stops the significant-change publisher to match
    /// the saved choice. Denied permission leaves it stopped;
    /// Settings shows that as off, with a note.
    public func applyLocationSharing() {
        locationPublisher.apply(mode: locationPreferences.mode) { [weak self] latitude, longitude, accuracy in
            Task { @MainActor [weak self] in
                await self?.publishCurrentLocation(latitude: latitude, longitude: longitude, accuracy: accuracy)
            }
        }
    }

    /// One significant-change fix: sign + submit a record
    /// (approximate rounding happens before signing when the
    /// person chose approximate).
    public func publishCurrentLocation(latitude: Double, longitude: Double, accuracy: Double) async {
        guard storeFatalMessage == nil else { return }
        guard locationPreferences.mode.isOn, !locationPublisher.isDenied else { return }
        guard let client = signedClient else { return }
        do {
            let identity = try activeIdentity()
            let bytes = try Locations.buildLocationEnvelope(
                latitude: latitude, longitude: longitude, accuracy: accuracy,
                precise: locationPreferences.precise, identity: identity
            )
            try await client.submitLocation(bytes)
            await loadLocations()
        } catch {
            warningMessage = "Could not share your location. \(FriendlyError.message(for: error))"
        }
    }

    /// Best-effort tombstone: a failed publish is a warning,
    /// never a blocker for turning sharing off on this phone.
    public func publishLocationTombstone() async {
        guard storeFatalMessage == nil else { return }
        guard let client = signedClient else { return }
        do {
            let identity = try activeIdentity()
            let bytes = try Locations.buildTombstoneEnvelope(identity: identity)
            try await client.submitLocation(bytes)
            locations.removeAll { $0.member_pubkey == identity.memberPubkeyHex }
        } catch {
            warningMessage = "Could not tell the family box to forget your location. \(FriendlyError.message(for: error)) It will stop being shared when it goes stale."
        }
    }

    /// Saves a new sharing choice from Settings. Switching to
    /// Off publishes the tombstone once (best effort) and stops
    /// updates; switching on requests the matching permission
    /// and starts significant-change updates.
    public func setLocationSharing(mode: LocationSharingMode, precise: Bool) async {
        let preferences = LocationSharingPreferences(mode: mode, precise: precise)
        locationPreferences = preferences
        locationSharingStore.save(preferences)
        if mode.isOn {
            applyLocationSharing()
        } else {
            locationPublisher.stop()
            await publishLocationTombstone()
        }
    }

    // MARK: Watch

    public func watchProgress(for item: NodeWatchItem) -> NodeWatchProgress? {
        Watch.progress(forItemId: item.item_id, in: watchProgress)
    }

    /// Fetches `GET /watch/items` + `GET /watch/progress`.
    public func loadWatch() async {
        guard let client = signedClient else { return }
        do {
            watchItems = try await client.getWatchItems()
            watchProgress = try await client.getWatchProgress()
            reevaluateTVStandbyAutoOff()
        } catch {
            warningMessage = "Could not load Watch. \(FriendlyError.message(for: error))"
        }
    }

    /// Poster bytes for one item, cached in memory; nil when
    /// the item has no poster or the fetch fails.
    public func posterData(for item: NodeWatchItem) async -> Data? {
        guard !item.poster_blob_id.isEmpty,
              let familyId = activeFamilyId else { return nil }
        let key = FamilyStateManifest.blobCacheKey(
            familyId: familyId, blobId: item.poster_blob_id)
        if let cached = posterCache[key] { return cached }
        guard let client = signedClient else { return nil }
        let generation = familyGeneration
        do {
            let data = try await client.fetchBlob(blobId: item.poster_blob_id)
            // A fetch that lands after a switch belongs to the old
            // family: drop it instead of caching/returning it here.
            guard isCurrentFamily(generation: generation, client: client) else { return nil }
            posterCache[key] = data
            return data
        } catch {
            Self.watchProgressLog.error("Poster fetch failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// Cached poster without fetching (for synchronous views).
    public func cachedPosterData(for item: NodeWatchItem) -> Data? {
        guard !item.poster_blob_id.isEmpty,
              let familyId = activeFamilyId else { return nil }
        return posterCache[FamilyStateManifest.blobCacheKey(
            familyId: familyId, blobId: item.poster_blob_id)]
    }

    /// Mints a stream token and returns the playback URL.
    public func playbackURL(for item: NodeWatchItem) async throws -> URL {
        guard let client = signedClient else { throw TinyWebClientError.missingIdentity }
        let result = try await client.requestStreamToken(blobId: item.media_blob_id)
        guard let url = client.playbackURL(mediaBlobId: item.media_blob_id, streamToken: result.stream_token) else {
            throw TinyWebClientError.invalidBaseURL(client.baseURLString ?? "")
        }
        return url
    }

    /// Signs + submits one progress record and mirrors it
    /// locally so Continue Watching updates at once.
    public func saveWatchProgress(item: NodeWatchItem, positionSeconds: UInt64, playerDurationSeconds: Double? = nil) async {
        guard let client = signedClient else { return }
        let watched = Watch.isWatched(
            positionSeconds: positionSeconds,
            runtimeSeconds: item.runtime_seconds,
            playerDurationSeconds: playerDurationSeconds
        )
        do {
            let identity = try activeIdentity()
            let stamp = monotonicStamper.next(now: UInt64(Date().timeIntervalSince1970))
            let bytes = try Watch.buildProgressEnvelope(
                itemIdHex: item.item_id,
                positionSeconds: positionSeconds,
                watched: watched,
                identity: identity,
                now: stamp
            )
            try await client.submitWatchProgress(bytes)
            let row = NodeWatchProgress(
                item_id: item.item_id,
                member_pubkey: identity.memberPubkeyHex,
                position_seconds: positionSeconds,
                watched: watched,
                updated_at: stamp
            )
            watchProgress.removeAll { $0.item_id == item.item_id }
            watchProgress.append(row)
        } catch {
            // Best-effort: a stale rejection, a lost connection, or
            // any other save failure is logged, never bannered. The
            // next periodic/pause/close save retries with a newer stamp.
            Self.watchProgressLog.error(
                "Could not save watching progress: \(FriendlyError.detail(for: error), privacy: .public)")
        }
    }

    // MARK: Watch Together (TV + couch + chat)

    public var tvItem: NodeWatchItem? {
        guard let tvState, !tvState.item_id.isEmpty else { return nil }
        return watchItems.first { $0.item_id == tvState.item_id }
    }

    public var tvIsOn: Bool { !TV.isOff(tvState) }

    public var iHoldTVRemote: Bool {
        TV.holdsRemote(state: tvState, memberHex: myPubkeyHex, deviceHex: meta?.devicePubkey)
    }

    public func tvLivePosition(now: Date = Date()) -> UInt64 {
        guard let tvState else { return 0 }
        return TV.livePositionSeconds(state: tvState, now: now)
    }

    public var tvRuntimeSeconds: UInt64 { tvItem?.runtime_seconds ?? 0 }

    public func tvIsStandingBy(now: Date = Date()) -> Bool {
        guard let tvState else { return false }
        return TV.isStandingBy(state: tvState, runtimeSeconds: tvRuntimeSeconds, now: now)
    }

    /// Display position clamped at the runtime while standing by.
    public func tvDisplayPosition(now: Date = Date()) -> UInt64 {
        guard let tvState else { return 0 }
        return TV.displayPositionSeconds(state: tvState, runtimeSeconds: tvRuntimeSeconds, now: now)
    }

    public func tvStandingByText(now: Date = Date()) -> String? {
        guard tvIsStandingBy(now: now) else { return nil }
        return TV.standingByText(itemTitle: tvItem?.title)
    }

    private func cancelTVStandbyAutoOff() {
        tvAutoOffTask?.cancel()
        tvAutoOffTask = nil
        tvAutoOffKey = nil
    }

    /// Schedules (or cancels) the standby auto-off for the current
    /// TV state. Only the remote holder publishes the off state.
    /// Re-evaluated on every TV state change and poll; a state whose
    /// live position is back under the runtime cancels the pending off.
    public func reevaluateTVStandbyAutoOff(now: Date = Date()) {
        guard let state = tvState, let item = tvItem, iHoldTVRemote,
              let deadline = TV.autoOffDeadlineSeconds(state: state, runtimeSeconds: item.runtime_seconds)
        else {
            cancelTVStandbyAutoOff()
            return
        }
        let key = "\(state.session_id)|\(state.updated_at)|\(deadline)"
        if tvAutoOffKey == key, tvAutoOffTask != nil { return }
        tvAutoOffTask?.cancel()
        tvAutoOffKey = key
        let deadlineDate = Date(timeIntervalSince1970: TimeInterval(deadline))
        let delay = deadlineDate.timeIntervalSince(now)
        tvAutoOffTask = Task { [weak self] in
            if delay > 0 {
                do { try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) } catch { return }
            }
            guard !Task.isCancelled else { return }
            await self?.fireTVStandbyAutoOff(key: key)
        }
    }

    private func fireTVStandbyAutoOff(key: String) async {
        guard tvAutoOffKey == key, let state = tvState, let item = tvItem, iHoldTVRemote,
              TV.isStandingBy(state: state, runtimeSeconds: item.runtime_seconds)
        else { return }
        tvAutoOffTask = nil
        tvAutoOffKey = nil
        await turnOffTV()
    }

    public func couchMemberNames() -> [String] {
        couchSeats.map { userName(forPubkeyHex: $0.member_pubkey) }
    }

    /// Latest remote_request from someone else, if I hold the remote.
    public var pendingRemoteRequest: NodeCouchChatLine? {
        guard iHoldTVRemote else { return nil }
        return couchChatLines.last {
            $0.kind == "remote_request" && $0.member_pubkey != myPubkeyHex
        }
    }

    private func nextStamp() -> UInt64 {
        monotonicStamper.next(now: UInt64(Date().timeIntervalSince1970))
    }

    private func hexData(_ hex: String) -> Data {
        (try? TinyWebHex.decode(hex)) ?? Data()
    }

    private func surfaceTVError(_ error: Error) {
        // The server's own plain words (e.g. "not the remote
        // holder") via FriendlyError; nothing raw or technical.
        tvNotice = FriendlyError.message(for: error)
    }

    /// Fetches TV + couch. Quiet in the UI on failure (a poll
    /// must never banner during playback) but never silent:
    /// failures are logged and last-good state is kept, so a
    /// box outage does not present stale state as fresh truth
    /// or an empty couch as real. The next poll retries.
    public func loadTV() async {
        guard let client = signedClient else { return }
        do {
            tvState = try await client.getTVState()
        } catch {
            Self.watchProgressLog.error("TV state fetch failed; keeping last known state: \(error.localizedDescription, privacy: .public)")
        }
        do {
            couchSeats = try await client.getCouch()
        } catch {
            Self.watchProgressLog.error("Couch fetch failed; keeping last known seats: \(error.localizedDescription, privacy: .public)")
        }
        reevaluateTVStandbyAutoOff()
    }

    public func loadCouchChat(reset: Bool = false) async {
        guard let client = signedClient, let session = tvState?.session_id, !session.isEmpty else { return }
        if reset { couchChatCursor = 0; couchChatLines = [] }
        // Same same-second loss as call signals: poll one second
        // behind the cursor and dedupe by message_id (already done).
        let lines: [NodeCouchChatLine]
        do {
            lines = try await client.getCouchChat(
                session: session, since: Calls.pollSince(forCursor: couchChatCursor))
        } catch {
            Self.watchProgressLog.error("Couch chat fetch failed: \(error.localizedDescription, privacy: .public)")
            return
        }
        for line in lines where !couchChatLines.contains(where: { $0.message_id == line.message_id }) {
            couchChatLines.append(line)
            if line.created_at > couchChatCursor { couchChatCursor = line.created_at }
        }
        couchChatLines.sort { $0.created_at < $1.created_at }
    }

    /// One publish of a TvState. Returns true on acceptance;
    /// a server refusal lands plainly in `tvNotice`.
    @discardableResult
    private func publishTVState(
        itemId: Data, status: String, positionSeconds: UInt64,
        remoteMember: Data, remoteDevice: Data, sessionId: Data,
        playbackRate: Double? = nil
    ) async -> Bool {
        guard let client = signedClient else { return false }
        do {
            let identity = try activeIdentity()
            let now = UInt64(Date().timeIntervalSince1970)
            let rateParam: Double = {
                if let playbackRate { return playbackRate }
                if let tvState, !TV.isOff(tvState) { return tvState.playback_rate }
                return 0
            }()
            let bytes = try TV.buildTVStateEnvelope(
                itemId: itemId, status: status, positionSeconds: positionSeconds,
                stampedAt: now, remoteMemberPubkey: remoteMember,
                remoteDevicePubkey: remoteDevice, sessionId: sessionId,
                identity: identity, updatedAt: nextStamp(), playbackRate: rateParam
            )
            try await client.submitTVState(bytes)
            // Mirror locally at once; the next poll confirms.
            let record = try TV.state(inEnvelopeBytes: bytes)
            tvState = NodeTVState(
                item_id: record.itemId.twHex, status: record.status,
                position_seconds: record.positionSeconds,
                playback_rate: TV.playbackRateEffective(record.playbackRate),
                stamped_at: record.stampedAt,
                remote_member_pubkey: record.remoteMemberPubkey.twHex,
                remote_device_pubkey: record.remoteDevicePubkey.twHex,
                session_id: record.sessionId.twHex, updated_at: record.updatedAt,
                actor_member_pubkey: record.actorMemberPubkey.twHex,
                actor_device_pubkey: record.actorDevicePubkey.twHex
            )
            if TV.isOff(tvState) { couchChatLines = []; couchChatCursor = 0 }
            reevaluateTVStandbyAutoOff()
            return true
        } catch {
            surfaceTVError(error)
            return false
        }
    }

    private func freshSessionId() -> Data {
        (try? SodiumKit.randomBytes(count: 16)) ?? Data((0..<16).map { _ in UInt8.random(in: 0...255) })
    }

    /// Where the TV should start `item` for the acting member:
    /// their saved resume position when a valid one exists, via
    /// the Watch data layer's exact helper (`Watch.resumePositionSeconds`
    /// over the loaded progress rows — no second resume rule).
    public func tvStartPositionSeconds(for item: NodeWatchItem) -> UInt64 {
        Watch.resumePositionSeconds(progress: watchProgress(for: item))
    }

    /// Turns the TV on with `item`, playing from my saved resume
    /// position for it (0 when none), fresh session, me as remote.
    /// Deliberate: only from a tap.
    public func turnOnTV(item: NodeWatchItem) async {
        guard let me = try? activeIdentity() else { tvNotice = "Not enrolled."; return }
        couchChatLines = []; couchChatCursor = 0
        await publishTVState(
            itemId: hexData(item.item_id), status: "playing", positionSeconds: tvStartPositionSeconds(for: item),
            remoteMember: me.member.publicKey, remoteDevice: me.device.publicKey,
            sessionId: freshSessionId()
        )
    }

    /// Turns the TV off (remote holder only; server enforces).
    /// The off record keeps the current holder's 32-byte remote
    /// keys (or our own when those are missing): the node rejects
    /// empty remote keys.
    public func turnOffTV() async {
        guard let state = tvState else { return }
        guard let me = try? activeIdentity() else { tvNotice = "Not enrolled."; return }
        let remote = TV.offRemoteKeys(state: state, identity: me)
        await publishTVState(
            itemId: Data(), status: "off", positionSeconds: 0,
            remoteMember: remote.member, remoteDevice: remote.device,
            sessionId: hexData(state.session_id)
        )
    }

    /// Play/pause for the remote holder, restamped at `position`.
    public func setTVPlaying(_ playing: Bool, positionSeconds: UInt64) async {
        guard let state = tvState, !TV.isOff(state) else { return }
        await publishTVState(
            itemId: hexData(state.item_id),
            status: playing ? "playing" : "paused", positionSeconds: positionSeconds,
            remoteMember: hexData(state.remote_member_pubkey),
            remoteDevice: hexData(state.remote_device_pubkey),
            sessionId: hexData(state.session_id)
        )
    }

    /// Seek for the remote holder; keeps the current status.
    public func seekTV(to positionSeconds: UInt64) async {
        guard let state = tvState, !TV.isOff(state) else { return }
        await publishTVState(
            itemId: hexData(state.item_id), status: state.status,
            positionSeconds: positionSeconds,
            remoteMember: hexData(state.remote_member_pubkey),
            remoteDevice: hexData(state.remote_device_pubkey),
            sessionId: hexData(state.session_id)
        )
    }

    /// Holder-only: set shared playback speed (TvState field 12).
    public func setTVPlaybackRate(_ rate: Double) async {
        guard let state = tvState, !TV.isOff(state) else { return }
        let effective = TV.playbackRateEffective(rate)
        guard effective != TV.playbackRateEffective(state.playback_rate) else { return }
        await publishTVState(
                itemId: hexData(state.item_id), status: state.status,
                positionSeconds: tvLivePosition(),
                remoteMember: hexData(state.remote_member_pubkey),
                remoteDevice: hexData(state.remote_device_pubkey),
                sessionId: hexData(state.session_id),
                playbackRate: effective
        )
    }

    /// Change what's on: new item, fresh session, playing from my
    /// saved resume position for it, me as remote (holder only;
    /// server enforces).
    public func changeTVItem(item: NodeWatchItem) async {
        guard let me = try? activeIdentity() else { tvNotice = "Not enrolled."; return }
        couchChatLines = []; couchChatCursor = 0
        await publishTVState(
            itemId: hexData(item.item_id), status: "playing", positionSeconds: tvStartPositionSeconds(for: item),
            remoteMember: me.member.publicKey, remoteDevice: me.device.publicKey,
            sessionId: freshSessionId()
        )
    }

    /// Hands the remote to a seated member (holder only).
    public func passTVRemote(toMemberHex memberHex: String) async {
        guard let state = tvState, !TV.isOff(state) else { return }
        let devices = await devices(forMemberHex: memberHex)
        guard let deviceHex = devices.first else {
            tvNotice = "Could not find \(userName(forPubkeyHex: memberHex))'s device."
            return
        }
        await publishTVState(
            itemId: hexData(state.item_id), status: state.status,
            positionSeconds: tvLivePosition(),
            remoteMember: hexData(memberHex),
            remoteDevice: hexData(deviceHex),
            sessionId: hexData(state.session_id)
        )
    }

    /// Asks to take the remote. Anyone may ask; parents will
    /// succeed, others get the server's plain refusal in
    /// `tvNotice` (shown once, briefly).
    public func takeTVRemote() async {
        guard let state = tvState, !TV.isOff(state),
              let me = try? activeIdentity() else { return }
        await publishTVState(
            itemId: hexData(state.item_id), status: state.status,
            positionSeconds: tvLivePosition(),
            remoteMember: me.member.publicKey, remoteDevice: me.device.publicKey,
            sessionId: hexData(state.session_id)
        )
    }

    /// Takes (or leaves) a couch seat for the current session.
    public func setCouchSeat(seated: Bool) async {
        guard let client = signedClient, let state = tvState, !state.session_id.isEmpty,
              let session = try? TinyWebHex.decode(state.session_id) else { return }
        do {
            let identity = try activeIdentity()
            let bytes = try TV.buildSeatEnvelope(
                sessionId: session, seated: seated, identity: identity, updatedAt: nextStamp()
            )
            try await client.submitSeat(bytes)
            if seated { await loadTV() }
        } catch {
            // Seats are presence, not playback: a missed beat is
            // retried by the heartbeat, never bannered.
            Self.watchProgressLog.error(
                "Could not update couch seat: \(FriendlyError.detail(for: error), privacy: .public)")
        }
    }

    /// Posts one couch-chat line ("text" or "remote_request").
    public func postCouchChat(kind: String, text: String) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard kind == "remote_request" || !trimmed.isEmpty else { return }
        guard let client = signedClient, let state = tvState, !state.session_id.isEmpty,
              let session = try? TinyWebHex.decode(state.session_id) else { return }
        do {
            let identity = try activeIdentity()
            let messageId = (try? SodiumKit.randomBytes(count: 16)) ?? Data((0..<16).map { _ in UInt8.random(in: 0...255) })
            let bytes = try TV.buildChatEnvelope(
                sessionId: session, messageId: messageId, kind: kind,
                text: kind == "remote_request" ? "" : trimmed,
                identity: identity, createdAt: nextStamp()
            )
            try await client.submitChatLine(bytes)
            await loadCouchChat()
        } catch {
            surfaceTVError(error)
        }
    }

    public func askForTVRemote() async { await postCouchChat(kind: "remote_request", text: "") }
    public func sendCouchChat(text: String) async { await postCouchChat(kind: "text", text: text) }

    // MARK: Groups

    // MARK: Calls (1:1 voice/video)

    public func hasMissedCall(from memberHex: String) -> Bool {
        guard let familyId = houseFamilyId else { return false }
        return missedCallStore.hasMissed(familyId: familyId, memberHex: memberHex)
    }

    public func dismissMissedCall(from memberHex: String) {
        guard let familyId = houseFamilyId else { return }
        missedCallStore.clear(familyId: familyId, memberHex: memberHex)
        objectWillChange.send()
    }

    private func markMissedCall(from memberHex: String) {
        guard let familyId = houseFamilyId else { return }
        missedCallStore.markMissed(familyId: familyId, memberHex: memberHex)
        objectWillChange.send()
    }

    /// Polls GET /calls/signals every ~2s while foregrounded and
    /// enrolled (1s while ringing/in a call). Started when the
    /// signed client is built; the cursor only moves forward.
    public func startCallPolling() {
        callPollTask?.cancel()
        if callCursor == 0 {
            // Cold start: look back over the whole ring window.
            // Starting at launch time would silently skip the
            // invite that woke a locked phone moments earlier.
            callCursor = Calls.coldStartPollCursor(
                now: UInt64(Date().timeIntervalSince1970))
        }
        callPollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.pollCallSignalsOnce()
                let interval: UInt64 = self.callPhase.isActive ? 1_000_000_000 : 2_000_000_000
                try? await Task.sleep(nanoseconds: interval)
            }
        }
    }

    public func stopCallPolling() {
        callPollTask?.cancel()
        callPollTask = nil
    }

    /// One poll pass; exposed for tests.
    public func pollCallSignalsOnce() async {
        guard let client = signedClient else { return }
        do {
            let signals = try await client.getCallSignals(
                since: Calls.pollSince(forCursor: callCursor))
            for signal in signals {
                if signal.created_at > callCursor { callCursor = signal.created_at }
                guard handledCallSignals.markIfNew(signal) else { continue }
                await handleCallSignal(signal)
            }
        } catch let failure as FamilyStoreOpenException {
            Self.callsLog.error("Call signal poll halted: family store could not be opened; blocking")
            enterStoreFatal(failure)
        } catch {
            // Signaling poll failures stay quiet in the banner;
            // the next pass retries in ~2s — but they are logged,
            // never swallowed: a persistent failure (revoked
            // device, auth drift) must be visible somewhere.
            Self.callsLog.error("Call signal poll failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: VoIP push registration + CallKit wakes

    /// A PushKit token arrived or rotated. Kept until enrollment
    /// exists, then registered with the box; before that there is
    /// nobody to register as.
    private func pushTokenUpdated(_ hex: String) {
        pendingPushTokenHex = hex
        VoIPPushManager.log.info("Push token pending registration, prefix \(PushWake.tokenPrefix(hex), privacy: .public)")
        registerPendingPushToken()
    }

    private func pushTokenInvalidated() {
        pendingPushTokenHex = nil
        guard let client = signedClient else { return }
        Task {
            do {
                try await client.unregisterPushToken()
                VoIPPushManager.log.info("Push registration removed after token invalidation")
            } catch {
                VoIPPushManager.log.error("Push unregister failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// Registers the pending token when a signed client exists;
    /// a no-op before enrollment. Failures are logged, never
    /// shown — the next launch or token change retries.
    private func registerPendingPushToken() {
        guard storeFatalMessage == nil else {
            VoIPPushManager.log.error("Push registration refused: family store could not be opened")
            return
        }
        guard let hex = pendingPushTokenHex, let client = signedClient else { return }
        Task {
            do {
                try await client.registerPushToken(tokenHex: hex)
                VoIPPushManager.log.info("Push token registered, prefix \(PushWake.tokenPrefix(hex), privacy: .public)")
            } catch {
                VoIPPushManager.log.error("Push register failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// Runs one wake-window operation with a hard timeout:
    /// whichever finishes first wins, and a timeout throws so
    /// the caller falls back to a placeholder report in time.
    private func withWakeTimeout<T>(
        _ operation: @escaping () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(
                    nanoseconds: UInt64(PushWake.wakeFetchTimeoutSeconds * 1_000_000_000))
                throw TinyWebClientError.transport("wake fetch timed out")
            }
            guard let first = try await group.next() else {
                throw TinyWebClientError.transport("wake fetch timed out")
            }
            group.cancelAll()
            return first
        }
    }

    /// One VoIP wake: fetch the pending call signals, feed a
    /// live invite to the call engine so a CallKit answer can
    /// accept it, and decide what CallKit shows. Exposed for
    /// tests; the PushKit delegate calls it through the manager.
    public func handleVoIPWake() async -> WakeDecision {
        Self.callsLog.info("Wake received in the app at \(Date().timeIntervalSince1970, privacy: .public)")
        // Unreadable store: refuse before any identity read or wire
        // fetch. CallKit still requires a report inside the wake
        // window, so the refusal takes the placeholder form.
        guard storeFatalMessage == nil else {
            VoIPPushManager.log.error("Wake refused: family store could not be opened; reporting a placeholder call")
            Self.callsLog.error("Wake refused on family-store fatal; reporting a placeholder call")
            return .reportPlaceholder
        }
        // Can this woken process read its own identity? The
        // Keychain class is after-first-unlock, so a normally
        // locked phone can; log the answer either way and never
        // let a failure here decline anything.
        let keysReadable: Bool
        do {
            _ = try activeIdentity()
            keysReadable = true
        } catch {
            keysReadable = false
            Self.callsLog.error("Identity keys not readable on wake: \(error.localizedDescription, privacy: .public)")
        }
        Self.callsLog.info("Identity keys readable on wake: \(keysReadable, privacy: .public)")
        // A VoIP cold launch can reach the wake before
        // bootstrap built the signed client; build it here
        // instead of reporting a placeholder over a real invite.
        if signedClient == nil {
            buildSignedClient()
        }
        guard let client = signedClient else {
            let why = configuration.baseURL == nil
                ? "with no family box URL configured"
                : "before enrollment"
            VoIPPushManager.log.info("Wake arrived \(why, privacy: .public); fetched 0 signals, 0 invites; reporting a placeholder call")
            Self.callsLog.info("Wake found no signed connection; reporting a placeholder call")
            return .reportPlaceholder
        }
        // Any active phase counts as "this call is already
        // ours": a wake that re-delivers its invite while it
        // rings, connects, or is live must attach, never feed
        // the invite again as a new (busy) call.
        let ringingCallId: String? = callPhase.isActive ? activeCallIdHex : nil
        // Pending list from the ring window, never the poll
        // cursor (the launch/foreground poll may already have
        // advanced past the invite that caused this wake) and
        // never since 0: unbounded history work inside the VoIP
        // window grows with the box's signal history. The fetch
        // is also time-bounded; on expiry the wake reports a
        // placeholder instead of arriving late at CallKit.
        let wakeSince = Calls.coldStartPollCursor(
            now: UInt64(Date().timeIntervalSince1970))
        let signals: [NodeCallSignal]
        do {
            signals = try await withWakeTimeout {
                try await client.getCallSignals(since: wakeSince)
            }
        } catch {
            VoIPPushManager.log.error("Wake signal fetch failed: fetched 0 signals, 0 invites; \(error.localizedDescription, privacy: .public)")
            Self.callsLog.error("Wake signal fetch failed; reporting a placeholder call: \(error.localizedDescription, privacy: .public)")
            return .reportPlaceholder
        }
        // Judge freshness when the list is in hand, not when
        // the wake arrived: cold-start network time must not
        // eat the ring window.
        let now = UInt64(Date().timeIntervalSince1970)
        if users.isEmpty,
           let fetched = try? await withWakeTimeout({ try await client.getUsers() }) {
            users = fetched
        }
        let evaluation = PushWake.evaluate(
            signals: signals, users: users, now: now,
            ringingCallId: ringingCallId, myMemberHex: myPubkeyHex)
        VoIPPushManager.log.info("Wake decision: \(evaluation.logSummary, privacy: .public)")
        let decision = evaluation.decision
        switch decision {
        case .suppressDuplicate(let callId):
            // Already ringing in-app is ringable by definition:
            // that call is the wake's call, so leave the engine
            // and its ring exactly as they are.
            VoIPPushManager.log.info("Wake duplicates the in-app ring for call \(String(callId.prefix(8)), privacy: .public); attaching to the ringing call")
            Self.callsLog.info("Wake duplicates active call \(String(callId.prefix(8)), privacy: .public); leaving it alone, no new ring and no decline")
            return decision
        case .reportPlaceholder:
            VoIPPushManager.log.info("Wake found no live call waiting; reporting a placeholder call")
            return decision
        case .reportInvite(let callId, _, _):
            // Feed only the chosen call's own signals, its
            // invite first: signals for other calls (or a later
            // resolver, which the decision already excluded)
            // must not tear down or busy-decline this ring.
            var fedInvite = false
            for signal in signals where signal.call_id == callId {
                if signal.kind == "invite" {
                    if fedInvite { continue }
                    fedInvite = true
                } else if signal.kind != "candidate" {
                    continue
                }
                if signal.created_at > callCursor { callCursor = signal.created_at }
                guard handledCallSignals.markIfNew(signal) else { continue }
                await handleCallSignal(signal)
            }
            // Only a call the engine actually rings may go to
            // CallKit with the caller's name on it.
            if case .incoming(let id, _, _) = callPhase, id == callId {
                return decision
            }
            let phaseName = String(describing: callPhase)
            VoIPPushManager.log.info("Wake invite was not ringable; reporting a placeholder call (call \(String(callId.prefix(8)), privacy: .public), phase \(phaseName, privacy: .public))")
            return .reportPlaceholder
        }
    }

    /// Foreground/background transitions from the scene. In the
    /// foreground the in-app screen is the one ring; leaving the
    /// foreground with a call still ringing presents the bound
    /// CallKit call so the lock screen rings the same call.
    public func setAppActive(_ active: Bool) {
        voIPPushManager.isAppActive = active
        if active {
            // Retry a push registration that failed earlier
            // (logged in registerPendingPushToken, never shown).
            registerPendingPushToken()
        } else {
            voIPPushManager.appDidEnterBackground()
        }
    }

    /// CallKit answer: route into the engine's accept path. The
    /// manager has already marked this call answered via CallKit;
    /// an app answer for the same call id that is already
    /// connecting or live is that answer's echo and changes
    /// nothing.
    private func answerFromCallKit(callId: String) {
        if let active = activeCallIdHex, active == callId,
           (isConnectingOrInCall(callId: callId)) {
            Self.callsLog.info("Calls call \(String(callId.prefix(8)), privacy: .public) already answered via app; CallKit confirmed in sync")
            return
        }
        guard case .incoming(let id, _, _) = callPhase, id == callId else {
            VoIPPushManager.log.error("CallKit answer for call \(callId, privacy: .public) found no matching incoming call")
            return
        }
        if answeringCallIdHex == callId {
            Self.callsLog.info("CallKit answer for call \(String(callId.prefix(8)), privacy: .public) arrived while an answer is already in flight; the in-flight answer wins")
            return
        }
        Task { await answerCall(via: .callKit) }
    }

    private func isConnectingOrInCall(callId: String) -> Bool {
        switch callPhase {
        case .connecting(let id, _, _), .inCall(let id, _, _):
            return id == callId
        default:
            return false
        }
    }

    /// CallKit end: decline while ringing, end once active —
    /// both through the engine's existing signal paths.
    private func endFromCallKit(callId: String) {
        guard activeCallIdHex == callId else { return }
        if case .incoming = callPhase {
            declineCall()
        } else if callPhase.isActive {
            endCall()
        }
    }

    /// Refreshes parent detection and the device cache used for TV remote pass.
    /// House-only: the route is absent in a neighborhood.
    public func loadHouseholdMembers() async {
        guard !isClanFamily else { return }
        guard let client = signedClient else { return }
        let generation = familyGeneration
        do {
            let members = try await client.getHouseholdDevices()
            guard isCurrentFamily(generation: generation, client: client) else { return }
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
            guard isCurrentFamily(generation: generation, client: client) else { return }
            // Keep the last good members and device cache: clearing
            // them on a transient failure flips parent gating and
            // breaks call diagnosis. Surface the failure instead.
            warningMessage = "Could not load household members. \(FriendlyError.message(for: error))"
            RefreshStepContext.record(error: error, message: warningMessage)
        }
    }

    // MARK: Your devices

    /// Loads my own devices (`GET /devices?member=` for my own
    /// member pubkey). On failure the last good list stays and
    /// `myDevicesError` says what happened in plain words, so a
    /// failed load is never rendered as an empty list.
    public func loadMyDevices() async {
        guard let client = signedClient, let me = myPubkeyHex else { return }
        let generation = familyGeneration
        isLoadingMyDevices = true
        defer { isLoadingMyDevices = false }
        do {
            let fetched = try await client.listDevices(memberHex: me)
            guard isCurrentFamily(generation: generation, client: client) else { return }
            myDevices = fetched
            myDevicesError = nil
        } catch {
            guard isCurrentFamily(generation: generation, client: client) else { return }
            myDevicesError = FriendlyError.message(for: error)
        }
    }

    /// Whether this viewer may revoke `target` member's devices:
    /// founder only, founder never a target. Mirrors the
    /// monitoring master-switch gate (`canChangeMonitoring`).
    public func canRevokeDevice(target: FamilyMemberRole) -> Bool {
        FamilyPermissions.canRevokeDevice(
            viewerRole: myFamilyRole, viewerMember: myPubkeyHex, target: target)
    }

    /// Devices the box lists for `member`, for the founder
    /// revoke list in their permissions sheet.
    public func householdDevices(forMember member: String) -> [NodeDevice] {
        householdMembers.first {
            $0.member.caseInsensitiveCompare(member) == .orderedSame
        }?.devices ?? []
    }

    /// Revokes one device of another member (`POST
    /// /devices/revoke`, founder mode), then reloads so the
    /// screen shows the box's state. Only the founder may do
    /// this; the founder is never a valid target, including by
    /// themself, and there is no self-revocation. The box
    /// answers "revoked" or "already_revoked"; both are success
    /// here. Every refusal — local gating or the box's — is
    /// surfaced in plain words, never swallowed. Returns true
    /// when the box accepted the revoke.
    @discardableResult
    public func revokeDevice(memberPubkey: String, device: NodeDevice) async -> Bool {
        guard let target = familyRoles.first(where: {
            $0.member.caseInsensitiveCompare(memberPubkey) == .orderedSame
        }), canRevokeDevice(target: target) else {
            let message = "Only the founder can revoke a device."
            deviceRevokeError = message
            errorMessage = message
            return false
        }
        guard let client = signedClient else {
            let message = "Not connected to the family box."
            deviceRevokeError = message
            errorMessage = message
            return false
        }
        let generation = familyGeneration
        deviceRevokeError = nil
        do {
            _ = try await client.revokeDevice(
                memberPubkey: memberPubkey, devicePubkey: device.device_pubkey)
        } catch {
            guard isCurrentFamily(generation: generation, client: client) else { return false }
            let message = FriendlyError.message(for: error)
            deviceRevokeError = message
            errorMessage = message
            return false
        }
        guard isCurrentFamily(generation: generation, client: client) else { return false }
        await loadHouseholdMembers()
        await loadMyDevices()
        return true
    }

    // MARK: Backup key (brief BK2)

    /// True when a newly registered backup key's file still has
    /// to be saved: registration alone is not success.
    public var backupFileSavePending: Bool { pendingBackupFileData != nil }

    /// Loads the box's registered backup-key state for the
    /// Backup key section. Failures land in `backupKeyError` in
    /// plain words; the last good state is kept.
    public func loadBackupKeyStatus() async {
        guard signedClient != nil, myPubkeyHex != nil else { return }
        let generation = familyGeneration
        let manager = currentEnrollmentManager()
        isBackupKeyBusy = true
        defer { isBackupKeyBusy = false }
        do {
            let status = try await manager.registeredBackupKey()
            guard familyGeneration == generation else { return }
            backupKeyStatus = status
            backupKeyError = nil
        } catch {
            guard familyGeneration == generation else { return }
            backupKeyError = FriendlyError.message(for: error)
        }
    }

    /// Creates (or replaces) the backup key: generates a fresh
    /// keypair, registers it, then builds the encrypted backup
    /// file. This does NOT declare success: the file is held as
    /// pending until `confirmBackupFileSaved()`. Anyone with the
    /// file + passphrase can become this member, so the save step
    /// is required, never skippable in copy.
    public func createBackupKey(passphrase: String) async {
        let trimmed = passphrase
        guard !trimmed.isEmpty else {
            backupKeyError = "Choose a passphrase for your backup file."
            return
        }
        guard signedClient != nil else {
            backupKeyError = "Not connected to the family box."
            return
        }
        let generation = familyGeneration
        let manager = currentEnrollmentManager()
        isBackupKeyBusy = true
        defer { isBackupKeyBusy = false }
        do {
            let identity = try activeIdentity()
            let backup = try await manager.registerNewBackupKey()
            let file = try TinyWebBackupFile.make(
                member: identity.member,
                backup: backup,
                passphrase: trimmed,
                createdAt: UInt64(Date().timeIntervalSince1970)
            )
            let data = try file.encoded()
            guard familyGeneration == generation else { return }
            let url = FamilyStateManifest.backupTempFileURL()
            try data.write(to: url, options: .atomic)
            pendingBackupFileData = data
            pendingBackupFileURL = url
            backupKeyError = nil
        } catch {
            guard familyGeneration == generation else { return }
            backupKeyError = Self.backupPlainMessage(for: error)
        }
    }

    /// The member confirms the backup file is saved somewhere
    /// safe: only now is the new backup key treated as done.
    /// Reloads the registered state from the box.
    public func confirmBackupFileSaved() async {
        pendingBackupFileData = nil
        pendingBackupFileURL = nil
        await loadBackupKeyStatus()
    }

    /// Drops the pending-save prompt without claiming success.
    /// The registration (if any) stays whatever the box says, so
    /// the registered state is reloaded to show the truth.
    public func dismissPendingBackupFile() async {
        pendingBackupFileData = nil
        pendingBackupFileURL = nil
        await loadBackupKeyStatus()
    }

    /// Removes the registered backup key (DELETE). Saved backup
    /// files stop working. Failures are plain, never swallowed.
    public func removeBackupKey() async {
        guard signedClient != nil else {
            backupKeyError = "Not connected to the family box."
            return
        }
        let generation = familyGeneration
        let manager = currentEnrollmentManager()
        isBackupKeyBusy = true
        defer { isBackupKeyBusy = false }
        do {
            try await manager.removeBackupKey()
            guard familyGeneration == generation else { return }
            pendingBackupFileData = nil
            pendingBackupFileURL = nil
            backupKeyError = nil
        } catch {
            guard familyGeneration == generation else { return }
            backupKeyError = Self.backupPlainMessage(for: error)
            return
        }
        await loadBackupKeyStatus()
    }

    /// Plain words for backup-file failures; node/transport
    /// failures go through the shared FriendlyError mapping.
    public static func backupPlainMessage(for error: Error) -> String {
        switch error {
        case BackupFileError.emptyPassphrase:
            return "Enter the passphrase for your backup file."
        case BackupFileError.decryptionFailed:
            return "That passphrase doesn't open this backup file. Check it and try again."
        case BackupFileError.malformedFile, BackupFileError.unsupportedKind,
             BackupFileError.unsupportedVersion, BackupFileError.unsupportedKDF,
             BackupFileError.unsupportedCipher, BackupFileError.keyMismatch,
             BackupFileError.invalidSeed:
            return "That isn't a tinyweb backup file. Pick the backup file you saved and try again."
        case BackupKeyError.backupKeyEqualsMemberKey:
            return "That backup key is the same as your member key. Try again."
        default:
            return FriendlyError.message(for: error)
        }
    }

    // MARK: Recovery with a backup (brief BK2)

    /// Recovers this member on a new phone: decrypts the backup
    /// file, restores the member key, generates a NEW device
    /// keypair with this phone's usual label, and asks the box to
    /// bless it with the backup key. Nothing is kept locally
    /// unless the box accepts: the restored keys live in a
    /// throwaway store until the blessing succeeds, so a refusal
    /// leaves this phone exactly as unenrolled as it was.
    public func recoverWithBackup(
        fileData: Data, passphrase: String, displayName: String
    ) async {
        let name = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            backupRecoveryError = "Enter your name."
            return
        }
        guard !passphrase.isEmpty else {
            backupRecoveryError = "Enter the passphrase for your backup file."
            return
        }
        isRecoveringWithBackup = true
        defer { isRecoveringWithBackup = false }
        backupRecoveryError = nil
        let keys: (member: TWSignKeyPair, backup: TWSignKeyPair)
        do {
            let file = try TinyWebBackupFile.decoded(from: fileData)
            keys = try file.decrypt(passphrase: passphrase)
        } catch {
            backupRecoveryError = Self.backupPlainMessage(for: error)
            return
        }
        // Recovery blesses against the configured box only: with
        // no box named, refuse visibly (nothing is kept locally).
        guard let nodeURL = configuration.baseURL else {
            backupRecoveryError = TinyWebClientConfiguration.missingBaseURLMessage
            return
        }
        let label = Self.currentDeviceLabel()
        let tempStore = InMemoryEnrollmentStore()
        let tempManager = currentEnrollmentManager().managerForFamily(
            store: tempStore, nodeURL: nodeURL)
        do {
            let device = try SodiumKit.generateSignKeyPair()
            let now = UInt64(Date().timeIntervalSince1970)
            let blessing = try BackupBlessing.make(
                memberPubkey: keys.member.publicKey,
                devicePubkey: device.publicKey,
                deviceLabel: label,
                timestamp: now,
                backup: keys.backup
            )
            _ = try await tempManager.backupApprove(blessing)
            // The box trusts this phone now: persist the restored
            // identity as an enrolled family, exactly like a
            // completed join. Nothing before this point was kept.
            let meta = EnrollmentMeta(
                displayName: name,
                deviceLabel: label,
                memberPubkey: keys.member.publicKey.twHex,
                devicePubkey: device.publicKey.twHex,
                phase: .enrolled,
                enrolledAt: now
            )
            try tempStore.saveMemberSeed(keys.member.seed)
            try tempStore.saveDeviceSeed(device.seed)
            try tempStore.saveMeta(meta)
            let record = try newFamilyRecord(nodeURL: nodeURL, tempStore: tempStore)
            try familyStore.addFamily(record, makeActive: false)
            await switchFamily(id: record.id)
            if familyStore.activeFamilyId == record.id {
                backupRecoveryError = nil
            }
        } catch {
            backupRecoveryError = Self.backupPlainMessage(for: error)
        }
    }

    public func loadAnnouncements() async {
        guard let client = signedClient else { return }
        let generation = familyGeneration
        var firstError: Error?
        var fromEndpoint: [NodeAnnouncement] = []
        do {
            let listed = try await client.getAnnouncements()
            fromEndpoint = listed.sorted { $0.created_at > $1.created_at }
        } catch { firstError = error }
        var fromRecent: [NodeAnnouncement] = []
        if let deviceHex = meta?.devicePubkey {
            do {
                let envelopes = try await client.getContentRecent(
                    forHex: deviceHex,
                    contentType: TinyWebContentType.announcement,
                    limit: 20
                )
                for fetched in envelopes where fetched.content_type == TinyWebContentType.announcement {
                    guard let bytes = try? TinyWebHex.decode(fetched.envelope),
                          var node = Announcements.nodeAnnouncement(inEnvelopeBytes: bytes)
                    else { continue }
                    // The envelope names only the authoring device;
                    // the member comes from the household roster.
                    if node.member_pubkey.isEmpty,
                       let member = PhotoComments.memberHex(
                        forDeviceHex: node.device_pubkey, in: householdMembers) {
                        node.member_pubkey = member
                    }
                    fromRecent.append(node)
                }
            } catch { if firstError == nil { firstError = error } }
        }
        guard isCurrentFamily(generation: generation, client: client) else { return }
        if let firstError {
            // Keep the last good list: a failed load must not
            // masquerade as "no announcements".
            warningMessage = "Could not load announcements. \(FriendlyError.message(for: firstError))"
            RefreshStepContext.record(error: firstError, message: warningMessage)
            return
        }
        announcements = Announcements.merge(fromEndpoint, with: fromRecent)
    }

    /// Posts one house-wide announcement (parents only on the box).
    public func postAnnouncement(text: String) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            intercomNotice = "Write something to announce."
            return
        }
        guard trimmed.count <= Announcements.maxTextLength else {
            intercomNotice = "That announcement is too long."
            return
        }
        guard canPostAnnouncement else {
            intercomNotice = isClanFamily
                ? "Only clan admins can announce here."
                : "Only parents can use the intercom."
            return
        }
        guard let client = signedClient else {
            intercomNotice = "Not connected to the family box."
            return
        }
        intercomNotice = nil
        do {
            let identity = try activeIdentity()
            let bytes = try Announcements.buildEnvelope(
                text: trimmed,
                identity: identity, now: nextStamp()
            )
            try await client.submitContent(bytes)
            if let familyId = houseFamilyId {
                announcementDismissStore.clearDismissed(familyId: familyId)
            }
            await loadAnnouncements()
        } catch {
            intercomNotice = FriendlyError.message(for: error)
        }
    }

    public func dismissHouseAnnouncement(_ announcement: NodeAnnouncement) {
        guard let familyId = houseFamilyId else { return }
        announcementDismissStore.dismiss(
            familyId: familyId, announcementId: announcement.id)
    }

    // MARK: Chore chart

    /// True when this phone belongs to the kid a chore is
    /// assigned to (the only member the box lets mark it done).
    public func isMyChore(_ chore: NodeChore) -> Bool {
        guard let me = myPubkeyHex else { return false }
        return me.lowercased() == chore.kid_pubkey.lowercased()
    }

    /// Fetches `GET /chores`. A failure keeps the last-good chart
    /// and records `choresError` — the chart must show itself
    /// unavailable in plain words, never as "no chores".
    public func loadChores() async {
        guard !isClanFamily else { return } // house-only route
        guard let client = signedClient else { return }
        let generation = familyGeneration
        do {
            let fetched = try await client.getChores()
            guard isCurrentFamily(generation: generation, client: client) else { return }
            chores = fetched
            choresError = nil
        } catch {
            guard isCurrentFamily(generation: generation, client: client) else { return }
            choresError = FriendlyError.message(for: error)
            RefreshStepContext.record(error: error, message: nil)
        }
    }

    /// Adds a chore for one kid (parents only — the box enforces
    /// it too, and a refusal lands in `choreNotice` in plain words).
    public func createChore(title: String, kidPubkeyHex: String, repeatKind: ChoreRepeat) async {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            choreNotice = "Give the chore a name first."
            return
        }
        guard trimmed.utf8.count <= 512 else {
            choreNotice = "That chore name is too long."
            return
        }
        guard !kidPubkeyHex.isEmpty else {
            choreNotice = "Choose who the chore is for."
            return
        }
        guard iAmHouseholdParent else {
            choreNotice = "Only parents can add chores."
            return
        }
        guard let client = signedClient else {
            choreNotice = "Not connected to the family box."
            return
        }
        choreNotice = nil
        do {
            let identity = try activeIdentity()
            let bytes = try Chores.buildDefinitionEnvelope(
                title: trimmed, kidPubkeyHex: kidPubkeyHex,
                repeatKind: repeatKind, identity: identity)
            try await client.submitChoreDefinition(bytes)
            await loadChores()
        } catch {
            choreNotice = FriendlyError.message(for: error)
        }
    }

    /// The assigned kid says the chore is done; a parent checks it.
    public func markChoreDone(_ chore: NodeChore) async {
        await postChoreUpdate(chore, action: .markDone)
    }

    /// A parent confirms a chore that is waiting to be checked.
    public func confirmChore(_ chore: NodeChore) async {
        await postChoreUpdate(chore, action: .confirm)
    }

    /// A parent sends a chore back to "to do".
    public func reopenChore(_ chore: NodeChore) async {
        await postChoreUpdate(chore, action: .reopen)
    }

    /// A parent takes a chore off the chart.
    public func deleteChore(_ chore: NodeChore) async {
        await postChoreUpdate(chore, action: .delete)
    }

    /// Posts one type-182 update and refreshes the chart. The UI
    /// only offers each action to the member the box allows, but
    /// the box is the real gate: any refusal surfaces here in
    /// plain words instead of failing silently.
    private func postChoreUpdate(_ chore: NodeChore, action: ChoreUpdateAction) async {
        switch action {
        case .markDone:
            guard isMyChore(chore) else {
                choreNotice = "Only \(userName(forPubkeyHex: chore.kid_pubkey)) can mark this chore done."
                return
            }
        case .confirm, .reopen, .delete:
            guard iAmHouseholdParent else {
                choreNotice = "Only parents can check chores."
                return
            }
        }
        guard let client = signedClient else {
            choreNotice = "Not connected to the family box."
            return
        }
        choreNotice = nil
        do {
            let identity = try activeIdentity()
            let bytes = try Chores.buildUpdateEnvelope(
                choreId: chore.chore_id, action: action, identity: identity)
            try await client.submitChoreUpdate(bytes)
            await loadChores()
        } catch {
            choreNotice = FriendlyError.message(for: error)
        }
    }

    private func devices(forMemberHex memberHex: String) async -> [String] {
        guard let familyId = activeFamilyId else { return [] }
        let key = FamilyStateManifest.blobCacheKey(familyId: familyId, blobId: memberHex)
        if let cached = householdDeviceCache[key], !cached.isEmpty { return cached }
        if householdMembers.isEmpty {
            await loadHouseholdMembers()
        }
        return householdDeviceCache[key] ?? []
    }

    private func sendSignal(
        kind: String, callId: Data, toMember: Data, toDevice: Data,
        fingerprint: String = "", payload: String = ""
    ) async {
        guard let client = signedClient else {
            Self.callsLog.error("Call signal \(kind, privacy: .public) could not be sent: no signed connection to the box")
            return
        }
        do {
            let identity = try activeIdentity()
            let bytes = try Calls.buildSignalEnvelope(
                callId: callId, kind: kind,
                toMemberPubkey: toMember, toDevicePubkey: toDevice,
                mediaFingerprint: fingerprint, payload: payload,
                identity: identity
            )
            try await client.submitCallSignal(bytes)
        } catch {
            Self.callsLog.error("Call signal \(kind, privacy: .public) failed to send: \(error.localizedDescription, privacy: .public)")
            // Only terminal signaling failures reach the user:
            // a failed invite/accept means the call does not
            // happen, while candidate/restart trickle failures
            // (dozens per call) must not banner over a healthy
            // call, and end/decline failures tear down locally
            // anyway — the call is already ending.
            if kind == "invite" || kind == "accept" {
                surface(error)
            }
        }
    }

    private func sendSignalToPeer(kind: String, fingerprint: String = "", payload: String = "") async {
        guard let callIdHex = activeCallIdHex,
              let peerMember = activePeerMemberHex,
              let peerDevice = activePeerDeviceHex,
              let callId = try? TinyWebHex.decode(callIdHex),
              let toMember = try? TinyWebHex.decode(peerMember),
              let toDevice = try? TinyWebHex.decode(peerDevice) else {
            Self.callsLog.error("Call signal \(kind, privacy: .public) could not be sent: the call is not addressed yet")
            return
        }
        await sendSignal(kind: kind, callId: callId, toMember: toMember, toDevice: toDevice, fingerprint: fingerprint, payload: payload)
    }

    /// One gathered local candidate, sent promptly as its own
    /// candidate signal (trickle). A candidate that arrives
    /// before the call is addressed is queued and flushed by
    /// `flushQueuedLocalCandidates()` as soon as it is.
    public func handleLocalCandidate(_ json: String) async {
        guard callPhase.isActive, activeCallIdHex != nil,
              activePeerMemberHex != nil, activePeerDeviceHex != nil else {
            queuedLocalCandidates.append(json)
            Self.callsLog.info("Local candidate gathered before the call was addressed; queued (\(self.queuedLocalCandidates.count, privacy: .public) waiting)")
            return
        }
        localCandidatesSent += 1
        let type = Calls.candidateType(fromJSON: json)
        Self.callsLog.info("Local candidate \(self.localCandidatesSent, privacy: .public) (\(type, privacy: .public)) sent")
        await sendSignalToPeer(kind: "candidate", payload: json)
    }

    private func flushQueuedLocalCandidates() async {
        guard !queuedLocalCandidates.isEmpty else { return }
        let queued = queuedLocalCandidates
        queuedLocalCandidates = []
        Self.callsLog.info("Sending \(queued.count, privacy: .public) queued local candidate(s) now that the call is addressed")
        for json in queued { await handleLocalCandidate(json) }
    }

    /// Relay servers for a new peer connection: cached for up
    /// to an hour; empty on any fetch failure (local-network ICE
    /// only; never blocks the call). Only the relay count is logged.
    private func relayIceServers() async -> [IceServerConfig] {
        let relay = await turnCaches.cacheFor(familyId: activeFamilyId).resolve { [weak self] in
            guard let client = self?.signedClient else {
                throw TinyWebClientError.missingIdentity
            }
            let credentials = try await client.getTurnCredentials()
            return CallIceConfiguration.servers(from: credentials)
        }
        let servers = relay
        Self.callsLog.info("Relay servers included in call setup: \(CallIceConfiguration.relayCount(in: servers), privacy: .public)")
        return servers
    }

    private func resetCallReliability(isCaller: Bool) {
        isOriginalCaller = isCaller
        restartMachine = CallRestartStateMachine(isCaller: isCaller)
        isReconnecting = false
        callQuality = .good
        lastCallStats = nil
        callStatsPosted = false
        callStartedAt = Date()
        reconnectTask?.cancel()
        reconnectTask = nil
        restartOfferTask?.cancel()
        restartOfferTask = nil
    }

    private func applyRestartAction(_ action: CallRestartStateMachine.Action) {
        switch action {
        case .none:
            break
        case .showReconnecting:
            isReconnecting = true
            scheduleReconnectWatchdog(seconds: CallRestartStateMachine.reconnectGraceSeconds)
        case .makeRestartOffer(let attempt):
            isReconnecting = true
            Self.callsLog.info("ICE restart attempt \(attempt, privacy: .public) of \(CallRestartStateMachine.maxAttempts, privacy: .public): making a restart offer")
            restartOfferTask?.cancel()
            restartOfferTask = Task { [weak self] in
                guard let self, let engine = self.callEngine else { return }
                do {
                    let offer = try await engine.makeRestartOffer()
                    await self.sendSignalToPeer(kind: "restart", fingerprint: offer.fingerprint, payload: offer.sdp)
                    self.scheduleReconnectWatchdog(seconds: 8)
                } catch {
                    Self.callsLog.error("ICE restart offer failed: \(error.localizedDescription, privacy: .public)")
                    self.scheduleReconnectWatchdog(seconds: 8)
                }
            }
        case .waitForRestart(let attempt):
            isReconnecting = true
            Self.callsLog.info("Waiting for a restart offer (watch \(attempt, privacy: .public) of \(CallRestartStateMachine.maxAttempts, privacy: .public))")
            scheduleReconnectWatchdog(seconds: 8)
        case .recovered:
            isReconnecting = false
            reconnectTask?.cancel()
            reconnectTask = nil
            Self.callsLog.info("Connection recovered; continuing the same call")
        case .giveUp:
            Self.callsLog.error("Connection lost after \(CallRestartStateMachine.maxAttempts, privacy: .public) restart attempts; ending the call")
            errorMessage = "The connection was lost."
            Task { [weak self] in
                await self?.sendSignalToPeer(kind: "end")
                self?.teardownCall(reason: "connection lost", endedReason: "connection-lost")
            }
        }
    }

    private func scheduleReconnectWatchdog(seconds: TimeInterval) {
        reconnectTask?.cancel()
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard let self, !Task.isCancelled, self.callPhase.isActive else { return }
            self.applyRestartAction(self.restartMachine.handleReconnectTimeout())
        }
    }

    private func startCallStatsSampling() {
        callStatsTask?.cancel()
        callStatsTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard let self, !Task.isCancelled, self.callPhase.isActive,
                      let engine = self.callEngine else { return }
                if let snapshot = await engine.getStatsSnapshot() {
                    self.lastCallStats = snapshot
                    self.callQuality = snapshot.quality
                }
            }
        }
    }

    /// Best-effort stats summary for a call that is ending;
    /// a failure here is logged and never affects hang-up.
    private func postCallStatsIfNeeded(endedReason: String) {
        guard !callStatsPosted, let callId = activeCallIdHex else { return }
        callStatsPosted = true
        guard let client = signedClient else { return }
        let duration = callStartedAt.map { Date().timeIntervalSince($0) } ?? 0
        let summary = CallStatsSummary(
            callId: callId,
            role: isOriginalCaller ? "caller" : "callee",
            durationSeconds: duration,
            path: lastCallStats?.path.rawValue ?? CallPath.unknown.rawValue,
            packetsLostPct: lastCallStats?.packetsLostPct ?? 0,
            jitterMs: lastCallStats?.jitterMs ?? 0,
            rttMs: lastCallStats?.rttMs ?? 0,
            endedReason: endedReason,
            devicePubkey: client.identity?.devicePubkeyHex ?? meta?.devicePubkey ?? ""
        )
        Task {
            do {
                try await client.postCallStats(summary)
            } catch {
                Self.callsLog.error("Call stats post failed (ignored): \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private func requestMediaPermission(_ type: AVMediaType) async -> Bool {
        if let mediaPermissionRequester { return await mediaPermissionRequester(type) }
        return await AVCaptureDevice.requestAccess(for: type)
    }

    /// Knock to call: from a person's room or your chat with them.
    public func startCall(partnerHex: String, media: CallMedia) async {
        // Claim synchronously: the phase stays `.idle` across the
        // permission and device lookups below, so a double-tap in
        // that window must not start a second call. The claim is
        // held for the whole setup and released on return, by
        // which point the phase itself (`outgoing` onwards) or
        // teardown (back to `.idle` after a failure) is the guard.
        guard callPhase == .idle, !isStartingOutgoingCall else { return }
        isStartingOutgoingCall = true
        defer { isStartingOutgoingCall = false }
        // The lobby owns the shared audio session while joined
        // (H19); a call must not stomp that claim.
        guard !isInGameRoomLobby else {
            errorMessage = "Leave the game-room lobby before making a call."
            return
        }
        guard let client = signedClient else { return }
        _ = client
        if media == .video {
            guard await requestMediaPermission(.video) else {
                errorMessage = "Camera permission is needed for a video call."
                return
            }
        }
        guard await requestMediaPermission(.audio) else {
            errorMessage = "Microphone permission is needed for a call."
            return
        }
        let deviceHexes = await devices(forMemberHex: partnerHex)
        guard let firstDevice = deviceHexes.first,
              let toMember = try? TinyWebHex.decode(partnerHex),
              let toDevice = try? TinyWebHex.decode(firstDevice) else {
            errorMessage = "No device found for them yet — they may not have the app open."
            return
        }
        let callId = Data((0..<16).map { _ in UInt8.random(in: UInt8.min...UInt8.max) })
        let callIdHex = callId.twHex
        // Address the call BEFORE the peer connection exists, so
        // candidates gathered while the offer is made (ICE starts
        // at setLocalDescription) already have somewhere to go.
        // Setting this after makeOffer dropped every early host
        // candidate: the send closure saw an idle, unaddressed
        // call and discarded them, so no candidate signal was
        // ever sent on the outgoing path.
        activeCallIdHex = callIdHex
        activePeerMemberHex = partnerHex
        activePeerDeviceHex = firstDevice
        invitedPeerDeviceHexes = deviceHexes.map { $0.lowercased() }
        declinedPeerDeviceHexes = []
        acceptedPeerDeviceHex = nil
        callConnected = false
        localCandidatesSent = 0
        remoteCandidatesReceived = 0
        callPhase = .outgoing(callId: callIdHex, partnerHex: partnerHex, media: media)
        isMuted = false
        isSpeakerOn = media == .video
        resetCallReliability(isCaller: true)
        // Place the call through CallKit (CXStartCallAction)
        // before the engine starts: that action is what makes
        // CallKit activate the audio session for an outgoing
        // call. Without it the call connects silently.
        voIPPushManager.startOutgoingCall(
            callId: callIdHex, handle: userName(forPubkeyHex: partnerHex),
            hasVideo: media == .video)
        let iceServers = await relayIceServers()
        guard case .outgoing(let stillId, _, _) = callPhase, stillId == callIdHex else { return }
        let engine = makeEngine()
        callEngine = engine
        engine.prepare(wantsVideo: media == .video, iceServers: iceServers)
        startCallStatsSampling()
        localVideoTrack = engine.localVideoTrackForPreview
        do {
            let offer = try await engine.makeOffer()
            guard !offer.sdp.isEmpty, !offer.fingerprint.isEmpty else {
                throw CallEngineError.noDescription
            }
            // One invite per device of theirs, same call_id.
            for deviceHex in deviceHexes {
                if let device = try? TinyWebHex.decode(deviceHex) {
                    await sendSignal(kind: "invite", callId: callId, toMember: toMember, toDevice: device, fingerprint: offer.fingerprint, payload: offer.sdp)
                }
            }
            _ = toDevice
            Self.callsLog.info("Outgoing invite sent for call \(String(callIdHex.prefix(8)), privacy: .public) to \(deviceHexes.count, privacy: .public) device(s)")
            await flushQueuedLocalCandidates()
            scheduleOutgoingTimeout(callIdHex: callIdHex, partnerHex: partnerHex)
        } catch {
            Self.callsLog.error("Outgoing call \(String(callIdHex.prefix(8)), privacy: .public) failed to start: \(error.localizedDescription, privacy: .public)")
            errorMessage = "Could not start the call. \(FriendlyError.message(for: error))"
            teardownCall(reason: "outgoing failed")
        }
    }

    public func answerCall(via path: CallAnswerPath = .app) async {
        guard case .incoming(let callIdHex, let partnerHex, let media) = callPhase,
              let offerSDP = pendingOfferSDP else { return }
        // One answer per call, claimed synchronously before the
        // first await. Until now the phase stayed `.incoming`
        // across the permission checks and the relay fetch below,
        // so a second tap (or a CallKit answer racing the in-app
        // tap) re-entered here, built a second peer connection,
        // and posted a second accept with a different SDP session
        // id; the two sessions then fought and the call never
        // connected. Both presentations already funnel into this
        // one method (CallKit via `answerFromCallKit`), so this
        // claim is the single gate for both.
        if answeringCallIdHex == callIdHex {
            Self.callsLog.info("Calls duplicate answer for call \(String(callIdHex.prefix(8)), privacy: .public) ignored; an answer is already in flight")
            return
        }
        answeringCallIdHex = callIdHex
        if path == .app {
            Self.callsLog.info("Calls in-app answer tapped call \(String(callIdHex.prefix(8)), privacy: .public)")
        }
        Self.callsLog.info("Answered call \(String(callIdHex.prefix(8)), privacy: .public) at \(Date().timeIntervalSince1970, privacy: .public); starting the engine")
        // Fingerprint binding: the signed fingerprint must match
        // the fingerprint inside their SDP before we answer.
        if let signed = pendingOfferFingerprint,
           !Calls.fingerprintMatchesSDP(signed, sdp: offerSDP) {
            let sdpFingerprint = Calls.fingerprint(fromSDP: offerSDP) ?? ""
            VoIPPushManager.log.error("Fingerprint mismatch auto-decline call \(String(callIdHex.prefix(8)), privacy: .public): signed \(Calls.fingerprintPrefix(signed), privacy: .public) vs SDP \(Calls.fingerprintPrefix(sdpFingerprint), privacy: .public) — signed fingerprint does not match SDP fingerprint")
            await declineCallInternal()
            errorMessage = "That call could not be verified, so it was declined."
            return
        }
        if media == .video {
            guard await requestMediaPermission(.video) else {
                // Still ringing: release the claim so the person
                // can grant the permission and tap Answer again.
                answeringCallIdHex = nil
                errorMessage = "Camera permission is needed for a video call."
                return
            }
        }
        guard await requestMediaPermission(.audio) else {
            answeringCallIdHex = nil
            errorMessage = "Microphone permission is needed for a call."
            return
        }
        // Resolve CallKit at the tap, before any network or
        // media setup: answering in the app performs the
        // CallKit answer action for the bound UUID at once, so
        // the banner stops and CallKit activates the audio
        // session exactly as for a system-UI answer. (This was
        // previously done only after the answer was sent, so
        // the system ring — and its grip on the audio session —
        // outlived the setup; see VoIPPushManager.markAnswered.)
        // The result is deliberately not a second gate here: a
        // CallKit answer reaches this method already marked via
        // `.callKit` by the provider delegate, so `markAnswered`
        // returns false for that first, legitimate answer. The
        // `answeringCallIdHex` claim above is the duplicate gate.
        voIPPushManager.markAnswered(callId: callIdHex, via: path)
        localCandidatesSent = 0
        remoteCandidatesReceived = 0
        isMuted = false
        isSpeakerOn = media == .video
        resetCallReliability(isCaller: false)
        // Leave the ringing phase at the tap, not after the
        // answer is sent: the screen moves to "Connecting…" at
        // once (the first tap visibly does something), the
        // Answer button leaves the screen, and any later tap or
        // CallKit echo finds no `.incoming` call to re-answer.
        callPhase = .connecting(callId: callIdHex, partnerHex: partnerHex, media: media)
        let iceServers = await relayIceServers()
        guard case .connecting(let stillId, _, _) = callPhase, stillId == callIdHex,
              answeringCallIdHex == callIdHex else { return }
        let engine = makeEngine()
        callEngine = engine
        engine.prepare(wantsVideo: media == .video, iceServers: iceServers)
        startCallStatsSampling()
        localVideoTrack = engine.localVideoTrackForPreview
        do {
            try await engine.setRemoteOffer(offerSDP)
            Self.callsLog.info("Remote offer applied for call \(String(callIdHex.prefix(8)), privacy: .public); answering")
            let answer = try await engine.makeAnswer()
            guard !answer.sdp.isEmpty else { throw CallEngineError.noDescription }
            await sendSignalToPeer(kind: "accept", fingerprint: answer.fingerprint, payload: answer.sdp)
            Self.callsLog.info("Answer sent for call \(String(callIdHex.prefix(8)), privacy: .public)")
            await flushQueuedLocalCandidates()
            for candidate in queuedCandidates { await engine.addCandidate(json: candidate) }
            queuedCandidates = []
        } catch {
            Self.callsLog.error("Answering call \(String(callIdHex.prefix(8)), privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            errorMessage = "Could not answer the call. \(FriendlyError.message(for: error))"
            teardownCall(reason: "answer failed")
        }
    }

    public func declineCall() {
        Task { await declineCallInternal() }
    }

    private func declineCallInternal() async {
        guard case .incoming(let callIdHex, _, _) = callPhase else { return }
        Self.callsLog.info("Calls in-app decline tapped call \(String(callIdHex.prefix(8)), privacy: .public)")
        callRingTask?.cancel()
        await sendSignalToPeer(kind: "decline")
        teardownCall(reason: "declined")
    }

    /// Hang up / cancel from any active phase. An unanswered
    /// outgoing call that I cancel records no note for me; the
    /// other side's own timeout/end handles their side.
    public func endCall() {
        let wasOutgoingRinging: Bool
        if case .outgoing = callPhase { wasOutgoingRinging = true } else { wasOutgoingRinging = false }
        _ = wasOutgoingRinging
        Task {
            await sendSignalToPeer(kind: "end")
            teardownCall(reason: "ended")
        }
    }

    public func toggleMute() {
        isMuted.toggle()
        callEngine?.setMuted(isMuted)
    }

    public func toggleSpeaker() {
        isSpeakerOn.toggle()
        callEngine?.setSpeaker(isSpeakerOn)
    }

    public func toggleCamera() {
        isCameraOn.toggle()
        callEngine?.setCameraEnabled(isCameraOn)
    }

    public func flipCamera() {
        callEngine?.flipCamera()
    }

    private func makeEngine() -> CallEngine {
        let engine = callEngineFactory?() ?? CallEngine()
        engine.onLocalCandidate = { [weak self] json in
            Task { @MainActor in await self?.handleLocalCandidate(json) }
        }
        engine.onRemoteVideoTrack = { [weak self] track in
            Task { @MainActor in self?.remoteVideoTrack = track }
        }
        engine.onConnectionState = { [weak self] state in
            Task { @MainActor in
                guard let self else { return }
                Self.callsLog.info("Connection state changed to \(String(describing: state), privacy: .public)")
                switch state {
                case .connected:
                    self.applyRestartAction(self.restartMachine.handleConnected())
                    self.callConnected = true
                    if let partner = self.callPhase.partnerHex, let familyId = self.houseFamilyId {
                        self.missedCallStore.clear(familyId: familyId, memberHex: partner)
                    }
                    if let callId = self.activeCallIdHex, let partner = self.callPhase.partnerHex,
                       let media = self.callPhase.media {
                        self.callPhase = .inCall(callId: callId, partnerHex: partner, media: media)
                    }
                case .disconnected:
                    // A drop during a live call is not the end:
                    // show Reconnecting and let the watchdog
                    // decide on an ICE restart.
                    guard self.callConnected else { break }
                    self.applyRestartAction(self.restartMachine.handleDisconnected())
                case .failed:
                    if self.callConnected {
                        self.applyRestartAction(self.restartMachine.handleFailed())
                    } else {
                        self.errorMessage = "The call couldn't connect directly. Check you're both online and try again."
                        Task { await self.sendSignalToPeer(kind: "end"); self.teardownCall(reason: "connection failed") }
                    }
                case .closed:
                    break
                case .connecting:
                    break
                }
            }
        }
        return engine
    }

    private func scheduleOutgoingTimeout(callIdHex: String, partnerHex: String) {
        callRingTask?.cancel()
        callRingTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Calls.ringingTimeout * 1_000_000_000))
            guard let self, !Task.isCancelled else { return }
            if case .outgoing(let id, _, _) = self.callPhase, id == callIdHex {
                await self.sendSignalToPeer(kind: "end")
                // They never picked up: note in their room.
                self.markMissedCall(from: partnerHex)
                self.teardownCall(reason: "timeout")
            }
        }
    }

    private func scheduleIncomingTimeout(callIdHex: String, partnerHex: String) {
        callRingTask?.cancel()
        callRingTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Calls.ringingTimeout * 1_000_000_000))
            guard let self, !Task.isCancelled else { return }
            if case .incoming(let id, _, _) = self.callPhase, id == callIdHex {
                // Send nothing; the caller's end arrives. The
                // missed note is recorded here (and again,
                // harmlessly, when their end lands).
                self.markMissedCall(from: partnerHex)
                self.teardownCall(reason: "timeout")
            }
        }
    }

    /// The one cleanup funnel for a call that ended by any
    /// path: answered-then-ended, declined, missed, caller hung
    /// up, timeout, failure. Clears every per-call record for
    /// that call — the CallKit UUID mapping and answered record,
    /// the wake binding, the pending invite, candidate queues,
    /// and the state machine — so the next call, even from the
    /// same caller, starts completely clean. Dedupe everywhere
    /// keys on the call id only, so clearing by call id is all
    /// that is needed.
    private func teardownCall(reason: String = "ended", endedReason: String? = nil) {
        // An outgoing call that never connected (they did not
        // pick up, declined, or hung up while it rang) offers a
        // voice note for their room. Captured here, before the
        // per-call state below is cleared.
        if case .outgoing(let endedId, let partner, _) = callPhase, !callConnected,
           reason == "timeout" || reason == "declined" || reason == "remote ended" {
            voiceNoteOffer = VoiceNoteOffer(callIdHex: endedId, partnerHex: partner)
        }
        // Best-effort stats summary, posted before the per-call
        // state is cleared; hang-up never waits on it.
        postCallStatsIfNeeded(endedReason: endedReason ?? reason)
        reconnectTask?.cancel()
        reconnectTask = nil
        restartOfferTask?.cancel()
        restartOfferTask = nil
        callStatsTask?.cancel()
        callStatsTask = nil
        isReconnecting = false
        let endedCallId = activeCallIdHex
        // Keep CallKit in step however the call ended: remote
        // end/decline, a timeout, or the in-app End button.
        voIPPushManager.endReportedCall(reason: reason)
        callRingTask?.cancel()
        callRingTask = nil
        callEngine?.close()
        callEngine = nil
        localVideoTrack = nil
        remoteVideoTrack = nil
        pendingOfferSDP = nil
        pendingOfferFingerprint = nil
        pendingOfferFromDeviceHex = nil
        queuedCandidates = []
        queuedLocalCandidates = []
        if let endedCallId { earlyRemoteCandidates.removeValue(forKey: endedCallId) }
        localCandidatesSent = 0
        remoteCandidatesReceived = 0
        answeringCallIdHex = nil
        activeCallIdHex = nil
        activePeerMemberHex = nil
        activePeerDeviceHex = nil
        invitedPeerDeviceHexes = []
        declinedPeerDeviceHexes = []
        acceptedPeerDeviceHex = nil
        callConnected = false
        callStartedAt = nil
        lastCallStats = nil
        isMuted = false
        isSpeakerOn = false
        isCameraOn = true
        callPhase = .idle
        if let endedCallId {
            Self.callsLog.info("Calls ended (\(reason, privacy: .public)) call \(String(endedCallId.prefix(8)), privacy: .public)")
            Self.callsLog.info("Calls state cleared for call \(String(endedCallId.prefix(8)), privacy: .public)")
        }
    }

    /// Handles one polled signal. Busy calls auto-decline new
    /// invites (a repeat of the ringing invite is ignored, not
    /// declined); the fingerprint on an accept is checked here,
    /// and an invite's fingerprint is checked in `answerCall`
    /// when the call is answered, never before it rings.
    public func handleCallSignal(_ signal: NodeCallSignal) async {
        // Group-call pair signals never ring and never take the
        // 1:1 path: the mesh routes them, or swallows them when
        // I am not in that group call.
        if await handleGroupCallSignal(signal) { return }
        let now = UInt64(Date().timeIntervalSince1970)
        switch signal.kind {
        case "invite":
            // One decision for every delivery path: a second
            // copy of the active call's invite (the wake fetch
            // and the poll both deliver it on a cold start, in
            // any phase) is ignored, never busy-declined; only a
            // different call while busy is declined, and an old
            // invite is a missed call.
            switch Calls.inviteDisposition(
                signalCallId: signal.call_id, activeCallId: activeCallIdHex,
                hasActiveCall: callPhase.isActive || groupCallMesh != nil,
                createdAt: signal.created_at, now: now
            ) {
            case .ignoreDuplicate:
                Self.callsLog.info("Duplicate invite for active call \(String(signal.call_id.prefix(8)), privacy: .public) ignored; the call keeps ringing/connecting")
                return
            case .declineBusy:
                if let callId = try? TinyWebHex.decode(signal.call_id),
                   let toMember = try? TinyWebHex.decode(signal.from_member_pubkey),
                   let toDevice = try? TinyWebHex.decode(signal.from_device_pubkey) {
                    await sendSignal(kind: "decline", callId: callId, toMember: toMember, toDevice: toDevice)
                }
                return
            case .missedStale:
                markMissedCall(from: signal.from_member_pubkey)
                return
            case .ring:
                break
            }
            // No media gate on ringing: SDP/fingerprint are
            // validated in answerCall when the call is answered,
            // so an invite whose media does not validate yet
            // still rings with the caller's name.
            activeCallIdHex = signal.call_id
            activePeerMemberHex = signal.from_member_pubkey
            activePeerDeviceHex = signal.from_device_pubkey
            isOriginalCaller = false
            restartMachine = CallRestartStateMachine(isCaller: false)
            callStatsPosted = false
            if callStartedAt == nil { callStartedAt = Date() }
            pendingOfferSDP = signal.payload
            pendingOfferFingerprint = signal.media_fingerprint
            pendingOfferFromDeviceHex = signal.from_device_pubkey
            callConnected = false
            localCandidatesSent = 0
            remoteCandidatesReceived = 0
            queuedCandidates = (earlyRemoteCandidates.removeValue(forKey: signal.call_id) ?? [])
                .filter { $0.fromDevice.lowercased() == signal.from_device_pubkey.lowercased() }
                .map(\.payload)
            if !queuedCandidates.isEmpty {
                Self.callsLog.info("Invite for call \(String(signal.call_id.prefix(8)), privacy: .public) arrived with \(self.queuedCandidates.count, privacy: .public) remote candidate(s) already waiting; they will be applied after answering")
            }
            let incomingMedia = CallMedia.fromSDP(signal.payload)
            callPhase = .incoming(
                callId: signal.call_id, partnerHex: signal.from_member_pubkey,
                media: incomingMedia
            )
            // Bind the CallKit side to this same call id: one
            // incoming call, one identity everywhere. In the
            // foreground the binding stays silent (this screen
            // is the one ring); in the background CallKit
            // presents the same call.
            voIPPushManager.reportIncomingCall(
                callId: signal.call_id,
                callerName: userName(forPubkeyHex: signal.from_member_pubkey),
                hasVideo: incomingMedia == .video
            )
            Self.callsLog.info("Invite matched call \(String(signal.call_id.prefix(8)), privacy: .public); ringing at \(Date().timeIntervalSince1970, privacy: .public)")
            scheduleIncomingTimeout(callIdHex: signal.call_id, partnerHex: signal.from_member_pubkey)
        case "restart":
            // A restart offer for the active call, whenever it
            // arrives: apply it and answer with "accept" as
            // usual, keeping the same call id.
            guard let active = activeCallIdHex, active == signal.call_id,
                  callPhase.isActive else {
                Self.callsLog.error("Restart offer for call \(String(signal.call_id.prefix(8)), privacy: .public) arrived with no matching active call")
                return
            }
            guard !signal.payload.isEmpty else {
                Self.callsLog.error("Restart offer for call \(String(signal.call_id.prefix(8)), privacy: .public) was empty and could not be applied")
                return
            }
            guard Calls.fingerprintMatchesSDP(signal.media_fingerprint, sdp: signal.payload) else {
                Self.callsLog.error("Restart offer for call \(String(signal.call_id.prefix(8)), privacy: .public) failed fingerprint verification and was dropped")
                return
            }
            guard let engine = callEngine else {
                Self.callsLog.error("Restart offer for call \(String(signal.call_id.prefix(8)), privacy: .public) arrived with no peer connection and was dropped")
                return
            }
            _ = restartMachine.handleRestartOfferReceived()
            isReconnecting = true
            do {
                try await engine.setRemoteOffer(signal.payload)
                let answer = try await engine.makeAnswer()
                guard !answer.sdp.isEmpty else { throw CallEngineError.noDescription }
                activePeerDeviceHex = signal.from_device_pubkey
                await sendSignalToPeer(kind: "accept", fingerprint: answer.fingerprint, payload: answer.sdp)
                Self.callsLog.info("Restart answer sent for call \(String(signal.call_id.prefix(8)), privacy: .public)")
                scheduleReconnectWatchdog(seconds: 8)
            } catch {
                Self.callsLog.error("Restart offer for call \(String(signal.call_id.prefix(8)), privacy: .public) failed to apply: \(error.localizedDescription, privacy: .public)")
                scheduleReconnectWatchdog(seconds: 8)
            }
        case "accept":
            // The first answer arrives while outgoing; a restart
            // answer arrives while reconnecting/in a call.
            let isOutgoingAnswer: Bool = {
                if case .outgoing = callPhase { return true }
                return false
            }()
            let isRestartAnswer = isReconnecting || restartMachine.isReconnecting
            guard let active = activeCallIdHex, active == signal.call_id,
                  isOutgoingAnswer || isRestartAnswer else {
                Self.callsLog.error("Remote answer for call \(String(signal.call_id.prefix(8)), privacy: .public) arrived but no outgoing call is waiting for it")
                return
            }
            guard !signal.payload.isEmpty else {
                Self.callsLog.error("Remote answer for call \(String(signal.call_id.prefix(8)), privacy: .public) was empty and could not be applied")
                return
            }
            guard Calls.fingerprintMatchesSDP(signal.media_fingerprint, sdp: signal.payload) else {
                let sdpFingerprint = Calls.fingerprint(fromSDP: signal.payload) ?? ""
                VoIPPushManager.log.error("Fingerprint mismatch ending call \(String(signal.call_id.prefix(8)), privacy: .public): signed \(Calls.fingerprintPrefix(signal.media_fingerprint), privacy: .public) vs SDP \(Calls.fingerprintPrefix(sdpFingerprint), privacy: .public) — signed fingerprint does not match SDP fingerprint")
                await sendSignalToPeer(kind: "end")
                teardownCall(reason: "verification failed")
                errorMessage = "That call could not be verified, so it ended."
                return
            }
            do {
                guard let engine = callEngine else { throw CallEngineError.noPeerConnection }
                try await engine.setRemoteAnswer(signal.payload)
                Self.callsLog.info("Remote answer applied for call \(String(signal.call_id.prefix(8)), privacy: .public)")
                for candidate in queuedCandidates { await engine.addCandidate(json: candidate) }
                queuedCandidates = []
                activePeerDeviceHex = signal.from_device_pubkey
                // Pin the accepting device: candidates from any
                // other invited device are dropped from here on.
                acceptedPeerDeviceHex = signal.from_device_pubkey.lowercased()
                if isRestartAnswer {
                    // Same call continues; wait for connected.
                    scheduleReconnectWatchdog(seconds: 8)
                } else if let callId = activeCallIdHex, let partner = callPhase.partnerHex, let media = callPhase.media {
                    callPhase = .connecting(callId: callId, partnerHex: partner, media: media)
                }
            } catch {
                Self.callsLog.error("Remote answer for call \(String(signal.call_id.prefix(8)), privacy: .public) failed to apply: \(error.localizedDescription, privacy: .public)")
                errorMessage = "Could not connect the call. \(FriendlyError.message(for: error))"
                teardownCall(reason: "connect failed")
            }
        case "decline":
            guard let active = activeCallIdHex, active == signal.call_id else { return }
            if case .outgoing = callPhase, !invitedPeerDeviceHexes.isEmpty {
                // Multi-device outgoing: one device declining
                // (or auto-declining as busy) ends nothing while
                // another invited device is still ringing. Only
                // when every invited device has declined is the
                // call declined — single-device calls keep the
                // old first-decline behavior (one invited device).
                declinedPeerDeviceHexes.insert(signal.from_device_pubkey.lowercased())
                guard invitedPeerDeviceHexes.allSatisfy({
                    declinedPeerDeviceHexes.contains($0)
                }) else {
                    Self.callsLog.info("One device declined call \(String(signal.call_id.prefix(8)), privacy: .public); other invited device(s) still ringing")
                    return
                }
            }
            if case .outgoing = callPhase {
                // They declined: note in their room.
                if let partner = callPhase.partnerHex { markMissedCall(from: partner) }
                teardownCall(reason: "declined")
            } else if callPhase.isActive {
                teardownCall(reason: "declined")
            }
        case "end":
            guard let active = activeCallIdHex, active == signal.call_id else { return }
            let wasRingingIncoming: Bool
            if case .incoming = callPhase { wasRingingIncoming = true } else { wasRingingIncoming = false }
            let partner = callPhase.partnerHex
            if wasRingingIncoming, !callConnected, let partner {
                markMissedCall(from: partner)
            }
            if case .outgoing = callPhase, !callConnected, let partner {
                markMissedCall(from: partner)
            }
            teardownCall(reason: "remote ended")
        case "candidate":
            guard !signal.payload.isEmpty else {
                Self.callsLog.error("Remote candidate for call \(String(signal.call_id.prefix(8)), privacy: .public) was empty and was dropped")
                return
            }
            remoteCandidatesReceived += 1
            let receivedCount = remoteCandidatesReceived
            let candidateType = Calls.candidateType(fromJSON: signal.payload)
            guard let active = activeCallIdHex, active == signal.call_id else {
                // Bound this queue: expire anything older than
                // the ring window, and cap per call — candidates
                // for calls that never materialize must not
                // accumulate for the life of the process.
                let cutoff = now > Calls.ringWindow ? now - Calls.ringWindow : 0
                earlyRemoteCandidates = earlyRemoteCandidates.mapValues { entries in
                    entries.filter { $0.createdAt >= cutoff }
                }.filter { !$0.value.isEmpty }
                var entries = earlyRemoteCandidates[signal.call_id, default: []]
                entries.append((
                    payload: signal.payload,
                    fromDevice: signal.from_device_pubkey,
                    createdAt: signal.created_at))
                if entries.count > Self.maxEarlyCandidatesPerCall {
                    entries.removeFirst(entries.count - Self.maxEarlyCandidatesPerCall)
                }
                earlyRemoteCandidates[signal.call_id] = entries
                Self.callsLog.info("Remote candidate \(receivedCount, privacy: .public) (\(candidateType, privacy: .public)) arrived before its invite; queued")
                return
            }
            guard callPhase.isActive else {
                Self.callsLog.error("Remote candidate \(receivedCount, privacy: .public) (\(candidateType, privacy: .public)) arrived for an idle call and was dropped")
                return
            }
            // Device scoping: once an accept pinned the peer
            // device (or, for an incoming call, the invite did),
            // candidates from any other device are dropped. An
            // outgoing call with no accept yet has no pin, so
            // its candidates are still accepted as before.
            let isOutgoingRinging: Bool = {
                if case .outgoing = callPhase { return true }
                return false
            }()
            let pinnedDevice = acceptedPeerDeviceHex
                ?? (isOutgoingRinging ? nil : activePeerDeviceHex?.lowercased())
            if let pinnedDevice,
               signal.from_device_pubkey.lowercased() != pinnedDevice {
                Self.callsLog.error("Remote candidate \(receivedCount, privacy: .public) from a non-accepting device dropped for call \(String(signal.call_id.prefix(8)), privacy: .public)")
                return
            }
            Self.callsLog.info("Remote candidate \(receivedCount, privacy: .public) (\(candidateType, privacy: .public)) received")
            if case .incoming = callPhase {
                // No peer connection yet (it is made when we
                // answer); queue and apply after answering.
                queuedCandidates.append(signal.payload)
                Self.callsLog.info("Remote candidate \(receivedCount, privacy: .public) queued until the call is answered (\(self.queuedCandidates.count, privacy: .public) waiting)")
            } else if let engine = callEngine {
                await engine.addCandidate(json: signal.payload)
            } else {
                queuedCandidates.append(signal.payload)
                Self.callsLog.info("Remote candidate \(receivedCount, privacy: .public) queued until the peer connection exists (\(self.queuedCandidates.count, privacy: .public) waiting)")
            }
        default:
            break
        }
    }


    // MARK: Photo wall

    @Published public private(set) var wallPosts: [NodePhotoPost] = []
    @Published public private(set) var unseenPhotoCount: Int = 0
    /// Per-photo comments, keyed by lowercased blob id hex.
    @Published public private(set) var feedComments: [String: [NodePhotoComment]] = [:]
    @Published public private(set) var feedCommentErrors: [String: String] = [:]
    public let photoWallSeenStore = PhotoWallSeenStore()
    /// Last photo-wall refresh failure, shown in place of an
    /// empty wall; known-good posts are kept on failure.
    @Published public private(set) var photoWallError: String?
    /// Blobs whose image fetch failed, so the view can show a
    /// failure (and retry) instead of a spinner forever.
    @Published public private(set) var wallPhotoFailedIds: Set<String> = []
    /// True while a picked photo is being prepared and
    /// uploaded; the Add photo button disables and reads
    /// "Posting…" meanwhile.
    @Published public private(set) var isPostingWallPhoto: Bool = false
    /// Plain-words failure of the last photo post, shown as
    /// an error line in the feed; nil when the last post
    /// went through (the photo appearing is the message).
    @Published public private(set) var wallPhotoPostError: String?
    private var wallPhotoImageCache: [String: Data] = [:]

    /// Loads the wall feed. A failure keeps the last-good
    /// posts and records `photoWallError` - a transient outage
    /// must never render as "wall is empty".
    public func refreshPhotoPosts() async {
        guard let client = signedClient else { return }
        let generation = familyGeneration
        do {
            let fetched = try await client.getPhotoPosts()
            guard isCurrentFamily(generation: generation, client: client) else { return }
            wallPosts = fetched.sorted {
                if $0.created_at != $1.created_at { return $0.created_at > $1.created_at }
                return $0.blob_id > $1.blob_id
            }
            photoWallError = nil
            recomputeUnseenPhotoCount()
        } catch {
            guard isCurrentFamily(generation: generation, client: client) else { return }
            Self.callsLog.error("Photo wall fetch failed; keeping last known wall: \(error.localizedDescription, privacy: .public)")
            photoWallError = FriendlyError.message(for: error)
            RefreshStepContext.record(error: error, message: nil)
        }
    }

    public func recomputeUnseenPhotoCount() {
        guard let familyId = houseFamilyId else {
            unseenPhotoCount = 0
            return
        }
        unseenPhotoCount = PhotoWallSeenStore.unseenCount(
            posts: wallPosts, myMemberHex: myPubkeyHex,
            marker: photoWallSeenStore.marker(familyId: familyId))
    }

    public func markPhotoWallSeen() {
        guard let familyId = houseFamilyId, let newest = wallPosts.first else { return }
        photoWallSeenStore.markSeen(
            familyId: familyId, marker: PhotoWallSeenStore.markerString(for: newest))
        recomputeUnseenPhotoCount()
    }

    /// Prepares a picked photo and posts it to the wall:
    /// `PhotoWallImagePrep` JPEG bytes go through the existing
    /// `uploadBlob(_:kind:)` write path as-is with kind
    /// `"photo"`, then the signed photo-post record carries the
    /// caption, and the feed refreshes so the new photo appears
    /// at the front (newest first). Every failure lands in
    /// `wallPhotoPostError` in plain words — never silent.
    public func postWallPhoto(imageData: Data, caption: String) async {
        guard !isPostingWallPhoto else { return }
        guard let client = signedClient else {
            wallPhotoPostError =
                "That photo couldn't be posted. \(FriendlyError.notPartOfFamily)"
            return
        }
        wallPhotoPostError = nil
        isPostingWallPhoto = true
        defer { isPostingWallPhoto = false }
        let trimmedCaption = caption.trimmingCharacters(in: .whitespacesAndNewlines)
        let blobIdHex: String
        do {
            let jpeg = try PhotoWallImagePrep.prepareJPEG(from: imageData)
            blobIdHex = try await client.uploadBlob(jpeg, kind: "photo")
        } catch let prepError as PhotoWallImagePrep.PrepError {
            wallPhotoPostError =
                "That photo couldn't be posted. \(prepError.plainMessage)"
            return
        } catch {
            wallPhotoPostError =
                "That photo couldn't be posted. \(FriendlyError.message(for: error))"
            return
        }
        do {
            let bytes = try PhotoPosts.buildEnvelope(
                photoBlobIdHex: blobIdHex, caption: trimmedCaption,
                identity: try activeIdentity())
            try await client.submitPhotoPost(bytes)
        } catch {
            wallPhotoPostError =
                "Your photo is on the wall, but it was posted without its caption — the caption couldn't be saved. \(FriendlyError.message(for: error))"
        }
        await refreshPhotoPosts()
    }

    public func feedComments(for blobIdHex: String) -> [NodePhotoComment] {
        feedComments[blobIdHex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()] ?? []
    }

    public func loadFeedComments(blobIdHex: String) async {
        let id = blobIdHex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let client = signedClient, !id.isEmpty else { return }
        feedCommentErrors[id] = nil
        do {
            let fetched = try await client.getPhotoComments(photoBlobIdHex: id)
            feedComments[id] = fetched
            await mergeFeedCommentsFromRecent(blobIdHex: id)
        } catch {
            feedCommentErrors[id] = FriendlyError.message(for: error)
        }
    }

    /// Type-176 records also ride `/content/recent`; merge any
    /// comments for this photo that the dedicated read might not
    /// have indexed yet.
    private func mergeFeedCommentsFromRecent(blobIdHex: String) async {
        guard let client = signedClient,
              let identity = try? activeIdentity(),
              !blobIdHex.isEmpty else { return }
        let fetched: [FetchedEnvelope]
        do {
            fetched = try await client.getContentRecent(
                forHex: identity.device.publicKey.twHex,
                contentType: TinyWebContentType.photoComment,
                limit: 200)
        } catch {
            Self.callsLog.error("Photo comment merge fetch failed: \(error.localizedDescription, privacy: .public)")
            return
        }
        // Attribution needs the household device list: the
        // envelope sender is a device key, the comment's member
        // field is a member key (H21).
        if householdMembers.isEmpty { await loadHouseholdMembers() }
        var merged = feedComments[blobIdHex] ?? []
        for item in fetched {
            guard item.content_type == TinyWebContentType.photoComment,
                  let bytes = try? TinyWebHex.decode(item.envelope),
                  let envelope = try? Envelope(decoding: bytes),
                  // Signature first: never trust an unverified header.
                  PhotoComments.verifyEnvelope(envelope),
                  let payload = try? PhotoComments.decodePayload(envelope.payloadCiphertext),
                  payload.photo.caseInsensitiveCompare(blobIdHex) == .orderedSame
            else { continue }
            let senderDevice = envelope.header.senderPubkey.twHex
            let member: String
            if senderDevice.lowercased() == identity.device.publicKey.twHex.lowercased() {
                guard let mine = myPubkeyHex else { continue }
                member = mine
            } else if let resolved = PhotoComments.memberHex(
                forDeviceHex: senderDevice, in: householdMembers) {
                member = resolved
            } else {
                // Unmappable sender device: drop the comment
                // rather than show a raw device hex as a person.
                continue
            }
            let comment = NodePhotoComment(
                comment_id: "\(item.timestamp)-\(payload.text.hashValue)",
                member_pubkey: member,
                text: payload.text,
                created_at: item.timestamp)
            if !merged.contains(where: {
                $0.created_at == comment.created_at && $0.text == comment.text
                    && $0.member_pubkey.caseInsensitiveCompare(comment.member_pubkey) == .orderedSame
            }) {
                merged.append(comment)
            }
        }
        merged.sort { $0.created_at < $1.created_at }
        feedComments[blobIdHex] = merged
    }

    public func sendFeedComment(blobIdHex: String, text: String) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let id = blobIdHex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty, !id.isEmpty, let client = signedClient else { return }
        feedCommentErrors[id] = nil
        do {
            let identity = try activeIdentity()
            let bytes = try PhotoComments.buildEnvelope(
                photoBlobIdHex: id, text: trimmed, identity: identity)
            try await client.submitPhotoComment(bytes)
            await loadFeedComments(blobIdHex: id)
        } catch {
            feedCommentErrors[id] = FriendlyError.message(for: error)
        }
    }

    public func fetchWallPhotoImage(blobIdHex: String) async -> Data? {
        guard let client = signedClient,
              let familyId = activeFamilyId else { return nil }
        let id = blobIdHex.lowercased()
        let key = FamilyStateManifest.blobCacheKey(familyId: familyId, blobId: id)
        if let cached = wallPhotoImageCache[key] { return cached }
        let generation = familyGeneration
        do {
            let data = try await client.fetchBlob(blobId: id)
            // Landed after a switch: belongs to the old family.
            // Drop it (and never touch the new family's failed set).
            guard isCurrentFamily(generation: generation, client: client) else { return nil }
            wallPhotoImageCache[key] = data
            wallPhotoFailedIds.remove(id)
            return data
        } catch {
            guard isCurrentFamily(generation: generation, client: client) else { return nil }
            Self.callsLog.error("Wall photo fetch failed for blob \(String(id.prefix(8)), privacy: .public): \(error.localizedDescription, privacy: .public)")
            wallPhotoFailedIds.insert(id)
            return nil
        }
    }

    /// True when this blob's image fetch has failed (the view
    /// shows a failure + retry instead of a spinner forever).
    public func wallPhotoFailed(_ blobIdHex: String) -> Bool {
        wallPhotoFailedIds.contains(blobIdHex.lowercased())
    }

    public func wallPhotoImage(for blobIdHex: String) -> UIImage? {
        let id = blobIdHex.lowercased()
        guard let familyId = activeFamilyId,
              let data = wallPhotoImageCache[FamilyStateManifest.blobCacheKey(
                familyId: familyId, blobId: id)] else { return nil }
        return UIImage(data: data)
    }

    // MARK: Games (checkers first)

    @Published public private(set) var games: [FoldedGame] = []
    @Published public private(set) var openGameIdHex: String = ""
    @Published public private(set) var gameChatLines: [NodeGameChatLine] = []
    /// True while the group call (the lobby) keeps running with
    /// its grid hidden, so the board can hold the screen.
    @Published public var groupCallMinimized: Bool = false
    private var gamePollTask: Task<Void, Never>?

    private func reloadGames() async throws {
        guard let client = signedClient else { return }
        let records = try await client.getGames()
        games = GameFold.foldAll(records: records)
        if !openGameIdHex.isEmpty {
            gameChatLines = try await client.getGameChat(gameIdHex: openGameIdHex)
        }
    }

    /// Refresh the table; failures stay quiet (the poll retries).
    public func refreshGames() async {
        do {
            try await reloadGames()
            var acted = false
            if let open = games.first(where: { $0.gameIdHex == openGameIdHex }) {
                if open.gameKind == "battleship" {
                    acted = await maybeBattleshipDuties(game: open)
                } else if open.gameKind == "crazyeights" {
                    acted = await maybeCrazyEightsDuties(game: open)
                }
            }
            if !acted {
                await maybePostGameFinish()
            }
        } catch {
            // The next poll retries; the enclosing refresh step
            // still hears about it so launch can retry sooner.
            RefreshStepContext.record(error: error, message: nil)
        }
    }

    /// When the open game's board has decided a winner but no
    /// finish record exists yet, the winner's phone posts it —
    /// one rule, so the two phones never race to close the game.
    private func maybePostGameFinish() async {
        switch housePath.last {
        case .gameRoom, .gameMatch(_): break
        default: return
        }
        guard let me = myPubkeyHex,
              let game = games.first(where: { $0.gameIdHex == openGameIdHex }),
              !game.finished, !game.gap,
              let client = signedClient
        else { return }
        // A win is posted by the winner; a decided draw by the
        // player who made the last move. Either way exactly one
        // phone closes the game.
        let finishPayload: Data
        if let winner = game.decidedWinnerHex,
           winner.caseInsensitiveCompare(me) == .orderedSame {
            guard let winnerKey = try? TinyWebHex.decode(winner) else { return }
            finishPayload = winnerKey
        } else if game.decidedDraw,
                  let last = game.lastMoveActorHex,
                  last.caseInsensitiveCompare(me) == .orderedSame {
            finishPayload = Data()
        } else {
            return
        }
        do {
            let identity = try activeIdentity()
            let record = GameRecord(
                gameId: try TinyWebHex.decode(game.gameIdHex),
                seq: game.lastSeq + 1, kind: "finish",
                payload: finishPayload)
            try await client.submitContent(Games.buildRecordEnvelope(record: record, identity: identity))
            try await reloadGames()
        } catch { /* the room shows the decided board either way */ }
    }

    public func startGamePolling() {
        if gamePollTask != nil { return }
        gamePollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.refreshGames()
                await self.refreshGameRoomLobbyPresence()
                try? await Task.sleep(nanoseconds: 3_000_000_000)
            }
        }
    }

    public func stopGamePolling() {
        gamePollTask?.cancel()
        gamePollTask = nil
    }

    /// Sitting down at a match: remember it, start watching it,
    /// and hand the screen back from the lobby grid if the call
    /// is up (the call keeps running).
    public func openGame(_ gameIdHex: String) {
        openGameIdHex = gameIdHex.lowercased()
        startGamePolling()
        Task { await refreshGames() }
    }

    /// Who is in the game-room voice lobby right now.
    public func refreshGameRoomLobbyPresence() async {
        guard let client = signedClient else { return }
        do {
            let occupants = try await client.getLobbyPresence()
            gameRoomLobbyOccupants = occupants
            await gameRoomLobbySession.poll(occupants: occupants)
        } catch {
            Self.lobbyLog.error("Lobby presence fetch failed: \(error.localizedDescription, privacy: .public)")
            errorMessage = FriendlyError.message(for: error)
        }
    }

    public var isGameRoomLobbyLive: Bool { !gameRoomLobbyOccupants.isEmpty }

    /// Step into the standing voice lobby — not a call.
    public func joinGameRoomLobby() async {
        guard callPhase == .idle, !isInGroupCall else {
            errorMessage = "Finish your call before joining the game-room lobby."
            return
        }
        if isInGameRoomLobby { return }
        let deviceHex = (try? activeIdentity().devicePubkeyHex)?.lowercased() ?? ""
        let alreadyListed = gameRoomLobbyOccupants.contains {
            $0.device_pubkey.lowercased() == deviceHex
        }
        if gameRoomLobbyOccupants.count >= GameRoomLobby.maxOccupants, !alreadyListed {
            errorMessage = "The voice lobby is full — it holds up to \(GameRoomLobby.maxOccupants) people."
            return
        }
        guard await AVCaptureDevice.requestAccess(for: .audio) else {
            errorMessage = "Microphone permission is needed for the voice lobby."
            return
        }
        do {
            try await gameRoomLobbySession.join()
            isInGameRoomLobby = true
            gameRoomLobbyMuted = false
            await refreshGameRoomLobbyPresence()
        } catch {
            Self.lobbyLog.error("Lobby join failed: \(error.localizedDescription, privacy: .public)")
            surface(error)
        }
    }

    public func leaveGameRoomLobby() async {
        await gameRoomLobbySession.leave()
        isInGameRoomLobby = false
        gameRoomLobbyMuted = false
        await refreshGameRoomLobbyPresence()
    }

    public func toggleGameRoomLobbyMute() {
        gameRoomLobbyMuted.toggle()
        gameRoomLobbySession.setMuted(gameRoomLobbyMuted)
    }

    /// Set out a new checkers game: I sit at seat 0 (bottom,
    /// first move) and the match opens at once.
    public func setOutCheckers(opponent: NodeUser) async {
        await setOut(gameKind: "checkers", opponent: opponent)
    }

    /// Set out a new chess game: I sit at seat 0 (White,
    /// bottom, first move) and the match opens at once.
    public func setOutChess(opponent: NodeUser) async {
        await setOut(gameKind: "chess", opponent: opponent)
    }

    /// Set out a new Connect Four game: I sit at seat 0
    /// (red) and drop first.
    public func setOutConnectFour(opponent: NodeUser) async {
        await setOut(gameKind: "connectfour", opponent: opponent)
    }

    /// Set out a new dominoes game: I sit at seat 0 and
    /// lead. The deal comes from the game id, the same on
    /// both phones.
    public func setOutDominoes(opponent: NodeUser) async {
        await setOut(gameKind: "dominoes", opponent: opponent)
    }

    /// Set out a new backgammon game: I sit at seat 0 and
    /// take the first turn. The dice come from the game id,
    /// the same on both phones.
    public func setOutBackgammon(opponent: NodeUser) async {
        await setOut(gameKind: "backgammon", opponent: opponent)
    }

    /// Set out a new battleship game: I sit at seat 0 and
    /// shoot first, once both fleets are committed.
    public func setOutBattleship(opponent: NodeUser) async {
        await setOut(gameKind: "battleship", opponent: opponent)
    }

    private func setOut(gameKind: String, opponent: NodeUser) async {
        // One live match per kind against the same player:
        // if one is already on the table, go back to it
        // instead of setting out a second one.
        await refreshGames()
        if let me = myPubkeyHex,
           let existing = games.first(where: {
               !$0.finished && $0.gameKind == gameKind && $0.players.count == 2
                   && Set($0.players.map { $0.lowercased() })
                       == Set([me.lowercased(), opponent.pubkey.lowercased()])
           }) {
            openGameIdHex = existing.gameIdHex
            housePath = [.gameRoom, .gameMatch(existing.gameIdHex)]
            startGamePolling()
            return
        }
        guard let client = signedClient else { return }
        do {
            let identity = try activeIdentity()
            let gameId = Data((0..<16).map { _ in UInt8.random(in: UInt8.min...UInt8.max) })
            let record = GameRecord(
                gameId: gameId, seq: 0, kind: "setout", gameKind: gameKind,
                players: [identity.member.publicKey, try TinyWebHex.decode(opponent.pubkey)])
            try await client.submitContent(Games.buildRecordEnvelope(record: record, identity: identity))
            openGameIdHex = gameId.twHex
            housePath = [.gameRoom, .gameMatch(gameId.twHex)]
            startGamePolling()
            await refreshGames()
        } catch { surfaceSetOutError(error, gameName: gameKindTitle(gameKind)) }
    }

    public func makeGameMove(game: FoldedGame, path: [Int]) async {
        await postGameRecord(game: game, kind: "move", payload: Checkers.encodeMove(path))
    }

    public func makeChessMove(game: FoldedGame, move: Chess.Move) async {
        await postGameRecord(game: game, kind: "move", payload: Chess.encodeMove(move))
    }

    public func makeConnectFourMove(game: FoldedGame, column: Int) async {
        await postGameRecord(game: game, kind: "move", payload: ConnectFour.encodeMove(column))
    }

    public func makeDominoMove(game: FoldedGame, move: Dominoes.Move) async {
        await postGameRecord(game: game, kind: "move", payload: Dominoes.encodeMove(move))
    }

    public func makeBackgammonMove(game: FoldedGame, move: Backgammon.Move) async {
        await postGameRecord(game: game, kind: "move", payload: Backgammon.encodeMove(move))
    }

    public func endBackgammonTurn(game: FoldedGame) async {
        await postGameRecord(game: game, kind: "move", payload: Backgammon.encodeEndTurn())
    }

    public func postBattleshipAction(game: FoldedGame, payload: Data) async {
        await postGameRecord(game: game, kind: "move", payload: payload)
    }

    // MARK: - Battleship local fleets and automatic answers

    /// The fleet and salt live only on this phone, under the
    /// owning family + game id (`FamilyStateManifest`), until the
    /// end-of-game reveal. Pre-manifest global keys are adopted
    /// one-way (copy + delete) on first read; a missing secret is
    /// missing (nil), exactly as before.
    public func battleshipLocalFleet(gameIdHex: String) -> (salt: Data, fleet: [Battleship.Ship])? {
        guard let familyId = activeFamilyId else { return nil }
        let defaults = UserDefaults.standard
        guard let saltHex = FamilyStateManifest.namespacedOrAdoptLegacy(
                defaults: defaults,
                namespacedKey: FamilyStateManifest.battleshipSaltKey(
                    familyId: familyId, gameIdHex: gameIdHex),
                legacyKey: FamilyStateManifest.legacyBattleshipSaltKey(gameIdHex: gameIdHex)),
              let fleetHex = FamilyStateManifest.namespacedOrAdoptLegacy(
                defaults: defaults,
                namespacedKey: FamilyStateManifest.battleshipFleetKey(
                    familyId: familyId, gameIdHex: gameIdHex),
                legacyKey: FamilyStateManifest.legacyBattleshipFleetKey(gameIdHex: gameIdHex)),
              let salt = try? TinyWebHex.decode(saltHex),
              let fleetData = try? TinyWebHex.decode(fleetHex),
              let fleet = Battleship.decodeFleet(fleetData) else {
            return nil
        }
        return (salt, fleet)
    }

    public func saveBattleshipLocal(gameIdHex: String, salt: Data, fleet: [Battleship.Ship]) {
        guard let familyId = activeFamilyId else {
            Self.callsLog.error("Battleship secret not stored: no active family")
            return
        }
        let defaults = UserDefaults.standard
        defaults.set(salt.twHex, forKey: FamilyStateManifest.battleshipSaltKey(
            familyId: familyId, gameIdHex: gameIdHex))
        defaults.set(Battleship.fleetBytes(fleet).twHex, forKey: FamilyStateManifest.battleshipFleetKey(
            familyId: familyId, gameIdHex: gameIdHex))
    }

    /// Commit the drafted fleet: store it locally, then post
    /// the commitment hash as a game action.
    public func commitBattleship(game: FoldedGame, salt: Data, fleet: [Battleship.Ship]) async {
        guard let meHex = myPubkeyHex,
              let member = try? TinyWebHex.decode(meHex),
              let gid = try? TinyWebHex.decode(game.gameIdHex) else { return }
        saveBattleshipLocal(gameIdHex: game.gameIdHex, salt: salt, fleet: fleet)
        let hash = Battleship.commitment(gameId: gid, member: member, salt: salt, fleet: fleet)
        await postBattleshipAction(game: game, payload: Battleship.encodeCommit(hash))
    }

    public func shootBattleship(game: FoldedGame, cell: Int) async {
        await postBattleshipAction(game: game, payload: Battleship.encodeShot(cell: cell))
    }

    /// When a shot is waiting on me, my phone answers it
    /// truthfully from the local fleet — by construction it
    /// cannot lie, and the reveal would catch it if it did.
    /// When the game is decided, my phone reveals its fleet
    /// so the answers can be checked. Both ride the same
    /// refresh that posts game finishes.
    /// Returns true when it posted a record — the caller
    /// then leaves the finish record for the next poll, so
    /// two posts never spend the same seq.
    public func maybeBattleshipDuties(game: FoldedGame) async -> Bool {
        guard let bs = game.battleship,
              let meHex = myPubkeyHex,
              let mySeat = game.players.firstIndex(where: {
                  $0.caseInsensitiveCompare(meHex) == .orderedSame
              }),
              let local = battleshipLocalFleet(gameIdHex: game.gameIdHex) else { return false }
        if let pending = bs.pendingShot, pending.shooter != mySeat {
            let priorHits = Set(bs.shotsBy[pending.shooter].compactMap {
                ($0.result ?? 0) > 0 ? $0.cell : nil
            })
            let truth = Battleship.trueResult(
                fleet: local.fleet, cell: pending.shot.cell, priorHits: priorHits
            )
            await postBattleshipAction(
                game: game,
                payload: Battleship.encodeAnswer(
                    cell: pending.shot.cell, result: truth.result, shipId: truth.shipId
                )
            )
            return true
        }
        let decided = game.finished || game.decidedWinnerHex != nil
        if decided, bs.commits[mySeat] != nil, bs.reveals[mySeat] == nil {
            await postBattleshipAction(
                game: game,
                payload: Battleship.encodeReveal(salt: local.salt, fleet: local.fleet)
            )
            return true
        }
        return false
    }



    // MARK: - Crazy Eights salts and automatic reveals

    /// Set out a new crazy eights game: I sit at seat 0 and
    /// play first once the deck is dealt.
    public func setOutCrazyEights(opponent: NodeUser) async {
        await setOut(gameKind: "crazyeights", opponent: opponent)
    }

    public func postCrazyAction(game: FoldedGame, payload: Data) async {
        await postGameRecord(game: game, kind: "move", payload: payload)
    }

    /// The salt lives only on this phone, under the owning family
    /// + game id (`FamilyStateManifest`), until it is revealed.
    /// Pre-manifest global keys are adopted one-way (copy + delete)
    /// on first read; a missing salt is missing (nil).
    public func crazySalt(gameIdHex: String) -> Data? {
        guard let familyId = activeFamilyId,
              let hex = FamilyStateManifest.namespacedOrAdoptLegacy(
                defaults: .standard,
                namespacedKey: FamilyStateManifest.crazySaltKey(
                    familyId: familyId, gameIdHex: gameIdHex),
                legacyKey: FamilyStateManifest.legacyCrazySaltKey(gameIdHex: gameIdHex)),
              let salt = try? TinyWebHex.decode(hex) else {
            return nil
        }
        return salt
    }

    /// Lock in a fresh salt: store it locally, then post its
    /// commitment hash. The salt itself stays secret until
    /// both sides are locked in.
    public func commitCrazyEights(game: FoldedGame) async {
        guard let meHex = myPubkeyHex,
              let member = try? TinyWebHex.decode(meHex),
              let gid = try? TinyWebHex.decode(game.gameIdHex) else { return }
        guard let familyId = activeFamilyId else {
            // Committing without a stored salt would strand the
            // game (the reveal could never be posted): abort here.
            Self.callsLog.error("Crazy Eights salt not stored: no active family")
            return
        }
        let salt = Data((0..<32).map { _ in UInt8.random(in: UInt8.min...UInt8.max) })
        UserDefaults.standard.set(salt.twHex, forKey: FamilyStateManifest.crazySaltKey(
            familyId: familyId, gameIdHex: game.gameIdHex))
        let hash = CrazyEights.saltCommitment(gameId: gid, member: member, salt: salt)
        await postCrazyAction(game: game, payload: CrazyEights.encodeCommit(hash))
    }

    public func playCrazyCard(game: FoldedGame, card: Int, declaredSuit: Int?) async {
        await postCrazyAction(
            game: game,
            payload: CrazyEights.encodePlay(card: card, declaredSuit: declaredSuit)
        )
    }

    public func drawCrazyCard(game: FoldedGame) async {
        await postCrazyAction(game: game, payload: CrazyEights.encodeDraw())
    }

    public func passCrazy(game: FoldedGame) async {
        await postCrazyAction(game: game, payload: CrazyEights.encodePass())
    }

    /// Once both salts are locked in, revealing mine is
    /// safe — neither side can change theirs anymore — so
    /// the phone posts the reveal on its own during the
    /// game refresh. Returns true when it posted, so the
    /// caller leaves the finish record for the next poll.
    public func maybeCrazyEightsDuties(game: FoldedGame) async -> Bool {
        guard let ce = game.crazyEights,
              let meHex = myPubkeyHex,
              let mySeat = game.players.firstIndex(where: {
                  $0.caseInsensitiveCompare(meHex) == .orderedSame
              }),
              ce.commits[0] != nil, ce.commits[1] != nil,
              ce.salts[mySeat] == nil,
              let salt = crazySalt(gameIdHex: game.gameIdHex) else { return false }
        await postCrazyAction(game: game, payload: CrazyEights.encodeReveal(salt))
        return true
    }


    // MARK: - Telephone

    /// Pass out the books: a telephone game seats 3–6 —
    /// me plus the picked players, in pick order.
    public func setOutTelephone(opponents: [NodeUser]) async {
        guard opponents.count + 1 >= Telephone.minPlayers,
              opponents.count + 1 <= Telephone.maxPlayers else { return }
        guard let client = signedClient else { return }
        do {
            let identity = try activeIdentity()
            let gameId = Data((0..<16).map { _ in UInt8.random(in: UInt8.min...UInt8.max) })
            var players = [identity.member.publicKey]
            for opponent in opponents {
                players.append(try TinyWebHex.decode(opponent.pubkey))
            }
            let record = GameRecord(
                gameId: gameId, seq: 0, kind: "setout", gameKind: "telephone",
                players: players)
            try await client.submitContent(Games.buildRecordEnvelope(record: record, identity: identity))
            openGameIdHex = gameId.twHex
            housePath = [.gameRoom, .gameMatch(gameId.twHex)]
            startGamePolling()
            await refreshGames()
        } catch { surfaceSetOutError(error, gameName: "Drawing Telephone") }
    }

    public func postTelephonePhrase(game: FoldedGame, text: String) async {
        await postGameRecord(
            game: game, kind: "move", payload: Telephone.encodePhrase(text))
    }

    /// Upload the drawing to the blob store, then post the
    /// entry naming it — pages are PNGs on the box.
    public func postTelephoneDrawing(game: FoldedGame, png: Data) async {
        guard let client = signedClient else { return }
        do {
            let blobId = try await client.uploadBlob(png)
            guard let blobData = try? TinyWebHex.decode(blobId) else { return }
            await postGameRecord(
                game: game, kind: "move",
                payload: Telephone.encodeDrawing(blobId: blobData))
        } catch { surface(error) }
    }

    public func fetchTelephoneDrawing(blobIdHex: String) async -> Data? {
        guard let client = signedClient else { return nil }
        return try? await client.fetchBlob(blobId: blobIdHex)
    }




    // MARK: - Pictionary + charades

    /// The prompt games seat 3–6 — me plus the picked
    /// players, in pick order. Played live in the lobby.
    public func setOutPromptGame(kind: String, opponents: [NodeUser]) async {
        guard opponents.count + 1 >= PromptGame.minPlayers,
              opponents.count + 1 <= PromptGame.maxPlayers else { return }
        guard let client = signedClient else { return }
        do {
            let identity = try activeIdentity()
            let gameId = Data((0..<16).map { _ in UInt8.random(in: UInt8.min...UInt8.max) })
            var players = [identity.member.publicKey]
            for opponent in opponents {
                players.append(try TinyWebHex.decode(opponent.pubkey))
            }
            let record = GameRecord(
                gameId: gameId, seq: 0, kind: "setout", gameKind: kind,
                players: players)
            try await client.submitContent(Games.buildRecordEnvelope(record: record, identity: identity))
            openGameIdHex = gameId.twHex
            housePath = [.gameRoom, .gameMatch(gameId.twHex)]
            startGamePolling()
            await refreshGames()
        } catch { surfaceSetOutError(error, gameName: gameKindTitle(kind)) }
    }

    /// Upload the canvas to the blob store, then post the
    /// drawing record naming it.
    public func postPromptDrawing(game: FoldedGame, png: Data) async {
        guard let pg = game.promptGame, !pg.isOver else { return }
        guard let client = signedClient else { return }
        do {
            let blobId = try await client.uploadBlob(png)
            guard let blobData = try? TinyWebHex.decode(blobId) else { return }
            await postGameRecord(
                game: game, kind: "move",
                payload: PromptGame.encodeDrawing(turn: pg.turn, blobId: blobData))
        } catch { surface(error) }
    }

    public func postPromptGuess(game: FoldedGame, text: String) async {
        guard let pg = game.promptGame, !pg.isOver else { return }
        await postGameRecord(
            game: game, kind: "move",
            payload: PromptGame.encodeGuess(turn: pg.turn, text: text))
    }

    public func postPromptGiveUp(game: FoldedGame) async {
        guard let pg = game.promptGame, !pg.isOver else { return }
        await postGameRecord(
            game: game, kind: "move",
            payload: PromptGame.encodeGiveUp(turn: pg.turn))
    }

    public func fetchPromptDrawing(blobIdHex: String) async -> Data? {
        guard let client = signedClient else { return nil }
        return try? await client.fetchBlob(blobId: blobIdHex)
    }

    // MARK: - Trivia

    /// Trivia night seats 2–6 — me plus the picked
    /// players, in pick order. Played live in the lobby.
    public func setOutTrivia(opponents: [NodeUser]) async {
        guard opponents.count + 1 >= 2,
              opponents.count + 1 <= 6 else { return }
        guard let client = signedClient else { return }
        do {
            let identity = try activeIdentity()
            let gameId = Data((0..<16).map { _ in UInt8.random(in: UInt8.min...UInt8.max) })
            var players = [identity.member.publicKey]
            for opponent in opponents {
                players.append(try TinyWebHex.decode(opponent.pubkey))
            }
            let record = GameRecord(
                gameId: gameId, seq: 0, kind: "setout", gameKind: "trivia",
                players: players)
            try await client.submitContent(Games.buildRecordEnvelope(record: record, identity: identity))
            openGameIdHex = gameId.twHex
            housePath = [.gameRoom, .gameMatch(gameId.twHex)]
            startGamePolling()
            await refreshGames()
        } catch { surfaceSetOutError(error, gameName: "Trivia night") }
    }

    public func postTriviaAnswer(game: FoldedGame, choice: Int) async {
        guard let t = game.trivia, !t.isOver else { return }
        await postGameRecord(
            game: game, kind: "move",
            payload: Trivia.encodeAnswer(round: t.round, choice: choice))
    }

    public func postTriviaClose(game: FoldedGame) async {
        guard let t = game.trivia, !t.isOver else { return }
        await postGameRecord(
            game: game, kind: "move",
            payload: Trivia.encodeClose(round: t.round))
    }

    // MARK: - Yahtzee

    /// Yahtzee seats 2–6 — me plus the picked players,
    /// in pick order. Dice arrive in the records; this
    /// phone only claims rolls and categories.
    public func setOutYahtzee(opponents: [NodeUser]) async {
        guard opponents.count + 1 >= 2,
              opponents.count + 1 <= 6 else { return }
        guard let client = signedClient else { return }
        do {
            let identity = try activeIdentity()
            let gameId = Data((0..<16).map { _ in UInt8.random(in: UInt8.min...UInt8.max) })
            var players = [identity.member.publicKey]
            for opponent in opponents {
                players.append(try TinyWebHex.decode(opponent.pubkey))
            }
            let record = GameRecord(
                gameId: gameId, seq: 0, kind: "setout", gameKind: Yahtzee.gameKind,
                players: players)
            try await client.submitContent(Games.buildRecordEnvelope(record: record, identity: identity))
            openGameIdHex = gameId.twHex
            housePath = [.gameRoom, .gameMatch(gameId.twHex)]
            startGamePolling()
            await refreshGames()
        } catch { surfaceSetOutError(error, gameName: gameKindTitle(Yahtzee.gameKind)) }
    }

    public func rollYahtzee(game: FoldedGame, dice: [Int], holdMask: Int) async {
        guard let y = game.yahtzee, y.status == .playing,
              let payload = Yahtzee.encodeRoll(dice: dice, holdMask: holdMask)
        else { return }
        await postGameRecord(game: game, kind: "move", payload: payload)
    }

    public func scoreYahtzee(game: FoldedGame, category: Int) async {
        guard let y = game.yahtzee, y.status == .playing,
              let payload = Yahtzee.encodeScore(category: category)
        else { return }
        await postGameRecord(game: game, kind: "move", payload: payload)
    }

    // MARK: - Tournament

    /// Start a family cup: the setout names the bracket
    /// kind in its payload and the seeds in its players
    /// (me first, then the picks in pick order).
    public func setOutTournament(bracketKind: String, opponents: [NodeUser]) async {
        guard opponents.count + 1 >= 2,
              opponents.count + 1 <= 6 else { return }
        guard let client = signedClient else { return }
        do {
            let identity = try activeIdentity()
            let gameId = Data((0..<16).map { _ in UInt8.random(in: UInt8.min...UInt8.max) })
            var players = [identity.member.publicKey]
            for opponent in opponents {
                players.append(try TinyWebHex.decode(opponent.pubkey))
            }
            let record = GameRecord(
                gameId: gameId, seq: 0, kind: "setout", gameKind: "tournament",
                players: players, payload: Data(bracketKind.utf8))
            try await client.submitContent(Games.buildRecordEnvelope(record: record, identity: identity))
            openGameIdHex = gameId.twHex
            housePath = [.gameRoom, .gameMatch(gameId.twHex)]
            startGamePolling()
            await refreshGames()
        } catch { surfaceSetOutError(error, gameName: "Tournament") }
    }

    public func resignGame(game: FoldedGame) async {
        await postGameRecord(game: game, kind: "resign", payload: Data())
    }

    private func postGameRecord(game: FoldedGame, kind: String, payload: Data) async {
        guard let client = signedClient else { return }
        do {
            let identity = try activeIdentity()
            let record = GameRecord(
                gameId: try TinyWebHex.decode(game.gameIdHex),
                seq: game.lastSeq + 1, kind: kind, payload: payload)
            try await client.submitContent(Games.buildRecordEnvelope(record: record, identity: identity))
            await refreshGames()
        } catch { surface(error) }
    }

    public func sendGameChat(text: String) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !openGameIdHex.isEmpty, let client = signedClient else { return }
        do {
            let identity = try activeIdentity()
            let chat = GameChat(
                gameId: try TinyWebHex.decode(openGameIdHex),
                chatId: Data((0..<16).map { _ in UInt8.random(in: UInt8.min...UInt8.max) }),
                text: trimmed)
            try await client.submitContent(Games.buildChatEnvelope(chat: chat, identity: identity))
            await refreshGames()
        } catch { surface(error) }
    }

    // MARK: Group calls (mesh v1)

    /// The live group-call roster for a group, if one stands.
    public func liveGroupCall(for groupId: String) -> GroupCallRoster? {
        GroupCallRosters.liveRoster(in: groupCallRostersByGroup[groupId] ?? [])
    }

    /// True while I am in any group call.
    public var isInGroupCall: Bool { groupCallMesh != nil }

    /// Tiles for the in-call grid, or empty when not in a call.
    public var groupCallTiles: [GroupCallTile] {
        guard let mesh = groupCallMesh,
              let roster = liveGroupCall(for: groupCallGroupId ?? "")
                ?? groupCallRostersByGroup[groupCallGroupId ?? ""]?.last
        else { return [] }
        return GroupCallTile.tiles(roster: roster, mesh: mesh) { [weak self] hex in
            self?.userName(forPubkeyHex: hex) ?? TinyWebHex.short(hex)
        }
    }

    /// Whether the starter controls (End for everyone) show.
    public var groupCallIAmStarter: Bool {
        guard let groupId = groupCallGroupId, let me = myPubkeyHex else { return false }
        return groupCallRostersByGroup[groupId]?.last?.starterHex == me
    }

    /// Refolds one group's rosters from its loaded thread and,
    /// when I am in that group's call, syncs the mesh to the new
    /// roster (newcomers connect, leavers' pairs end, an ended
    /// call tears my side down).
    /// Fetches the household's group-call note records
    /// (content type 173) and refolds every known group's
    /// roster from them, then syncs my mesh to my call's
    /// new roster: newcomers connect, leavers' pairs end,
    /// an ended call tears my side down. A failed fetch
    /// leaves the last fold in place — rosters are
    /// derived state, refreshed on every thread load and
    /// after every note I post.
    public func refreshGroupCallNotes() async {
        guard let client = signedClient,
              let identity = try? activeIdentity() else { return }
        let fetched: [FetchedEnvelope]
        do {
            fetched = try await client.getContentRecent(
                forHex: identity.device.publicKey.twHex,
                contentType: TinyWebContentType.groupCallNote,
                limit: 200)
        } catch { return }
        var recordsByGroup: [String: [GroupCallNoteRecord]] = [:]
        for item in fetched {
            guard let bytes = try? TinyWebHex.decode(item.envelope),
                  let record = try? GroupCallNoteRecord(
                    decoding: Envelope(decoding: bytes).payloadCiphertext)
            else { continue }
            recordsByGroup[record.groupId.twHex, default: []].append(record)
        }
        for group in groups {
            groupCallRostersByGroup[group.group_id] = GroupCallRosters.fold(
                records: recordsByGroup[group.group_id] ?? [],
                groupId: group.group_id)
        }
        guard let groupId = groupCallGroupId, var mesh = groupCallMesh,
              let roster = groupCallRostersByGroup[groupId]?
                .first(where: { $0.groupCallId == mesh.groupCallId })
        else { return }
        if !roster.isLive {
            teardownGroupCallLocally()
            return
        }
        let added = mesh.syncRoster(roster)
        groupCallMesh = mesh
        for pair in added where pair.isOfferer {
            Task { await self.connectGroupPair(pairCallId: pair.pairCallId, peerHex: pair.peerHex) }
        }
        // Pairs whose peer left: close just that engine.
        for (pairId, peer) in mesh.peerByPair where !roster.participants.contains(peer) {
            groupCallEngines[pairId]?.close()
            groupCallEngines.removeValue(forKey: pairId)
            groupCallRemoteTracks.removeValue(forKey: peer)
        }
    }

    /// The lobby door: one Join for the user. If a call is
    /// already standing in the group, join it; if the room
    /// is empty, this starts the call. Whether a call is
    /// being created is an implementation detail the room
    /// never shows (William, Nov 20, 2026).
    public func joinOrStartGroupCall(group: NodeGroup) async {
        if liveGroupCall(for: group.group_id) != nil {
            await joinGroupCall(group: group)
        } else {
            await startGroupCall(group: group, media: .voice)
        }
    }

    /// Starts a group call in `group`: posts the signed start
    /// note with a fresh group call id, then waits in the call
    /// for others to join. Never rings anyone.
    public func startGroupCall(group: NodeGroup, media: CallMedia) async {
        guard callPhase == .idle, groupCallMesh == nil else { return }
        guard !isInGameRoomLobby else {
            errorMessage = "Leave the game-room lobby before making a call."
            return
        }
        guard liveGroupCall(for: group.group_id) == nil else {
            errorMessage = "A group call is already going on here — join it instead."
            return
        }
        guard let me = myPubkeyHex else { return }
        if media == .video {
            guard await AVCaptureDevice.requestAccess(for: .video) else {
                errorMessage = "Camera permission is needed for a video call."
                return
            }
        }
        guard await AVCaptureDevice.requestAccess(for: .audio) else {
            errorMessage = "Microphone permission is needed for a call."
            return
        }
        let groupCallId = GroupCallNote.freshGroupCallId()
        await postGroupCallNote(group: group, note: GroupCallNote(kind: .start, groupCallId: groupCallId, media: media))
        guard errorMessage == nil else { return }
        groupCallGroupId = group.group_id
        groupCallMedia = media
        groupSharedVideo = media == .video ? SharedLocalVideo() : nil
        _ = groupSharedVideo?.acquireSource()
        groupCallStartedAt = Date()
        isMuted = false
        isCameraOn = media == .video
        groupCallMinimized = false
        groupCallMesh = GroupCallMesh(groupCallId: groupCallId, myHex: me)
        // One CallKit call for the whole mesh, so CallKit
        // activates the shared audio session like any call.
        voIPPushManager.startOutgoingCall(
            callId: groupCallId, handle: "Group call", hasVideo: media == .video)
        await refreshGroupCallNotes()
    }

    /// Joins the live group call in `group`: posts a join note,
    /// then connects a pair to everyone currently in the call.
    public func joinGroupCall(group: NodeGroup) async {
        guard callPhase == .idle, groupCallMesh == nil else { return }
        guard !isInGameRoomLobby else {
            errorMessage = "Leave the game-room lobby before making a call."
            return
        }
        guard let me = myPubkeyHex, let roster = liveGroupCall(for: group.group_id) else { return }
        guard roster.canJoin(memberHex: me) else {
            errorMessage = roster.isFull
                ? GroupCallRoster.fullMessage
                : "You are already in this group call."
            return
        }
        if roster.media == .video {
            guard await AVCaptureDevice.requestAccess(for: .video) else {
                errorMessage = "Camera permission is needed for a video call."
                return
            }
        }
        guard await AVCaptureDevice.requestAccess(for: .audio) else {
            errorMessage = "Microphone permission is needed for a call."
            return
        }
        await postGroupCallNote(group: group, note: GroupCallNote(kind: .join, groupCallId: roster.groupCallId))
        guard errorMessage == nil else { return }
        groupCallGroupId = group.group_id
        groupCallMedia = roster.media
        groupSharedVideo = roster.media == .video ? SharedLocalVideo() : nil
        _ = groupSharedVideo?.acquireSource()
        groupCallStartedAt = Date()
        isMuted = false
        isCameraOn = roster.media == .video
        var mesh = GroupCallMesh(groupCallId: roster.groupCallId, myHex: me)
        let added = mesh.syncRoster(roster)
        groupCallMinimized = false
        groupCallMesh = mesh
        // One CallKit call for the whole mesh, so CallKit
        // activates the shared audio session like any call.
        voIPPushManager.startOutgoingCall(
            callId: roster.groupCallId, handle: "Group call", hasVideo: roster.media == .video)
        for pair in added where pair.isOfferer {
            await connectGroupPair(pairCallId: pair.pairCallId, peerHex: pair.peerHex)
        }
        await refreshGroupCallNotes()
    }

    /// Leaves the group call: ends my pairs and posts a leave
    /// note. If I was the last person in, the fold ends the call
    /// and the room keeps the summary line.
    public func leaveGroupCall() async {
        guard let groupId = groupCallGroupId, groupCallMesh != nil,
              let group = groups.first(where: { $0.group_id == groupId }) else {
            teardownGroupCallLocally()
            return
        }
        guard let mesh = groupCallMesh else { return }
        for pairId in mesh.pairCallIds {
            if let peer = mesh.peerByPair[pairId] {
                await sendGroupPairSignal(kind: "end", pairCallId: pairId, peerHex: peer)
            }
        }
        // If I am the last one out, my leave empties the
        // call: post the ended note too, carrying the peak
        // and the duration, so every phone keeps the same
        // summary (the Android stream does the same).
        let rosterBefore = liveGroupCall(for: group.group_id)
        let iAmLastOut = rosterBefore?.participants.count == 1
            && rosterBefore?.participants.first == mesh.myHex
        teardownGroupCallLocally()
        await postGroupCallNote(group: group, note: GroupCallNote(kind: .leave, groupCallId: mesh.groupCallId))
        if iAmLastOut, let rosterBefore {
            let now = UInt64(Date().timeIntervalSince1970)
            await postGroupCallNote(
                group: group,
                note: GroupCallNote(kind: .end, groupCallId: mesh.groupCallId),
                participantCount: UInt64(rosterBefore.peakParticipants),
                durationSeconds: now > rosterBefore.startedAt ? now - rosterBefore.startedAt : 0)
        }
        await refreshGroupCallNotes()
    }

    /// Starter only: ends the call for everyone — ends my pairs
    /// and posts the ended note; the fold then tears down every
    /// other participant's side and leaves the summary line.
    public func endGroupCallForEveryone() async {
        guard let groupId = groupCallGroupId, let mesh = groupCallMesh,
              let group = groups.first(where: { $0.group_id == groupId }) else { return }
        guard groupCallIAmStarter else {
            errorMessage = "Only the person who started this call can end it for everyone."
            return
        }
        for pairId in mesh.pairCallIds {
            if let peer = mesh.peerByPair[pairId] {
                await sendGroupPairSignal(kind: "end", pairCallId: pairId, peerHex: peer)
            }
        }
        let roster = liveGroupCall(for: group.group_id)
        let now = UInt64(Date().timeIntervalSince1970)
        teardownGroupCallLocally()
        await postGroupCallNote(
            group: group,
            note: GroupCallNote(kind: .end, groupCallId: mesh.groupCallId),
            participantCount: UInt64(roster?.peakParticipants ?? 0),
            durationSeconds: roster.map { now > $0.startedAt ? now - $0.startedAt : 0 } ?? 0)
        await refreshGroupCallNotes()
    }

    /// Posts one group-call note as a signed 173 record
    /// (TWGCALL, actor device key, carried in the clear)
    /// — the design the server and the Android app speak,
    /// so every phone folds the same roster.
    private func postGroupCallNote(
        group: NodeGroup, note: GroupCallNote,
        participantCount: UInt64 = 0, durationSeconds: UInt64 = 0
    ) async {
        guard let client = signedClient else { return }
        do {
            let identity = try activeIdentity()
            let bytes = try GroupCallNoteRecords.buildEnvelope(
                groupId: try TinyWebHex.decode(group.group_id),
                groupCallId: try TinyWebHex.decode(note.groupCallId),
                kind: note.kind,
                participantCount: participantCount,
                durationSeconds: durationSeconds,
                media: note.media,
                identity: identity)
            try await client.submitContent(bytes)
        } catch { surface(error) }
    }

    /// Closes every pair engine and clears my group-call state.
    /// Posts nothing; callers post their leave/end note.
    private func teardownGroupCallLocally() {
        // End the mesh's CallKit call too (only when the bound
        // call is this group call — never a 1:1 call's).
        if let mesh = groupCallMesh, voIPPushManager.reportedCallIdHex == mesh.groupCallId {
            voIPPushManager.endReportedCall(reason: "group call ended")
        }
        for engine in groupCallEngines.values { engine.close() }
        groupCallEngines = [:]
        // Engines released their leases on close; release the
        // preview lease too (capturer stops at last release).
        groupSharedVideo?.release()
        groupSharedVideo = nil
        groupCallPeerDeviceHex = [:]
        groupCallPendingOffers = [:]
        groupCallQueuedCandidates = [:]
        groupCallRestartMachines = [:]
        groupCallRemoteTracks = [:]
        groupCallMesh = nil
        groupCallGroupId = nil
        groupCallStartedAt = nil
    }

    /// Sends one pair signal through the existing signed 1:1
    /// signal path, addressed to the peer's known device (or
    /// their first household device when not yet known).
    private func sendGroupPairSignal(
        kind: String, pairCallId: String, peerHex: String,
        fingerprint: String = "", payload: String = ""
    ) async {
        guard let callId = try? TinyWebHex.decode(pairCallId),
              let toMember = try? TinyWebHex.decode(peerHex) else { return }
        let deviceHex: String?
        if let known = groupCallPeerDeviceHex[pairCallId] {
            deviceHex = known
        } else {
            deviceHex = await devices(forMemberHex: peerHex).first
        }
        guard let deviceHex, let toDevice = try? TinyWebHex.decode(deviceHex) else { return }
        groupCallPeerDeviceHex[pairCallId] = deviceHex
        await sendSignal(kind: kind, callId: callId, toMember: toMember, toDevice: toDevice, fingerprint: fingerprint, payload: payload)
    }

    /// Creates the engine for one pair and, when I am the
    /// offerer, makes the offer and sends the pair invite. The
    /// answerer side is driven by the incoming invite instead.
    private func connectGroupPair(pairCallId: String, peerHex: String) async {
        guard groupCallMesh != nil, groupCallEngines[pairCallId] == nil else { return }
        let iceServers = await relayIceServers()
        guard groupCallMesh != nil else { return }
        let engine = makeGroupEngine(pairCallId: pairCallId, peerHex: peerHex)
        groupCallEngines[pairCallId] = engine
        if groupCallMedia == .video, groupSharedVideo == nil {
            groupSharedVideo = SharedLocalVideo()
        }
        engine.prepare(
            wantsVideo: groupCallMedia == .video, iceServers: iceServers,
            sharedVideo: groupCallMedia == .video ? groupSharedVideo : nil)
        if groupCallMesh?.myHex != nil,
           GroupCallPairing.isOfferer(myHex: groupCallMesh!.myHex, peerHex: peerHex) {
            do {
                let offer = try await engine.makeOffer()
                guard !offer.sdp.isEmpty, !offer.fingerprint.isEmpty else { throw CallEngineError.noDescription }
                await sendGroupPairSignal(kind: "invite", pairCallId: pairCallId, peerHex: peerHex, fingerprint: offer.fingerprint, payload: offer.sdp)
            } catch {
                Self.callsLog.error("Group pair \(String(pairCallId.prefix(8)), privacy: .public) offer failed: \(error.localizedDescription, privacy: .public)")
                markGroupPair(pairCallId: pairCallId, state: .failed)
            }
        }
    }

    private func markGroupPair(pairCallId: String, state: GroupPairState) {
        guard var mesh = groupCallMesh else { return }
        mesh.setPairState(pairCallId: pairCallId, state: state)
        groupCallMesh = mesh
    }

    private func makeGroupEngine(pairCallId: String, peerHex: String) -> CallEngine {
        let engine = CallEngine()
        engine.onLocalCandidate = { [weak self] json in
            Task { @MainActor in
                guard let self else { return }
                await self.sendGroupPairSignal(kind: "candidate", pairCallId: pairCallId, peerHex: peerHex, payload: json)
            }
        }
        engine.onRemoteVideoTrack = { [weak self] track in
            Task { @MainActor in
                guard let self else { return }
                if let track { self.groupCallRemoteTracks[peerHex] = track }
                else { self.groupCallRemoteTracks.removeValue(forKey: peerHex) }
                self.objectWillChange.send()
            }
        }
        engine.onConnectionState = { [weak self] state in
            Task { @MainActor in
                guard let self, self.groupCallMesh != nil else { return }
                switch state {
                case .connected: self.markGroupPair(pairCallId: pairCallId, state: .connected)
                case .disconnected: self.markGroupPair(pairCallId: pairCallId, state: .reconnecting)
                case .failed:
                    // One pair dropping never ends the call.
                    self.markGroupPair(pairCallId: pairCallId, state: .failed)
                case .closed: self.markGroupPair(pairCallId: pairCallId, state: .ended)
                case .connecting: break
                }
            }
        }
        return engine
    }

    /// Local video track for the grid's self tile: the shared
    /// camera's stable preview track (H18), never an arbitrary
    /// pair engine's track.
    public var groupCallLocalVideoTrack: RTCVideoTrack? {
        groupSharedVideo?.previewTrack
            ?? groupCallEngines.values.first?.localVideoTrackForPreview
    }

    /// Routes one signal to the group mesh. Returns true when
    /// the signal belongs to a group pair (handled or knowingly
    /// swallowed), false when the 1:1 path should see it.
    public func handleGroupCallSignal(_ signal: NodeCallSignal) async -> Bool {
        // Known group pair? Check my active mesh first, then the
        // pair indexes of every live roster I have folded.
        var knownGroupCallId: String?
        if let mesh = groupCallMesh, mesh.pairStates[signal.call_id] != nil {
            knownGroupCallId = mesh.groupCallId
        } else {
            for rosters in groupCallRostersByGroup.values {
                for roster in rosters where roster.isLive {
                    if GroupCallPairing.pairIndex(roster: roster)[signal.call_id] != nil {
                        knownGroupCallId = roster.groupCallId
                    }
                }
            }
        }
        guard knownGroupCallId != nil else { return false }
        guard let mesh = groupCallMesh, mesh.pairStates[signal.call_id] != nil,
              let peerHex = mesh.peerByPair[signal.call_id] else {
            // A pair signal for a call I am not in: swallow it —
            // group calls never ring and never busy-decline.
            return true
        }
        let pairId = signal.call_id
        groupCallPeerDeviceHex[pairId] = signal.from_device_pubkey
        switch signal.kind {
        case "invite", "restart":
            guard !signal.payload.isEmpty,
                  Calls.fingerprintMatchesSDP(signal.media_fingerprint, sdp: signal.payload) else {
                Self.callsLog.error("Group pair \(String(pairId.prefix(8)), privacy: .public) offer failed fingerprint verification and was dropped")
                return true
            }
            if groupCallEngines[pairId] == nil {
                await connectGroupPair(pairCallId: pairId, peerHex: peerHex)
            }
            guard let engine = groupCallEngines[pairId] else { return true }
            do {
                try await engine.setRemoteOffer(signal.payload)
                let answer = try await engine.makeAnswer()
                guard !answer.sdp.isEmpty else { throw CallEngineError.noDescription }
                await sendGroupPairSignal(kind: "accept", pairCallId: pairId, peerHex: peerHex, fingerprint: answer.fingerprint, payload: answer.sdp)
                for candidate in groupCallQueuedCandidates.removeValue(forKey: pairId) ?? [] {
                    await engine.addCandidate(json: candidate)
                }
            } catch {
                Self.callsLog.error("Group pair \(String(pairId.prefix(8)), privacy: .public) answer failed: \(error.localizedDescription, privacy: .public)")
                markGroupPair(pairCallId: pairId, state: .failed)
            }
        case "accept":
            guard !signal.payload.isEmpty,
                  Calls.fingerprintMatchesSDP(signal.media_fingerprint, sdp: signal.payload) else {
                Self.callsLog.error("Group pair \(String(pairId.prefix(8)), privacy: .public) answer failed fingerprint verification and was dropped")
                return true
            }
            guard let engine = groupCallEngines[pairId] else { return true }
            do {
                try await engine.setRemoteAnswer(signal.payload)
                for candidate in groupCallQueuedCandidates.removeValue(forKey: pairId) ?? [] {
                    await engine.addCandidate(json: candidate)
                }
            } catch {
                Self.callsLog.error("Group pair \(String(pairId.prefix(8)), privacy: .public) remote answer failed: \(error.localizedDescription, privacy: .public)")
                markGroupPair(pairCallId: pairId, state: .failed)
            }
        case "candidate":
            guard !signal.payload.isEmpty else { return true }
            if let engine = groupCallEngines[pairId] {
                await engine.addCandidate(json: signal.payload)
            } else {
                groupCallQueuedCandidates[pairId, default: []].append(signal.payload)
            }
        case "decline", "end":
            // Only this pair ends; the call goes on without them.
            groupCallEngines[pairId]?.close()
            groupCallEngines.removeValue(forKey: pairId)
            groupCallRemoteTracks.removeValue(forKey: peerHex)
            markGroupPair(pairCallId: pairId, state: .ended)
        default:
            break
        }
        return true
    }

    /// Group-call mute/camera, applied to every pair engine so
    /// audio is never degraded per pair to save video.
    public func toggleGroupMute() {
        isMuted.toggle()
        for engine in groupCallEngines.values { engine.setMuted(isMuted) }
    }

    public func toggleGroupCamera() {
        isCameraOn.toggle()
        for engine in groupCallEngines.values { engine.setCameraEnabled(isCameraOn) }
    }

    public func flipGroupCamera() {
        // Flip the one shared camera once — looping the pair
        // engines would flip it once per pair.
        if let groupSharedVideo {
            groupSharedVideo.flipCamera()
        } else {
            for engine in groupCallEngines.values { engine.flipCamera() }
        }
    }

    public func createGroup(name: String, memberPubkeys: [String]) async {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !memberPubkeys.isEmpty, let client = signedClient else { return }
        do {
            _ = try await client.createGroup(name: trimmed, members: memberPubkeys)
            await loadGroups()
        } catch { surface(error) }
    }

    public func addGroupMember(groupId: String, memberPubkey: String) async {
        guard let client = signedClient else { return }
        do {
            let updated = try await client.addGroupMember(groupId: groupId, memberPubkey: memberPubkey)
            await loadGroups()
            await loadGroupThread(group: groups.first(where: { $0.group_id == groupId }) ?? updated)
        } catch { surface(error) }
    }

    public func removeGroupMember(groupId: String, memberPubkey: String) async {
        guard let client = signedClient else { return }
        do {
            let updated = try await client.removeGroupMember(groupId: groupId, memberPubkey: memberPubkey)
            await loadGroups()
            if memberPubkey == myPubkeyHex {
                if selectedGroupId == groupId {
                    selectedGroupId = nil
                    groupThread = []
                }
                chatPath.removeAll { $0 == .group(groupId) }
                // One navigation path, owned by the family model.
                let closed = destination(.group(groupId))
                (home ?? self).housePath.removeAll { $0 == closed }
            } else {
                await loadGroupThread(group: groups.first(where: { $0.group_id == groupId }) ?? updated)
            }
        } catch { surface(error) }
    }

    public func selectGroup(_ group: NodeGroup) async {
        await loadGroupThread(group: group)
    }

    /// Accepts pending shares first (warnings surfaced), then
    /// loads recent messages, filters to the group and decrypts
    /// each. Undecryptable messages stay visible with a reason.
    public func loadGroupThread(group: NodeGroup) async {
        guard let client = signedClient, let me = myPubkeyHex else { return }
        let generation = familyGeneration
        do {
            let accepted = try await groupSessions.acceptPendingShares(using: client)
            if !accepted.warnings.isEmpty {
                for warning in accepted.warnings {
                    Self.groupLog.error("Group share warning: \(warning, privacy: .public)")
                }
                warningMessage = "A group key couldn't be used, so some messages may not show yet. Try reopening the group."
            }
            let recent = try await client.getRecentMessages(userPubkeyHex: me, limit: 100)
            let mine = recent
                .filter { $0.header.groupId?.twHex == group.group_id }
                .sorted { $0.header.timestamp < $1.header.timestamp }
            let items = mine.map { message in
                let result = groupSessions.decryptGroupMessage(message)
                let payload = result.text.map { MessagePayload.decode($0) }
                return GroupThreadItem(
                    id: message.threadItemId,
                    text: payload?.text ?? result.text,
                    error: result.error,
                    isMine: message.header.senderPubkey.twHex == me,
                    senderHex: message.header.senderPubkey.twHex,
                    timestamp: message.header.timestamp,
                    replyTo: payload?.replyTo
                )
            }
            guard isCurrentFamily(generation: generation, client: client) else { return }
            // Set the "current" pointer only on success (see
            // `loadDirectThread`).
            selectedGroupId = group.group_id
            groupThread = items
            await refreshGroupCallNotes()
            await loadReactions(context: group.group_id)
        } catch {
            guard isCurrentFamily(generation: generation, client: client) else { return }
            surface(error)
        }
    }

    /// On sessionRetired the draft is kept by the view and the
    /// user presses Send again — never silently resent.
    public func sendGroupMessage(group: NodeGroup, text: String, replyTo: String? = nil) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let client = signedClient else { return }
        do {
            let sent = try await groupSessions.sendGroupText(using: client, group: group, text: trimmed, replyTo: replyTo)
            let warnings = sent.shareWarnings + sent.metadataWarnings
            if !warnings.isEmpty {
                for warning in warnings {
                    Self.groupLog.error("Group send warning: \(warning, privacy: .public)")
                }
                warningMessage = "Your message was sent, but it may not reach everyone yet."
            }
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
            let identity = try activeIdentity()
            let bytes = try Messaging.buildEventEnvelope(fields: fields, identity: identity)
            try await client.submitEvent(bytes)
            await loadEvents()
        } catch { surface(error) }
    }

    /// Saves a new version of an existing event: same id,
    /// creator and creation time, `updatedAt` strictly later
    /// than the stored version. A box refusal (e.g. this phone
    /// is not the creator / a recorded parent of the creator)
    /// surfaces in plain words, never silently.
    public func updateEvent(event: NodeEvent, fields: Messaging.EventFields) async {
        guard let client = signedClient else { return }
        do {
            let identity = try activeIdentity()
            let bytes = try Messaging.buildEventEnvelope(
                fields: fields, existing: try event.existingRecord,
                deleted: false, identity: identity
            )
            try await client.updateEvent(eventIdHex: event.event_id, envelopeBytes: bytes)
            await loadEvents()
        } catch { surface(error) }
    }

    /// Deletes an event by sending its signed tombstone
    /// version (the box rejects a body-less DELETE and one
    /// whose payload is not a tombstone). RSVPs are separate
    /// records keyed by event id, so there is no RSVP cleanup
    /// here. A box refusal surfaces in plain words.
    public func deleteEvent(event: NodeEvent) async {
        guard let client = signedClient else { return }
        do {
            let identity = try activeIdentity()
            let bytes = try Messaging.buildEventEnvelope(
                fields: event.eventFields, existing: try event.existingRecord,
                deleted: true, identity: identity
            )
            try await client.deleteEvent(eventIdHex: event.event_id, envelopeBytes: bytes)
            await loadEvents()
        } catch { surface(error) }
    }

    /// Posts this phone's answer for one event ("yes" or "no")
    /// as a newer type-180 RSVP, then reloads that event's RSVPs
    /// so the screen shows the box's answer, not just the tap.
    /// A failure is recorded on that event's RSVP section.
    public func postRsvp(eventIdHex: String, status: String) async {
        let key = Self.rsvpKey(forEventId: eventIdHex)
        guard status == EventRsvps.goingStatus || status == EventRsvps.notGoingStatus else {
            rsvpErrorsByEvent[key] = "That answer could not be sent. Please try again."
            return
        }
        guard let client = signedClient else { return }
        guard !rsvpPostingEventIds.contains(key) else { return }
        // Tapping your current answer again posts nothing new.
        guard myRsvpStatus(forEventId: key) != status else { return }
        rsvpPostingEventIds.insert(key)
        defer { rsvpPostingEventIds.remove(key) }
        do {
            let identity = try activeIdentity()
            let bytes = try EventRsvps.buildEnvelope(
                eventIdHex: key, status: status, identity: identity)
            try await client.submitEventRsvp(bytes)
        } catch {
            rsvpErrorsByEvent[key] = FriendlyError.message(for: error)
            return
        }
        await loadRsvps(forEventId: key)
    }

    // MARK: Formatting helpers

    /// Plain-words description of a failure for the UI. Kept for
    /// existing call sites; all wording comes from FriendlyError,
    /// so raw bodies and Swift descriptions never reach the screen.
    public static func describe(_ error: Error) -> String {
        FriendlyError.message(for: error)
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

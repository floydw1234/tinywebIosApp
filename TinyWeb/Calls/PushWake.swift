import AVFoundation
import CallKit
import Foundation
import os
import PushKit

/// The two ways to push to an iPhone, each with its own token. Its raw
/// value is the box's `platform`.
public enum PushPlatform: String, CaseIterable, Sendable {
    /// The PushKit token. iOS makes every push to it ring as a call.
    case calls = "apns"
    /// The ordinary token: shows a notification.
    case notices = "apns-alert"
}

/// Pure, testable logic for VoIP push wake-ups: token coding,
/// the registration payload shape, and the wake decision
/// (report a real invite, report a placeholder, or stay quiet
/// because the in-app ring is already showing that call).
public enum PushWake {
    /// APNs environment registrations use, derived from the
    /// build rather than a free-standing constant: debug builds
    /// carry the `development` aps-environment entitlement
    /// (sandbox tokens); release builds carry `production`.
    /// Deriving it here keeps the registered environment from
    /// silently disagreeing with the entitlement the day the
    /// release entitlement flips — that mismatch makes every
    /// wake fail while registration still reports success.
    public static var apnsEnvironment: String {
        #if DEBUG
        return "sandbox"
        #else
        return "production"
        #endif
    }

    /// How old an invite may be and still count as a live ring
    /// on wake. The one ring window, shared with the polled-
    /// invite staleness check and the cold-start poll cursor.
    public static let liveInviteWindow: UInt64 = Calls.ringWindow

    /// Seconds the wake fetch may take before the wake falls
    /// back to a placeholder report. iOS gives a VoIP wake a
    /// short window and mandates a CallKit report inside it, so
    /// the fetch is bounded instead of open-ended.
    public static let wakeFetchTimeoutSeconds: TimeInterval = 5

    /// Lowercase hex for a PushKit token, as the box expects it.
    public static func tokenHex(_ token: Data) -> String {
        TinyWebHex.encode(token)
    }

    /// First 8 hex digits — the most that may ever be logged.
    public static func tokenPrefix(_ tokenHex: String) -> String {
        String(tokenHex.prefix(8))
    }

    /// JSON body for `POST /push/register`. The box requires
    /// `device_pubkey` when the member has several trusted
    /// devices (`resolve_push_device`), so the registering
    /// device always names itself.
    public static func registerBody(
        tokenHex: String, platform: PushPlatform = .calls, devicePubkeyHex: String? = nil
    ) -> [String: Any] {
        var body: [String: Any] = [
            "platform": platform.rawValue,
            "token": tokenHex,
            "environment": apnsEnvironment,
        ]
        if let devicePubkeyHex, !devicePubkeyHex.isEmpty {
            body["device_pubkey"] = devicePubkeyHex
        }
        return body
    }

    /// JSON body for `POST /push/unregister`: the call token's.
    public static func unregisterBody(devicePubkeyHex: String? = nil) -> [String: Any] {
        var body: [String: Any] = ["platform": PushPlatform.calls.rawValue]
        if let devicePubkeyHex, !devicePubkeyHex.isEmpty {
            body["device_pubkey"] = devicePubkeyHex
        }
        return body
    }

    /// Signal kinds that close a call: a later one of these for
    /// the same call means its invite was already answered,
    /// declined, or ended and must not ring.
    private static let resolvingKinds: Set<String> = ["accept", "decline", "end"]

    /// True when a later signal in the same list resolves the
    /// invite at `index` (answered, declined, or ended). List
    /// order is the box's order (oldest first); a resolving
    /// signal also counts when its timestamp is not older.
    private static func isResolved(
        invite: NodeCallSignal, index: Int, in signals: [NodeCallSignal]
    ) -> Bool {
        for (otherIndex, other) in signals.enumerated() {
            guard other.call_id == invite.call_id,
                  resolvingKinds.contains(other.kind) else { continue }
            if otherIndex > index || other.created_at > invite.created_at {
                return true
            }
        }
        return false
    }

    private static func isExpired(_ invite: NodeCallSignal, now: UInt64) -> Bool {
        !Calls.isInviteLive(createdAt: invite.created_at, now: now)
    }

    private static func isWrongMember(
        _ invite: NodeCallSignal, users: [NodeUser], myMemberHex: String?
    ) -> Bool {
        if let myMemberHex, invite.from_member_pubkey == myMemberHex {
            return true
        }
        // With no household list loaded there is nobody to check
        // against; the fetch itself is scoped to this member.
        guard !users.isEmpty else { return false }
        return !users.contains { $0.pubkey == invite.from_member_pubkey }
    }

    /// The full wake decision over one fetched signal list,
    /// with the counts and reason the Push log records.
    public static func evaluate(
        signals: [NodeCallSignal],
        users: [NodeUser],
        now: UInt64,
        ringingCallId: String?,
        myMemberHex: String? = nil
    ) -> WakeEvaluation {
        let invites = signals.enumerated().filter { $0.element.kind == "invite" }
        func rejected(
            _ reason: WakeRejection, _ invite: NodeCallSignal
        ) -> WakeEvaluation {
            WakeEvaluation(
                decision: .reportPlaceholder,
                signalCount: signals.count,
                inviteCount: invites.count,
                chosenCallId: nil,
                rejection: reason,
                rejectedCallId: invite.call_id,
                rejectedFromMemberHex: invite.from_member_pubkey
            )
        }
        // A call already ringing in-app is ringable by
        // definition: attach to it, never re-ring or replace it
        // with a placeholder.
        if let ringingCallId,
           let ringing = invites.first(where: { $0.element.call_id == ringingCallId }),
           !isResolved(invite: ringing.element, index: ringing.offset, in: signals) {
            return WakeEvaluation(
                decision: .suppressDuplicate(callId: ringingCallId),
                signalCount: signals.count,
                inviteCount: invites.count,
                chosenCallId: ringingCallId,
                rejection: nil,
                rejectedCallId: nil,
                rejectedFromMemberHex: nil
            )
        }
        // Newest first: later list position wins ties, as the
        // box returns signals oldest first.
        let newestFirst = invites.sorted {
            if $0.element.created_at != $1.element.created_at {
                return $0.element.created_at > $1.element.created_at
            }
            return $0.offset > $1.offset
        }
        var newestRejection: WakeEvaluation?
        for candidate in newestFirst {
            let invite = candidate.element
            if isExpired(invite, now: now) {
                if newestRejection == nil { newestRejection = rejected(.expired, invite) }
                continue
            }
            if isResolved(invite: invite, index: candidate.offset, in: signals) {
                if newestRejection == nil { newestRejection = rejected(.resolved, invite) }
                continue
            }
            if isWrongMember(invite, users: users, myMemberHex: myMemberHex) {
                if newestRejection == nil { newestRejection = rejected(.wrongMember, invite) }
                continue
            }
            // Ringing needs no media: SDP and fingerprint are
            // validated when the call is answered, not here.
            let callerName = users.first { $0.pubkey == invite.from_member_pubkey }?
                .username ?? "TinyWeb call"
            return WakeEvaluation(
                decision: .reportInvite(
                    callId: invite.call_id,
                    callerName: callerName,
                    hasVideo: CallMedia.fromSDP(invite.payload) == .video
                ),
                signalCount: signals.count,
                inviteCount: invites.count,
                chosenCallId: invite.call_id,
                rejection: nil,
                rejectedCallId: nil,
                rejectedFromMemberHex: nil
            )
        }
        if let newestRejection { return newestRejection }
        return WakeEvaluation(
            decision: .reportPlaceholder,
            signalCount: signals.count,
            inviteCount: invites.count,
            chosenCallId: nil,
            rejection: .noneInList,
            rejectedCallId: nil,
            rejectedFromMemberHex: nil
        )
    }

    /// The newest still-live, unresolved invite in a fetched
    /// signal batch, or nil when the wake found no ringable call.
    public static func liveInvite(
        in signals: [NodeCallSignal], now: UInt64
    ) -> NodeCallSignal? {
        let evaluation = evaluate(
            signals: signals, users: [], now: now, ringingCallId: nil)
        guard let callId = evaluation.chosenCallId else { return nil }
        return signals.last { $0.call_id == callId && $0.kind == "invite" }
    }

    /// What CallKit must do for one wake. Every wake that is not
    /// a duplicate ends in a report — iOS requires it.
    public static func decide(
        signals: [NodeCallSignal],
        users: [NodeUser],
        now: UInt64,
        ringingCallId: String?,
        myMemberHex: String? = nil
    ) -> WakeDecision {
        evaluate(
            signals: signals, users: users, now: now,
            ringingCallId: ringingCallId, myMemberHex: myMemberHex
        ).decision
    }

    /// The CallKit call UUID for a 16-byte call id (hex), so the
    /// same call always maps to the same CallKit call.
    public static func callUUID(fromCallIdHex callIdHex: String) -> UUID? {
        guard let bytes = try? TinyWebHex.decode(callIdHex), bytes.count == 16 else {
            return nil
        }
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }
}

/// Why the newest invite in a wake fetch was not picked.
public enum WakeRejection: String, Equatable {
    case noneInList = "none in list"
    case expired
    case resolved
    case wrongMember = "wrong member"
}

/// One wake decision plus the counts and reason behind it,
/// so the handler can log exactly what it saw and chose.
public struct WakeEvaluation: Equatable {
    public var decision: WakeDecision
    public var signalCount: Int
    public var inviteCount: Int
    public var chosenCallId: String?
    public var rejection: WakeRejection?
    public var rejectedCallId: String?
    public var rejectedFromMemberHex: String?

    /// One-line, log-safe summary: counts and 8-char id
    /// prefixes only, never a full id or token.
    public var logSummary: String {
        if let chosenCallId {
            return "fetched \(signalCount) signals, \(inviteCount) invites; "
                + "picked call \(String(chosenCallId.prefix(8)))"
        }
        if let rejection {
            var summary = "fetched \(signalCount) signals, \(inviteCount) invites; "
                + "no ringable invite: \(rejection.rawValue)"
            if let rejectedCallId {
                summary += " (newest rejected call \(String(rejectedCallId.prefix(8))))"
            }
            return summary
        }
        return "fetched \(signalCount) signals, \(inviteCount) invites"
    }
}

/// The three ways one VoIP wake can end.
public enum WakeDecision: Equatable {
    /// A live invite is waiting: report it with the caller's
    /// name and whether it carries video.
    case reportInvite(callId: String, callerName: String, hasVideo: Bool)
    /// No live invite (stale or test wake): still report a
    /// minimal call and end it right away.
    case reportPlaceholder
    /// The in-app incoming UI already rings for this call:
    /// presenting CallKit too would double-ring.
    case suppressDuplicate(callId: String)
}

/// Which presentation answered a call. Both presentations
/// answer the same call id, so the first answer wins and the
/// other presentation is only ever synced, never re-answered.
public enum CallAnswerPath: String, Equatable {
    case app
    case callKit
}

/// PushKit registration + CallKit reporting for call wakes.
///
/// The registry is created in `start()`, early in the app
/// lifecycle. Token events and push events are forwarded to the
/// hooks `AppModel` installs; this class owns no node state of
/// its own beyond the latest token, so a token that arrives
/// before enrollment is kept and handed over again whenever the
/// model (re)builds its signed client.
public final class VoIPPushManager: NSObject {
    public static let log = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "TinyWeb", category: "Push")
    /// The wake-to-answer sequence, in the same "Calls" stream
    /// as the engine's lines so one live test reads in order.
    public static let callsLog = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "TinyWeb", category: "Calls")

    /// Latest token as lowercase hex; nil after invalidation.
    public private(set) var currentTokenHex: String?
    /// The phone's other token, for notifications. Kept beside the
    /// call token so that every family registers both.
    public var noticeTokenHex: String?

    /// A token arrived or rotated. Called on every launch too —
    /// PushKit re-delivers the current token to its delegate.
    public var onToken: ((String) -> Void)?
    /// The token was invalidated; the box registration must go.
    public var onTokenInvalidated: (() -> Void)?
    /// One wake arrived. The handler fetches pending signals,
    /// feeds any live invite to the call engine, and answers
    /// what CallKit should show.
    public var wakeHandler: (() async -> WakeDecision)?
    /// An answer is about to be accepted. CallKit turns the call's
    /// audio on as soon as it is, so anything else holding the audio
    /// must let go here, before this returns.
    public var onWillAnswer: (@MainActor () -> Void)?
    /// The person answered in the CallKit UI.
    public var onAnswer: ((String) -> Void)?
    /// The person declined or hung up in the CallKit UI.
    public var onEnd: ((String) -> Void)?
    /// CallKit reset its calls; the app side must clear too.
    public var onProviderReset: (() -> Void)?

    /// Whether the app is in the foreground. Tracked so a call
    /// bound while the provider was unavailable can still be
    /// presented when the app leaves the foreground; reporting
    /// itself no longer depends on it (every call is reported).
    public var isAppActive: Bool = false

    private var registry: PKPushRegistry?
    private var provider: CXProvider?
    private let callController = CXCallController()
    /// The one call this manager is bound to. The CallKit
    /// report and the in-app incoming state share this call id;
    /// every dedupe in this class keys on it, never the caller.
    public private(set) var reportedCallUUID: UUID?
    public private(set) var reportedCallIdHex: String?
    /// True once the bound call has actually been presented to
    /// CallKit. A foreground ring binds silently first and is
    /// presented if the app leaves the foreground still ringing.
    public private(set) var reportedCallPresented: Bool = false
    /// The bound call once answered, and by which presentation.
    public private(set) var answeredCallIdHex: String?
    public private(set) var answeredVia: CallAnswerPath?
    /// True when the bound call is one this phone placed
    /// (through `CXStartCallAction`), not one it received.
    public private(set) var boundCallIsOutgoing: Bool = false
    /// Performs the CallKit answer action for a UUID. Nil uses
    /// the real `CXCallController`; tests substitute a recorder.
    public var answerActionRequester: ((UUID) -> Void)?
    /// Performs the CallKit end action for a UUID. Nil uses
    /// the real `CXCallController`; tests substitute a recorder.
    public var endActionRequester: ((UUID) -> Void)?
    /// Performs the CallKit start action for a UUID, handle,
    /// and video flag. Nil uses the real `CXCallController`;
    /// tests substitute a recorder.
    public var startActionRequester: ((UUID, String, Bool) -> Void)?
    /// Every answer/end action requested of CallKit, by UUID,
    /// in order. Kept for the life of the binding so the
    /// lifecycle is observable (and testable) without CallKit.
    public private(set) var requestedAnswerUUIDs: [UUID] = []
    public private(set) var requestedEndUUIDs: [UUID] = []
    public private(set) var requestedStartUUIDs: [UUID] = []
    private var reportedCallerName: String = "TinyWeb call"
    private var reportedHasVideo: Bool = false

    public override init() { super.init() }

    /// Creates the VoIP push registry and the CallKit provider.
    /// Called once, from `AppModel.bootstrap()`.
    public func start() {
        guard registry == nil else { return }
        let registry = PKPushRegistry(queue: .main)
        registry.delegate = self
        registry.desiredPushTypes = [.voIP]
        self.registry = registry

        let configuration = CXProviderConfiguration()
        configuration.supportsVideo = true
        configuration.maximumCallsPerCallGroup = 1
        configuration.supportedHandleTypes = [.generic]
        let provider = CXProvider(configuration: configuration)
        provider.setDelegate(self, queue: .main)
        self.provider = provider
        Self.log.info("VoIP push registry and CallKit provider started")
    }

    /// Ends the bound CallKit call, if any — used when the call
    /// ends through the in-app UI or a remote end/decline signal
    /// instead of the CallKit UI. Always clears the per-call
    /// binding (UUID mapping + answered record) for that call,
    /// whether or not a provider exists, so the next call starts
    /// completely clean.
    public func endReportedCall(reason: String = "ended") {
        guard let callId = reportedCallIdHex, let uuid = reportedCallUUID else { return }
        let wasPresented = reportedCallPresented
        reportedCallUUID = nil
        reportedCallIdHex = nil
        reportedCallPresented = false
        answeredCallIdHex = nil
        answeredVia = nil
        boundCallIsOutgoing = false
        reportedCallerName = "TinyWeb call"
        reportedHasVideo = false
        Self.callsLog.info("Calls ended (\(reason, privacy: .public)) call \(String(callId.prefix(8)), privacy: .public) uuid \(uuid.uuidString, privacy: .public)")
        Self.callsLog.info("Calls state cleared for call \(String(callId.prefix(8)), privacy: .public)")
        if wasPresented {
            // Presented calls end through the CallKit end
            // action, keyed by UUID, so answering/ending in
            // either place resolves both. The delegate echo
            // finds the binding already cleared and only
            // fulfills.
            requestEndCallAction(uuid: uuid, callId: callId)
            return
        }
        guard let provider else { return }
        let endedReason: CXCallEndedReason =
            (reason == "missed" || reason == "timeout") ? .unanswered : .remoteEnded
        provider.reportCall(with: uuid, endedAt: Date(), reason: endedReason)
        Self.log.info("CallKit call ended outside the CallKit UI")
    }

    /// Requests the CallKit answer action for the bound call:
    /// this is what stops the system banner ringing. Recorded
    /// by UUID before the request goes out.
    private func requestAnswerCallAction(uuid: UUID, callId: String) {
        requestedAnswerUUIDs.append(uuid)
        Self.callsLog.info("Calls CallKit answer action performed for call \(String(callId.prefix(8)), privacy: .public) uuid \(uuid.uuidString, privacy: .public); banner should stop")
        if let answerActionRequester {
            answerActionRequester(uuid)
            return
        }
        let action = CXAnswerCallAction(call: uuid)
        callController.request(CXTransaction(action: action)) { error in
            if let error {
                Self.log.error("CallKit answer sync failed: \(error.localizedDescription, privacy: .public)")
                Self.callsLog.error("Calls CallKit answer action failed for call \(String(callId.prefix(8)), privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// Requests the CallKit end action for a call, keyed by
    /// UUID. Recorded before the request goes out.
    private func requestEndCallAction(uuid: UUID, callId: String) {
        requestedEndUUIDs.append(uuid)
        Self.callsLog.info("Calls CallKit end action performed for call \(String(callId.prefix(8)), privacy: .public) uuid \(uuid.uuidString, privacy: .public); end performed in both")
        if let endActionRequester {
            endActionRequester(uuid)
            return
        }
        let action = CXEndCallAction(call: uuid)
        callController.request(CXTransaction(action: action)) { error in
            if let error {
                Self.log.error("CallKit end sync failed: \(error.localizedDescription, privacy: .public)")
                Self.callsLog.error("Calls CallKit end action failed for call \(String(callId.prefix(8)), privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// Binds this manager to one incoming call and presents it
    /// to CallKit (in the foreground CallKit shows no ring UI,
    /// but the call must exist for its answer action — and the
    /// audio activation that follows — to work). The
    /// binding is the single identity shared with the in-app
    /// incoming state: reporting the same call id again is a
    /// duplicate and changes nothing, and reporting a different
    /// call first clears the stale call's records.
    public func reportIncomingCall(callId: String, callerName: String, hasVideo: Bool) {
        if reportedCallIdHex == callId {
            Self.callsLog.info("Calls duplicate report for call \(String(callId.prefix(8)), privacy: .public) ignored; already bound to that call")
            return
        }
        if reportedCallIdHex != nil {
            endReportedCall(reason: "replaced")
        }
        let uuid = PushWake.callUUID(fromCallIdHex: callId) ?? UUID()
        reportedCallUUID = uuid
        reportedCallIdHex = callId
        reportedCallPresented = false
        answeredCallIdHex = nil
        answeredVia = nil
        boundCallIsOutgoing = false
        requestedAnswerUUIDs = []
        requestedEndUUIDs = []
        requestedStartUUIDs = []
        reportedCallerName = callerName
        reportedHasVideo = hasVideo
        Self.callsLog.info("Calls reported call \(String(callId.prefix(8)), privacy: .public) uuid \(uuid.uuidString, privacy: .public) to CallKit at \(Date().timeIntervalSince1970, privacy: .public)")
        presentReportedCallIfNeeded()
    }

    /// True while the bound call still needs (and may get) a
    /// CallKit presentation: bound, unpresented, unanswered.
    /// An answered call is never presented — presenting one
    /// rings it again over the live call.
    public var shouldPresentBoundCall: Bool {
        reportedCallIdHex != nil && reportedCallUUID != nil
            && !reportedCallPresented && answeredCallIdHex == nil
    }

    /// Records that the bound call is now presented to
    /// CallKit (ringing in the system UI).
    func noteBoundCallPresented() {
        reportedCallPresented = true
    }

    /// Presents the bound call to CallKit when it is not
    /// presented yet. Every incoming call is reported, even in
    /// the foreground: CallKit shows no system ring UI while
    /// the app is in the foreground (the in-app screen rings),
    /// but the reported call is what lets an in-app answer go
    /// through CXAnswerCallAction — and that action is what
    /// makes CallKit activate the audio session. A binding
    /// that is never reported can never activate audio.
    public func presentReportedCallIfNeeded() {
        guard let callId = reportedCallIdHex, let uuid = reportedCallUUID,
              !reportedCallPresented else { return }
        guard answeredCallIdHex == nil else {
            Self.callsLog.info("Calls call \(String(callId.prefix(8)), privacy: .public) already answered; CallKit presentation skipped so it cannot ring over the live call")
            return
        }
        guard let provider else {
            Self.log.error("Wake arrived before the CallKit provider started; cannot report")
            return
        }
        let update = CXCallUpdate()
        update.remoteHandle = CXHandle(type: .generic, value: reportedCallerName)
        update.localizedCallerName = reportedCallerName
        update.hasVideo = reportedHasVideo
        update.supportsHolding = false
        update.supportsGrouping = false
        update.supportsUngrouping = false
        update.supportsDTMF = false
        noteBoundCallPresented()
        provider.reportNewIncomingCall(with: uuid, update: update) { error in
            if let error {
                Self.log.error("CallKit report failed: \(error.localizedDescription, privacy: .public)")
                Self.callsLog.error("CallKit report failed for call \(String(callId.prefix(8)), privacy: .public): \(error.localizedDescription, privacy: .public)")
            } else {
                Self.log.info("CallKit reported incoming call \(callId, privacy: .public)")
            }
        }
    }

    /// The app left the foreground: present a still-ringing
    /// bound call for real so the lock screen rings it.
    public func appDidEnterBackground() {
        isAppActive = false
        presentReportedCallIfNeeded()
    }

    /// Marks the bound call answered by one presentation. The
    /// first answer for a call id wins; a second mark for the
    /// same call (the other presentation being synced) returns
    /// false and changes nothing. Answering in the app requests
    /// the CallKit answer action so the system ring stops at
    /// once; the resulting delegate callback sees the call
    /// already answered and only fulfills.
    @discardableResult
    public func markAnswered(callId: String, via path: CallAnswerPath) -> Bool {
        guard reportedCallIdHex == callId, let uuid = reportedCallUUID else { return false }
        if answeredCallIdHex == callId {
            Self.callsLog.info("Calls call \(String(callId.prefix(8)), privacy: .public) already answered via \(self.answeredVia?.rawValue ?? "unknown", privacy: .public); syncing \(path.rawValue, privacy: .public) presentation")
            return false
        }
        answeredCallIdHex = callId
        answeredVia = path
        switch path {
        case .app:
            Self.callsLog.info("Calls answer path: in-app for call \(String(callId.prefix(8)), privacy: .public) uuid \(uuid.uuidString, privacy: .public)")
            // Every bound call is reported to CallKit, so the
            // answer always goes through CXAnswerCallAction:
            // that action stops any system ring AND makes
            // CallKit activate the audio session, exactly as
            // for a system-UI answer. (Before this, a call
            // bound silently in the foreground skipped the
            // action, CallKit never activated audio, and the
            // connected call was silent.)
            requestAnswerCallAction(uuid: uuid, callId: callId)
        case .callKit:
            Self.callsLog.info("Calls answer path: system UI (CallKit) for call \(String(callId.prefix(8)), privacy: .public)")
        }
        return true
    }

    /// Places an outgoing call through CallKit: binds this
    /// manager to the call and performs a real
    /// CXStartCallAction, which is what makes CallKit activate
    /// the audio session for outgoing calls (didActivate then
    /// reaches the engine like any other path). Without this,
    /// an outgoing call has no CallKit call at all and its
    /// audio session is never activated.
    public func startOutgoingCall(callId: String, handle: String, hasVideo: Bool) {
        if reportedCallIdHex == callId {
            Self.callsLog.info("Calls duplicate outgoing start for call \(String(callId.prefix(8)), privacy: .public) ignored; already bound to that call")
            return
        }
        if reportedCallIdHex != nil {
            endReportedCall(reason: "replaced")
        }
        let uuid = PushWake.callUUID(fromCallIdHex: callId) ?? UUID()
        reportedCallUUID = uuid
        reportedCallIdHex = callId
        // Placed through the controller: the call stands in
        // CallKit from the start, so ending it goes through
        // the end action like a presented incoming call.
        reportedCallPresented = true
        answeredCallIdHex = nil
        answeredVia = nil
        boundCallIsOutgoing = true
        requestedAnswerUUIDs = []
        requestedEndUUIDs = []
        requestedStartUUIDs = []
        reportedCallerName = handle
        reportedHasVideo = hasVideo
        Self.callsLog.info("Calls call path: outgoing for call \(String(callId.prefix(8)), privacy: .public) uuid \(uuid.uuidString, privacy: .public)")
        requestStartCallAction(uuid: uuid, callId: callId, handle: handle, hasVideo: hasVideo)
    }

    /// Requests the CallKit start action for a call, keyed by
    /// UUID. Recorded before the request goes out.
    private func requestStartCallAction(uuid: UUID, callId: String, handle: String, hasVideo: Bool) {
        requestedStartUUIDs.append(uuid)
        Self.callsLog.info("Calls CallKit start action performed for call \(String(callId.prefix(8)), privacy: .public) uuid \(uuid.uuidString, privacy: .public)")
        if let startActionRequester {
            startActionRequester(uuid, handle, hasVideo)
            return
        }
        let action = CXStartCallAction(call: uuid, handle: CXHandle(type: .generic, value: handle))
        action.isVideo = hasVideo
        callController.request(CXTransaction(action: action)) { error in
            if let error {
                Self.log.error("CallKit start failed: \(error.localizedDescription, privacy: .public)")
                Self.callsLog.error("Calls CallKit start action failed for call \(String(callId.prefix(8)), privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    // MARK: CallKit reporting

    private func report(_ decision: WakeDecision) {
        guard let provider else {
            // Without a provider the wake cannot be reported;
            // still bind a real invite so a later answer/decline
            // from either presentation finds the one call.
            if case .reportInvite(let callId, let callerName, let hasVideo) = decision {
                reportIncomingCall(callId: callId, callerName: callerName, hasVideo: hasVideo)
            }
            Self.log.error("Wake arrived before the CallKit provider started; cannot report")
            return
        }
        switch decision {
        case .suppressDuplicate(let callId):
            // Suppress only when the call is verifiably already
            // presented. A bound-but-never-presented call (the
            // provider was missing at bind time) is still owed
            // its CallKit report — staying silent there is the
            // outcome iOS revokes VoIP entitlement for.
            if shouldPresentBoundCall {
                Self.log.info("Wake duplicates a bound but unpresented call \(callId, privacy: .public); presenting it now")
                presentReportedCallIfNeeded()
            } else {
                Self.log.info("Wake duplicates the in-app ring for call \(callId, privacy: .public); CallKit left alone")
            }
            Self.callsLog.info("Calls wake duplicate for call \(String(callId.prefix(8)), privacy: .public); one ring already shows that call")
        case .reportInvite(let callId, let callerName, let hasVideo):
            reportIncomingCall(callId: callId, callerName: callerName, hasVideo: hasVideo)
        case .reportPlaceholder:
            Self.log.info("Wake found no live call; reporting a minimal call and ending it")
            let uuid = UUID()
            let update = CXCallUpdate()
            update.remoteHandle = CXHandle(type: .generic, value: "TinyWeb call")
            update.localizedCallerName = "TinyWeb call"
            update.hasVideo = false
            provider.reportNewIncomingCall(with: uuid, update: update) { error in
                if let error {
                    Self.log.error("CallKit placeholder report failed: \(error.localizedDescription, privacy: .public)")
                }
                // Reported or not, the placeholder never rings on:
                // end it right away either way.
                provider.reportCall(with: uuid, endedAt: Date(), reason: .unanswered)
            }
        }
    }
}

// MARK: - PKPushRegistryDelegate

extension VoIPPushManager: PKPushRegistryDelegate {
    public func pushRegistry(
        _ registry: PKPushRegistry,
        didUpdate pushCredentials: PKPushCredentials,
        for type: PKPushType
    ) {
        guard type == .voIP else { return }
        let hex = PushWake.tokenHex(pushCredentials.token)
        currentTokenHex = hex
        Self.log.info("VoIP token updated, prefix \(PushWake.tokenPrefix(hex), privacy: .public)")
        onToken?(hex)
    }

    public func pushRegistry(
        _ registry: PKPushRegistry,
        didInvalidatePushTokenFor type: PKPushType
    ) {
        guard type == .voIP else { return }
        currentTokenHex = nil
        Self.log.info("VoIP token invalidated")
        onTokenInvalidated?()
    }

    public func pushRegistry(
        _ registry: PKPushRegistry,
        didReceiveIncomingPushWith payload: PKPushPayload,
        for type: PKPushType,
        completion: @escaping () -> Void
    ) {
        guard type == .voIP else { completion(); return }
        Self.log.info("VoIP wake received")
        Self.callsLog.info("Wake received at \(Date().timeIntervalSince1970, privacy: .public)")
        // iOS requires every VoIP push to reach CallKit. The
        // handler always answers with a report (real or
        // placeholder) unless the in-app ring already shows the
        // same call; only then may the wake go unreported, and
        // only because that call is already presented.
        Task { @MainActor [weak self] in
            let decision = await self?.wakeHandler?() ?? .reportPlaceholder
            self?.report(decision)
            completion()
        }
    }
}

// MARK: - CXProviderDelegate

extension VoIPPushManager: CXProviderDelegate {
    public func providerDidReset(_ provider: CXProvider) {
        let clearedCallId = reportedCallIdHex
        reportedCallUUID = nil
        reportedCallIdHex = nil
        reportedCallPresented = false
        answeredCallIdHex = nil
        answeredVia = nil
        boundCallIsOutgoing = false
        Self.log.info("CallKit provider reset")
        if let clearedCallId {
            Self.callsLog.info("Calls state cleared for call \(String(clearedCallId.prefix(8)), privacy: .public) after provider reset")
        }
        onProviderReset?()
    }

    public func provider(_ provider: CXProvider, perform action: CXStartCallAction) {
        // Outgoing call placed through CXCallController: the
        // engine starts in AppModel.startCall; fulfilling here
        // is what lets CallKit activate the audio session
        // (didActivate) for the outgoing path.
        Self.callsLog.info("Calls CallKit start action fulfilled uuid \(action.callUUID.uuidString, privacy: .public)")
        action.fulfill()
    }

    public func provider(_ provider: CXProvider, perform action: CXAnswerCallAction) {
        let callId = reportedCallIdHex
        // The provider's queue is the main queue (see `setDelegate`).
        MainActor.assumeIsolated { onWillAnswer?() }
        action.fulfill()
        Self.callsLog.info("Calls CallKit answer action fulfilled uuid \(action.callUUID.uuidString, privacy: .public); banner should stop")
        if let callId {
            Self.log.info("CallKit answered call \(callId, privacy: .public)")
            // First answer wins: when the app already answered
            // and only requested this action to stop the system
            // ring, fulfill without answering a second time.
            guard markAnswered(callId: callId, via: .callKit) else { return }
            onAnswer?(callId)
        }
    }

    public func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
        let callId = reportedCallIdHex
        // Clear first: ending through the engine will try to end
        // the CallKit call again, and that must be a no-op.
        reportedCallUUID = nil
        reportedCallIdHex = nil
        reportedCallPresented = false
        answeredCallIdHex = nil
        answeredVia = nil
        boundCallIsOutgoing = false
        action.fulfill()
        if let callId {
            Self.log.info("CallKit ended call \(callId, privacy: .public)")
            Self.callsLog.info("Calls ended (via CallKit) call \(String(callId.prefix(8)), privacy: .public)")
            Self.callsLog.info("Calls state cleared for call \(String(callId.prefix(8)), privacy: .public)")
            onEnd?(callId)
        }
    }

    public func provider(_ provider: CXProvider, didActivate audioSession: AVAudioSession) {
        Self.log.info("CallKit activated the audio session")
        Self.callsLog.info("Calls CallKit didActivate audio session; audio should be live")
        // CallKit owns activation here: WebRTC must be told, or
        // its audio unit never starts and the call is silent.
        CallEngine.handleCallKitAudioActivated(audioSession)
    }

    public func provider(_ provider: CXProvider, didDeactivate audioSession: AVAudioSession) {
        Self.log.info("CallKit deactivated the audio session")
        CallEngine.handleCallKitAudioDeactivated(audioSession)
    }
}

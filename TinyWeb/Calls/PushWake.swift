import AVFoundation
import CallKit
import Foundation
import os
import PushKit

/// Pure, testable logic for VoIP push wake-ups: token coding,
/// the registration payload shape, and the wake decision
/// (report a real invite, report a placeholder, or stay quiet
/// because the in-app ring is already showing that call).
public enum PushWake {
    /// Payload `platform` for every push registration.
    public static let apnsPlatform = "apns"

    /// APNs environment these dev builds register with. It must
    /// match the `aps-environment` entitlement (`development`),
    /// whose tokens are sandbox tokens. When the entitlement
    /// moves to `production`, this constant moves with it.
    public static let apnsEnvironment = "sandbox"

    /// How old an invite may be and still count as a live ring
    /// on wake. Mirrors the stale-invite cutoff the call engine
    /// already applies to polled invites.
    public static let liveInviteWindow: UInt64 = 45

    /// Lowercase hex for a PushKit token, as the box expects it.
    public static func tokenHex(_ token: Data) -> String {
        TinyWebHex.encode(token)
    }

    /// First 8 hex digits — the most that may ever be logged.
    public static func tokenPrefix(_ tokenHex: String) -> String {
        String(tokenHex.prefix(8))
    }

    /// JSON body for `POST /push/register`.
    public static func registerBody(tokenHex: String) -> [String: Any] {
        [
            "platform": apnsPlatform,
            "token": tokenHex,
            "environment": apnsEnvironment,
        ]
    }

    /// JSON body for `POST /push/unregister`.
    public static func unregisterBody() -> [String: Any] {
        ["platform": apnsPlatform]
    }

    /// The newest still-live invite in a fetched signal batch,
    /// or nil when the wake found no ringable call.
    public static func liveInvite(
        in signals: [NodeCallSignal], now: UInt64
    ) -> NodeCallSignal? {
        signals.last { signal in
            guard signal.kind == "invite", !signal.payload.isEmpty else { return false }
            // A future timestamp is clock skew, not age.
            guard signal.created_at <= now else { return true }
            return now - signal.created_at <= liveInviteWindow
        }
    }

    /// What CallKit must do for one wake. Every wake that is not
    /// a duplicate ends in a report — iOS requires it.
    public static func decide(
        signals: [NodeCallSignal],
        users: [NodeUser],
        now: UInt64,
        ringingCallId: String?
    ) -> WakeDecision {
        guard let invite = liveInvite(in: signals, now: now) else {
            return .reportPlaceholder
        }
        if ringingCallId == invite.call_id {
            return .suppressDuplicate(callId: invite.call_id)
        }
        let callerName = users.first { $0.pubkey == invite.from_member_pubkey }?
            .username ?? "TinyWeb call"
        return .reportInvite(
            callId: invite.call_id,
            callerName: callerName,
            hasVideo: CallMedia.fromSDP(invite.payload) == .video
        )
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

    /// Latest token as lowercase hex; nil after invalidation.
    public private(set) var currentTokenHex: String?

    /// A token arrived or rotated. Called on every launch too —
    /// PushKit re-delivers the current token to its delegate.
    public var onToken: ((String) -> Void)?
    /// The token was invalidated; the box registration must go.
    public var onTokenInvalidated: (() -> Void)?
    /// One wake arrived. The handler fetches pending signals,
    /// feeds any live invite to the call engine, and answers
    /// what CallKit should show.
    public var wakeHandler: (() async -> WakeDecision)?
    /// The person answered in the CallKit UI.
    public var onAnswer: ((String) -> Void)?
    /// The person declined or hung up in the CallKit UI.
    public var onEnd: ((String) -> Void)?

    private var registry: PKPushRegistry?
    private var provider: CXProvider?
    private var reportedCallUUID: UUID?
    private var reportedCallIdHex: String?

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

    /// Ends the CallKit call currently on screen, if any — used
    /// when the call ends through the in-app UI or a remote
    /// end/decline signal instead of the CallKit UI.
    public func endReportedCall() {
        guard let uuid = reportedCallUUID, let provider else { return }
        reportedCallUUID = nil
        reportedCallIdHex = nil
        provider.reportCall(with: uuid, endedAt: Date(), reason: .remoteEnded)
        Self.log.info("CallKit call ended outside the CallKit UI")
    }

    // MARK: CallKit reporting

    private func report(_ decision: WakeDecision) {
        guard let provider else {
            Self.log.error("Wake arrived before the CallKit provider started; cannot report")
            return
        }
        switch decision {
        case .suppressDuplicate(let callId):
            Self.log.info("Wake duplicates the in-app ring for call \(callId, privacy: .public); CallKit left alone")
        case .reportInvite(let callId, let callerName, let hasVideo):
            let uuid = PushWake.callUUID(fromCallIdHex: callId) ?? UUID()
            let update = CXCallUpdate()
            update.remoteHandle = CXHandle(type: .generic, value: callerName)
            update.localizedCallerName = callerName
            update.hasVideo = hasVideo
            update.supportsHolding = false
            update.supportsGrouping = false
            update.supportsUngrouping = false
            update.supportsDTMF = false
            reportedCallUUID = uuid
            reportedCallIdHex = callId
            provider.reportNewIncomingCall(with: uuid, update: update) { error in
                if let error {
                    Self.log.error("CallKit report failed: \(error.localizedDescription, privacy: .public)")
                } else {
                    Self.log.info("CallKit reported incoming call \(callId, privacy: .public)")
                }
            }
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
        reportedCallUUID = nil
        reportedCallIdHex = nil
        Self.log.info("CallKit provider reset")
    }

    public func provider(_ provider: CXProvider, perform action: CXAnswerCallAction) {
        let callId = reportedCallIdHex
        action.fulfill()
        if let callId {
            Self.log.info("CallKit answered call \(callId, privacy: .public)")
            onAnswer?(callId)
        }
    }

    public func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
        let callId = reportedCallIdHex
        // Clear first: ending through the engine will try to end
        // the CallKit call again, and that must be a no-op.
        reportedCallUUID = nil
        reportedCallIdHex = nil
        action.fulfill()
        if let callId {
            Self.log.info("CallKit ended call \(callId, privacy: .public)")
            onEnd?(callId)
        }
    }

    public func provider(_ provider: CXProvider, didActivate audioSession: AVAudioSession) {
        // The call engine configures the session when it prepares
        // media on answer; CallKit activation is only noted here.
        Self.log.info("CallKit activated the audio session")
    }

    public func provider(_ provider: CXProvider, didDeactivate audioSession: AVAudioSession) {
        Self.log.info("CallKit deactivated the audio session")
    }
}

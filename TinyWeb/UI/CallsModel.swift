import AVFoundation
import Combine
import Foundation
import os
import WebRTC

/// What a one-to-one call needs from the family it belongs to.
@MainActor
protocol CallsHost: CallHost {
    var groupCalls: GroupCallsModel { get }
    var lobby: LobbyModel { get }
    var missedCalls: MissedCallsModel { get }
    func callPhaseChanged()
    func enterStoreFatal(_ failure: FamilyStoreOpenException)
}

extension AppModel: CallsHost {}

/// One family's one-to-one voice and video calls, on its box's
/// call signals.
@MainActor
public final class CallsModel: ObservableObject, CallFeature {
    weak var host: (any CallsHost)?
    var callHost: (any CallHost)? { host }

    @Published public var callPhase: CallPhase = .idle {
        didSet { host?.callPhaseChanged() }
    }
    @Published public private(set) var isMuted = false
    @Published public private(set) var isSpeakerOn = false
    @Published public private(set) var isCameraOn = true
    @Published public private(set) var localVideoTrack: RTCVideoTrack?
    @Published public private(set) var remoteVideoTrack: RTCVideoTrack?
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
    /// Test seam (nil in production): a counting factory lets
    /// tests assert exactly one peer connection is created.
    var callEngineFactory: (() -> CallEngine)?
    private(set) var activeCallIdHex: String?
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
    private(set) var queuedCandidates: [String] = []
    /// Local candidates gathered before the call was addressed
    /// (peer/call id not set yet); flushed as soon as it is.
    private var queuedLocalCandidates: [String] = []
    /// Remote candidates that arrived before their invite, by call and
    /// sender (`earlyKey`), so that nobody else's are taken for theirs,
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
    private var restartMachine = CallRestartStateMachine(isCaller: true)
    private var isOriginalCaller = true
    private var reconnectTask: Task<Void, Never>?
    private var restartOfferTask: Task<Void, Never>?
    private var callStatsTask: Task<Void, Never>?
    private var callStartedAt: Date?
    private var lastCallStats: CallStatsSnapshot?
    private var callStatsPosted = false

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
            let signals = genuine(try await client.getCallSignals(
                since: Calls.pollSince(forCursor: callCursor)))
            for signal in signals {
                if signal.created_at > callCursor { callCursor = signal.created_at }
                guard handledCallSignals.markIfNew(signal) else { continue }
                await handleCallSignal(signal)
            }
        } catch let failure as FamilyStoreOpenException {
            Logger.calls.error("Call signal poll halted: family store could not be opened; blocking")
            host?.enterStoreFatal(failure)
        } catch {
            // Signaling poll failures stay quiet in the banner;
            // the next pass retries in ~2s — but they are logged,
            // never swallowed: a persistent failure (revoked
            // device, auth drift) must be visible somewhere.
            Logger.calls.error("Call signal poll failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// The call this family is in, ringing or not.
    var ongoingCallIdHex: String? { callPhase.isActive ? activeCallIdHex : nil }

    /// Rings the call a wake chose. True when it is ringing.
    func ring(callId: String, from signals: [NodeCallSignal]) async -> Bool {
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
        if case .incoming(let id, _, _) = callPhase { return id == callId }
        return false
    }

    /// CallKit answer: route into the engine's accept path. The
    /// manager has already marked this call answered via CallKit;
    /// an app answer for the same call id that is already
    /// connecting or live is that answer's echo and changes
    /// nothing.
    func answerFromCallKit(callId: String) {
        if let active = activeCallIdHex, active == callId,
           (isConnectingOrInCall(callId: callId)) {
            Logger.calls.info("Calls call \(String(callId.prefix(8)), privacy: .public) already answered via app; CallKit confirmed in sync")
            return
        }
        guard case .incoming(let id, _, _) = callPhase, id == callId else {
            VoIPPushManager.log.error("CallKit answer for call \(callId, privacy: .public) found no matching incoming call")
            return
        }
        if answeringCallIdHex == callId {
            Logger.calls.info("CallKit answer for call \(String(callId.prefix(8)), privacy: .public) arrived while an answer is already in flight; the in-flight answer wins")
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

    /// CallKit dropped its calls; this one ends with them.
    func callKitWasReset() {
        guard callPhase.isActive else { return }
        teardownCall(reason: "CallKit reset")
    }

    /// CallKit end: decline while ringing, end once active —
    /// both through the engine's existing signal paths.
    func endFromCallKit(callId: String) {
        guard activeCallIdHex == callId else { return }
        if case .incoming = callPhase {
            declineCall()
        } else if callPhase.isActive {
            endCall()
        }
    }

    private func sendSignalToPeer(kind: String, fingerprint: String = "", payload: String = "") async {
        guard let callIdHex = activeCallIdHex,
              let peerMember = activePeerMemberHex,
              let peerDevice = activePeerDeviceHex,
              let callId = try? TinyWebHex.decode(callIdHex),
              let toMember = try? TinyWebHex.decode(peerMember),
              let toDevice = try? TinyWebHex.decode(peerDevice) else {
            Logger.calls.error("Call signal \(kind, privacy: .public) could not be sent: the call is not addressed yet")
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
            Logger.calls.info("Local candidate gathered before the call was addressed; queued (\(self.queuedLocalCandidates.count, privacy: .public) waiting)")
            return
        }
        localCandidatesSent += 1
        let type = Calls.candidateType(fromJSON: json)
        Logger.calls.info("Local candidate \(self.localCandidatesSent, privacy: .public) (\(type, privacy: .public)) sent")
        await sendSignalToPeer(kind: "candidate", payload: json)
    }

    private func flushQueuedLocalCandidates() async {
        guard !queuedLocalCandidates.isEmpty else { return }
        let queued = queuedLocalCandidates
        queuedLocalCandidates = []
        Logger.calls.info("Sending \(queued.count, privacy: .public) queued local candidate(s) now that the call is addressed")
        for json in queued { await handleLocalCandidate(json) }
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
            Logger.calls.info("ICE restart attempt \(attempt, privacy: .public) of \(CallRestartStateMachine.maxAttempts, privacy: .public): making a restart offer")
            restartOfferTask?.cancel()
            restartOfferTask = Task { [weak self] in
                guard let self, let engine = self.callEngine else { return }
                do {
                    let offer = try await engine.makeRestartOffer()
                    await self.sendSignalToPeer(kind: "restart", fingerprint: offer.fingerprint, payload: offer.sdp)
                    self.scheduleReconnectWatchdog(seconds: 8)
                } catch {
                    Logger.calls.error("ICE restart offer failed: \(error.localizedDescription, privacy: .public)")
                    self.scheduleReconnectWatchdog(seconds: 8)
                }
            }
        case .waitForRestart(let attempt):
            isReconnecting = true
            Logger.calls.info("Waiting for a restart offer (watch \(attempt, privacy: .public) of \(CallRestartStateMachine.maxAttempts, privacy: .public))")
            scheduleReconnectWatchdog(seconds: 8)
        case .recovered:
            isReconnecting = false
            reconnectTask?.cancel()
            reconnectTask = nil
            Logger.calls.info("Connection recovered; continuing the same call")
        case .giveUp:
            Logger.calls.error("Connection lost after \(CallRestartStateMachine.maxAttempts, privacy: .public) restart attempts; ending the call")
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
            devicePubkey: client.identity?.devicePubkeyHex ?? host?.meta?.devicePubkey ?? ""
        )
        Task {
            do {
                try await client.postCallStats(summary)
            } catch {
                Logger.calls.error("Call stats post failed (ignored): \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// Calls someone: from their own screen or your chat with them.
    public func startCall(partnerHex: String, media: CallMedia) async {
        // Claim synchronously: the phase stays `.idle` across the
        // permission and device lookups below, so a double-tap in
        // that window must not start a second call. The claim is
        // held for the whole setup and released on return, by
        // which point the phase itself (`outgoing` onwards) or
        // teardown (back to `.idle` after a failure) is the guard.
        guard callPhase == .idle, !isStartingOutgoingCall else { return }
        // Not during a group call, or another family's call.
        guard host?.isBusyWithACall != true else {
            errorMessage = GroupCallsModel.busyMessage
            return
        }
        isStartingOutgoingCall = true
        defer { isStartingOutgoingCall = false }
        guard signedClient != nil else {
            surface(BoxRequestError.notConnected)
            return
        }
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
        // A group call may have begun while we asked and looked.
        guard host?.isBusyWithACall != true else {
            errorMessage = GroupCallsModel.busyMessage
            return
        }
        // The lobby owns the shared audio session while joined
        // (H19), so it lets go before the call asks for audio.
        callHost?.leaveLobbyForCall()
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
        voIPPushManager?.startOutgoingCall(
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
            Logger.calls.info("Outgoing invite sent for call \(String(callIdHex.prefix(8)), privacy: .public) to \(deviceHexes.count, privacy: .public) device(s)")
            await flushQueuedLocalCandidates()
            scheduleOutgoingTimeout(callIdHex: callIdHex, partnerHex: partnerHex)
        } catch {
            Logger.calls.error("Outgoing call \(String(callIdHex.prefix(8)), privacy: .public) failed to start: \(error.localizedDescription, privacy: .public)")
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
            Logger.calls.info("Calls duplicate answer for call \(String(callIdHex.prefix(8)), privacy: .public) ignored; an answer is already in flight")
            return
        }
        answeringCallIdHex = callIdHex
        if path == .app {
            Logger.calls.info("Calls in-app answer tapped call \(String(callIdHex.prefix(8)), privacy: .public)")
        }
        Logger.calls.info("Answered call \(String(callIdHex.prefix(8)), privacy: .public) at \(Date().timeIntervalSince1970, privacy: .public); starting the engine")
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
        // Before CallKit turns the call's audio on.
        callHost?.leaveLobbyForCall()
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
        voIPPushManager?.markAnswered(callId: callIdHex, via: path)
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
            Logger.calls.info("Remote offer applied for call \(String(callIdHex.prefix(8)), privacy: .public); answering")
            let answer = try await engine.makeAnswer()
            guard !answer.sdp.isEmpty else { throw CallEngineError.noDescription }
            await sendSignalToPeer(kind: "accept", fingerprint: answer.fingerprint, payload: answer.sdp)
            Logger.calls.info("Answer sent for call \(String(callIdHex.prefix(8)), privacy: .public)")
            await flushQueuedLocalCandidates()
            for candidate in queuedCandidates { await engine.addCandidate(json: candidate) }
            queuedCandidates = []
        } catch {
            Logger.calls.error("Answering call \(String(callIdHex.prefix(8)), privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            errorMessage = "Could not answer the call. \(FriendlyError.message(for: error))"
            teardownCall(reason: "answer failed")
        }
    }

    public func declineCall() {
        Task { await declineCallInternal() }
    }

    private func declineCallInternal() async {
        guard case .incoming(let callIdHex, _, _) = callPhase else { return }
        Logger.calls.info("Calls in-app decline tapped call \(String(callIdHex.prefix(8)), privacy: .public)")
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
                Logger.calls.info("Connection state changed to \(String(describing: state), privacy: .public)")
                switch state {
                case .connected:
                    self.applyRestartAction(self.restartMachine.handleConnected())
                    self.callConnected = true
                    if let partner = self.callPhase.partnerHex, let familyId = self.houseFamilyId {
                        self.host?.missedCalls.missedCallStore.clear(familyId: familyId, memberHex: partner)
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
                // They never picked up: note in the chat with them.
                self.host?.missedCalls.markMissedCall(from: partnerHex)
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
                self.host?.missedCalls.markMissedCall(from: partnerHex)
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
        // voice note for that chat. Captured here, before the
        // per-call state below is cleared.
        if case .outgoing(let endedId, let partner, _) = callPhase, !callConnected,
           reason == "timeout" || reason == "declined" || reason == "remote ended" {
            host?.missedCalls.voiceNoteOffer = VoiceNoteOffer(callIdHex: endedId, partnerHex: partner)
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
        voIPPushManager?.endReportedCall(reason: reason)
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
        if let endedCallId {
            earlyRemoteCandidates = earlyRemoteCandidates.filter { !$0.key.hasPrefix(endedCallId) }
        }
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
            Logger.calls.info("Calls ended (\(reason, privacy: .public)) call \(String(endedCallId.prefix(8)), privacy: .public)")
            Logger.calls.info("Calls state cleared for call \(String(endedCallId.prefix(8)), privacy: .public)")
        }
    }

    private static func earlyKey(_ signal: NodeCallSignal) -> String {
        signal.call_id + "/" + signal.from_member_pubkey.lowercased()
    }

    /// For everything but an invite: it belongs to this call and comes
    /// from the person in it, and once one of their phones has answered,
    /// from that phone. Knowing the call's id is not enough, or someone
    /// else could answer in their place; and their other phone, still
    /// ringing, must not end the call that this one took.
    private func isFromPeer(_ signal: NodeCallSignal) -> Bool {
        guard activeCallIdHex == signal.call_id, let partner = callPhase.partnerHex else { return false }
        guard signal.from_member_pubkey.lowercased() == partner.lowercased(),
              acceptedPeerDeviceHex.map({ $0 == signal.from_device_pubkey.lowercased() }) ?? true
        else {
            Logger.calls.error("Call signal \(signal.kind, privacy: .public) for call \(String(signal.call_id.prefix(8)), privacy: .public) is not from the phone or person in it and was dropped")
            return false
        }
        return true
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
        if await host?.groupCalls.handleGroupCallSignal(signal) == true { return }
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
                hasActiveCall: host?.isBusyWithACall == true,
                createdAt: signal.created_at, now: now
            ) {
            case .ignoreDuplicate:
                Logger.calls.info("Duplicate invite for active call \(String(signal.call_id.prefix(8)), privacy: .public) ignored; the call keeps ringing/connecting")
                return
            case .declineBusy:
                if let callId = try? TinyWebHex.decode(signal.call_id),
                   let toMember = try? TinyWebHex.decode(signal.from_member_pubkey),
                   let toDevice = try? TinyWebHex.decode(signal.from_device_pubkey) {
                    await sendSignal(kind: "decline", callId: callId, toMember: toMember, toDevice: toDevice)
                }
                return
            case .missedStale:
                host?.missedCalls.markMissedCall(from: signal.from_member_pubkey)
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
            queuedCandidates = (earlyRemoteCandidates.removeValue(forKey: Self.earlyKey(signal)) ?? [])
                .filter { $0.fromDevice.lowercased() == signal.from_device_pubkey.lowercased() }
                .map(\.payload)
            if !queuedCandidates.isEmpty {
                Logger.calls.info("Invite for call \(String(signal.call_id.prefix(8)), privacy: .public) arrived with \(self.queuedCandidates.count, privacy: .public) remote candidate(s) already waiting; they will be applied after answering")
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
            voIPPushManager?.reportIncomingCall(
                callId: signal.call_id,
                callerName: userName(forPubkeyHex: signal.from_member_pubkey),
                hasVideo: incomingMedia == .video
            )
            Logger.calls.info("Invite matched call \(String(signal.call_id.prefix(8)), privacy: .public); ringing at \(Date().timeIntervalSince1970, privacy: .public)")
            scheduleIncomingTimeout(callIdHex: signal.call_id, partnerHex: signal.from_member_pubkey)
        case "restart":
            // A restart offer for the active call, whenever it
            // arrives: apply it and answer with "accept" as
            // usual, keeping the same call id.
            guard isFromPeer(signal), callPhase.isActive else {
                Logger.calls.error("Restart offer for call \(String(signal.call_id.prefix(8)), privacy: .public) arrived with no matching active call")
                return
            }
            guard !signal.payload.isEmpty else {
                Logger.calls.error("Restart offer for call \(String(signal.call_id.prefix(8)), privacy: .public) was empty and could not be applied")
                return
            }
            guard Calls.fingerprintMatchesSDP(signal.media_fingerprint, sdp: signal.payload) else {
                Logger.calls.error("Restart offer for call \(String(signal.call_id.prefix(8)), privacy: .public) failed fingerprint verification and was dropped")
                return
            }
            guard let engine = callEngine else {
                Logger.calls.error("Restart offer for call \(String(signal.call_id.prefix(8)), privacy: .public) arrived with no peer connection and was dropped")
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
                Logger.calls.info("Restart answer sent for call \(String(signal.call_id.prefix(8)), privacy: .public)")
                scheduleReconnectWatchdog(seconds: 8)
            } catch {
                Logger.calls.error("Restart offer for call \(String(signal.call_id.prefix(8)), privacy: .public) failed to apply: \(error.localizedDescription, privacy: .public)")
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
            guard isFromPeer(signal), isOutgoingAnswer || isRestartAnswer else {
                Logger.calls.error("Remote answer for call \(String(signal.call_id.prefix(8)), privacy: .public) arrived but no outgoing call is waiting for it")
                return
            }
            guard !signal.payload.isEmpty else {
                Logger.calls.error("Remote answer for call \(String(signal.call_id.prefix(8)), privacy: .public) was empty and could not be applied")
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
                Logger.calls.info("Remote answer applied for call \(String(signal.call_id.prefix(8)), privacy: .public)")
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
                Logger.calls.error("Remote answer for call \(String(signal.call_id.prefix(8)), privacy: .public) failed to apply: \(error.localizedDescription, privacy: .public)")
                errorMessage = "Could not connect the call. \(FriendlyError.message(for: error))"
                teardownCall(reason: "connect failed")
            }
        case "decline":
            guard isFromPeer(signal) else { return }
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
                    Logger.calls.info("One device declined call \(String(signal.call_id.prefix(8)), privacy: .public); other invited device(s) still ringing")
                    return
                }
            }
            if case .outgoing = callPhase {
                // They declined: note in the chat with them.
                if let partner = callPhase.partnerHex { host?.missedCalls.markMissedCall(from: partner) }
                teardownCall(reason: "declined")
            } else if callPhase.isActive {
                teardownCall(reason: "declined")
            }
        case "end":
            guard isFromPeer(signal) else { return }
            let wasRingingIncoming: Bool
            if case .incoming = callPhase { wasRingingIncoming = true } else { wasRingingIncoming = false }
            let partner = callPhase.partnerHex
            if wasRingingIncoming, !callConnected, let partner {
                host?.missedCalls.markMissedCall(from: partner)
            }
            if case .outgoing = callPhase, !callConnected, let partner {
                host?.missedCalls.markMissedCall(from: partner)
            }
            teardownCall(reason: "remote ended")
        case "candidate":
            guard !signal.payload.isEmpty else {
                Logger.calls.error("Remote candidate for call \(String(signal.call_id.prefix(8)), privacy: .public) was empty and was dropped")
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
                var entries = earlyRemoteCandidates[Self.earlyKey(signal), default: []]
                entries.append((
                    payload: signal.payload,
                    fromDevice: signal.from_device_pubkey,
                    createdAt: signal.created_at))
                if entries.count > Self.maxEarlyCandidatesPerCall {
                    entries.removeFirst(entries.count - Self.maxEarlyCandidatesPerCall)
                }
                earlyRemoteCandidates[Self.earlyKey(signal)] = entries
                Logger.calls.info("Remote candidate \(receivedCount, privacy: .public) (\(candidateType, privacy: .public)) arrived before its invite; queued")
                return
            }
            guard callPhase.isActive else {
                Logger.calls.error("Remote candidate \(receivedCount, privacy: .public) (\(candidateType, privacy: .public)) arrived for an idle call and was dropped")
                return
            }
            guard isFromPeer(signal) else { return }
            // Device scoping: once an accept pinned the peer
            // device (or, for an incoming call, the invite did),
            // candidates from any other device are dropped. An
            // outgoing call with no accept yet has no pin, so
            // candidates from any phone of theirs are accepted.
            let isOutgoingRinging: Bool = {
                if case .outgoing = callPhase { return true }
                return false
            }()
            let pinnedDevice = acceptedPeerDeviceHex
                ?? (isOutgoingRinging ? nil : activePeerDeviceHex?.lowercased())
            if let pinnedDevice,
               signal.from_device_pubkey.lowercased() != pinnedDevice {
                Logger.calls.error("Remote candidate \(receivedCount, privacy: .public) from a non-accepting device dropped for call \(String(signal.call_id.prefix(8)), privacy: .public)")
                return
            }
            Logger.calls.info("Remote candidate \(receivedCount, privacy: .public) (\(candidateType, privacy: .public)) received")
            if case .incoming = callPhase {
                // No peer connection yet (it is made when we
                // answer); queue and apply after answering.
                queuedCandidates.append(signal.payload)
                Logger.calls.info("Remote candidate \(receivedCount, privacy: .public) queued until the call is answered (\(self.queuedCandidates.count, privacy: .public) waiting)")
            } else if let engine = callEngine {
                await engine.addCandidate(json: signal.payload)
            } else {
                queuedCandidates.append(signal.payload)
                Logger.calls.info("Remote candidate \(receivedCount, privacy: .public) queued until the peer connection exists (\(self.queuedCandidates.count, privacy: .public) waiting)")
            }
        default:
            break
        }
    }

    // MARK: Leaving the family

    /// This family is leaving the screen: the other side is told
    /// while its connection is still there.
    func tellPeerItEnded() async {
        if callPhase.isActive { await sendSignalToPeer(kind: "end") }
    }

    /// The family left; nothing more is sent.
    func familyLeft() {
        if callPhase.isActive || activeCallIdHex != nil {
            teardownCall(reason: "family left")
        }
    }

    /// The end signal of this call, when it is addressed.
    func leaveEnds(client: TinyWebClient, identity: TinyWebIdentity) -> [CallLeaveEnd] {
        guard callPhase.isActive,
              let activeCallIdHex, let activePeerMemberHex, let activePeerDeviceHex,
              let callId = try? TinyWebHex.decode(activeCallIdHex),
              let toMember = try? TinyWebHex.decode(activePeerMemberHex),
              let toDevice = try? TinyWebHex.decode(activePeerDeviceHex) else { return [] }
        return [CallLeaveEnd(
            client: client, identity: identity, callId: callId,
            toMember: toMember, toDevice: toDevice)]
    }
}

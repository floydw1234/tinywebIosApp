import AVFoundation
import Foundation
import os
import WebRTC

/// Audio-session values chosen for one call, kept pure so the
/// choice is testable without a live session.
public struct CallAudioSessionConfig: Equatable {
    public let category: AVAudioSession.Category
    public let mode: AVAudioSession.Mode
    public let options: AVAudioSession.CategoryOptions

    public static func forCall(video: Bool) -> CallAudioSessionConfig {
        CallAudioSessionConfig(
            category: .playAndRecord,
            mode: video ? .videoChat : .voiceChat,
            options: video ? [.allowBluetooth, .defaultToSpeaker] : [.allowBluetooth]
        )
    }

    /// Lobby variant: voice chat that defaults to the speaker
    /// (the phone sits on the table mid-game) while still
    /// allowing Bluetooth. Kept separate from `forCall` so
    /// the 1:1 voice-call handset default is unchanged.
    public static func forLobby() -> CallAudioSessionConfig {
        CallAudioSessionConfig(
            category: .playAndRecord,
            mode: .voiceChat,
            options: [.allowBluetooth, .defaultToSpeaker]
        )
    }

    /// WebRTC's own defaults with our category/mode/options on top.
    var rtcConfiguration: RTCAudioSessionConfiguration {
        let configuration = RTCAudioSessionConfiguration.webRTC()
        configuration.category = category.rawValue
        configuration.mode = mode.rawValue
        configuration.categoryOptions = options
        return configuration
    }
}

/// Mute state for the local audio track: unmuted at call start,
/// and the track is enabled exactly when not muted.
public struct CallMuteState: Equatable {
    public private(set) var isMuted = false
    public var trackEnabled: Bool { !isMuted }
    public init() {}
    public mutating func toggle() { isMuted.toggle() }
    public mutating func setMuted(_ muted: Bool) { isMuted = muted }
}

/// Ordering-proof audio enablement: CallKit owns activation,
/// RTCAudioSession owns configuration, and the app never
/// activates the session itself. The audio unit may be enabled
/// only once the session is configured AND CallKit's
/// didActivate has arrived (before or after the engine
/// starts); every ordering converges on enabled, and no
/// ordering enables without CallKit.
public struct CallAudioGate: Equatable {
    public private(set) var isConfigured = false
    public private(set) var isCallKitActive = false
    public private(set) var isEnabled = false

    public init() {}

    /// Enablement is owed once configured, CallKit-active, and
    /// not yet enabled.
    public var shouldEnableAudioUnit: Bool {
        isConfigured && isCallKitActive && !isEnabled
    }

    public mutating func sessionConfigured() { isConfigured = true }
    public mutating func callKitActivated() { isCallKitActive = true }
    public mutating func callKitDeactivated() {
        isCallKitActive = false
        isEnabled = false
    }
    public mutating func markEnabled() { isEnabled = true }
    public mutating func callEnded() {
        isConfigured = false
        isEnabled = false
    }
}

/// One audio owner per call (H17). `RTCAudioSession` is a
/// singleton shared by every pair engine in a group call, so
/// exactly one live engine — the first registered — may
/// configure it, enable/disable its audio unit, or receive
/// CallKit activation. When the owner goes away the next live
/// engine is promoted; the shared unit is disabled only when
/// the last engine unregisters. Pure and testable; `CallEngine`
/// supplies ids and performs the promoted owner's reconfigure.
public struct CallAudioOwnership: Equatable {
    public private(set) var liveIds: [String] = []

    public init() {}

    /// The owning engine's id: the first live registrant.
    public var ownerId: String? { liveIds.first }
    public var isEmpty: Bool { liveIds.isEmpty }

    public func isOwner(_ id: String) -> Bool { ownerId == id }

    /// Registers one engine; returns true when it is (now) the owner.
    @discardableResult
    public mutating func register(_ id: String) -> Bool {
        if !liveIds.contains(id) { liveIds.append(id) }
        return isOwner(id)
    }

    /// Removes one engine. `isLast` is true when no engine
    /// remains (only then may the shared unit be disabled);
    /// `promotedId` names the new owner when the old one left.
    @discardableResult
    public mutating func unregister(_ id: String)
        -> (wasOwner: Bool, isLast: Bool, promotedId: String?)
    {
        let wasOwner = isOwner(id)
        liveIds.removeAll { $0 == id }
        return (wasOwner, liveIds.isEmpty, wasOwner ? ownerId : nil)
    }
}

/// One shared local video source + camera capturer for a whole
/// call (H18). The phone has one physical camera, so a group
/// call must not start a capturer per pair: this object owns
/// the single `RTCVideoSource`/`RTCCameraVideoCapturer`, each
/// pair engine creates its own `RTCVideoTrack` from that one
/// source for its own peer connection, and the self-preview
/// uses the stable `previewTrack` from the same source.
/// Leased by reference count: the capturer starts on the first
/// acquire and stops when the last pair releases.
public final class SharedLocalVideo {
    private let factory = RTCPeerConnectionFactory(
        encoderFactory: RTCDefaultVideoEncoderFactory(),
        decoderFactory: RTCDefaultVideoDecoderFactory()
    )
    private var source: RTCVideoSource?
    private var capturer: RTCCameraVideoCapturer?
    public private(set) var previewTrack: RTCVideoTrack?
    public private(set) var usingFrontCamera = true
    private var leases = 0
    public var isLeased: Bool { leases > 0 }

    public init() { RTCInitializeSSL() }

    /// Acquires the shared source, starting the one camera
    /// capture on the first lease.
    public func acquireSource() -> RTCVideoSource? {
        leases += 1
        if source == nil {
            source = factory.videoSource()
            if let source {
                previewTrack = factory.videoTrack(with: source, trackId: "video0")
                capturer = RTCCameraVideoCapturer(delegate: source)
                startCapture()
            }
        }
        return source
    }

    /// One video track for one peer connection, from the shared source.
    public func makeTrack(using factory: RTCPeerConnectionFactory) -> RTCVideoTrack? {
        guard let source else { return nil }
        return factory.videoTrack(with: source, trackId: "video0")
    }

    /// Releases one lease; the last release stops the camera.
    public func release() {
        leases = max(0, leases - 1)
        guard leases == 0 else { return }
        capturer?.stopCapture()
        capturer = nil
        source = nil
        previewTrack = nil
    }

    public func setCapturerEnabled(_ enabled: Bool) {
        if enabled { startCapture() } else { capturer?.stopCapture() }
    }

    public func flipCamera() {
        usingFrontCamera.toggle()
        capturer?.stopCapture()
        startCapture()
    }

    private func startCapture() {
        guard let capturer else { return }
        let devices = RTCCameraVideoCapturer.captureDevices()
        let position: AVCaptureDevice.Position = usingFrontCamera ? .front : .back
        guard let device = devices.first(where: { $0.position == position }) ?? devices.first else {
            CallEngine.log.error("Shared camera capture failed: no camera device available")
            return
        }
        let formats = RTCCameraVideoCapturer.supportedFormats(for: device)
        let format = formats.min(by: { abs($0.formatDescription.dimensions.width - 640) < abs($1.formatDescription.dimensions.width - 640) }) ?? formats.first
        guard let format else {
            CallEngine.log.error("Shared camera capture failed: no supported format")
            return
        }
        capturer.startCapture(with: device, format: format, fps: 30) { error in
            if let error {
                CallEngine.log.error("Shared camera capture failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }
}

/// Connection progress of the peer connection, surfaced plainly.
public enum CallConnectionState: Equatable {
    case connecting
    case connected
    case disconnected
    case failed
    case closed
}

/// Thin RTCPeerConnection wrapper: one peer connection, direct
/// phone-to-phone (no TURN; an empty ICE server list means host/
/// srflx candidates only and ICE failure fails the call honestly).
/// DTLS-SRTP is WebRTC's only media mode; the local DTLS
/// fingerprint is read from the local SDP and bound into the
/// signed invite/accept by the caller.
public final class CallEngine: NSObject {
    public static let log = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "TinyWeb", category: "Calls")

    public var onLocalCandidate: ((String) -> Void)?
    public var onConnectionState: ((CallConnectionState) -> Void)?
    public var onRemoteVideoTrack: ((RTCVideoTrack?) -> Void)?

    /// Remote candidates that arrived before the remote
    /// description was set; applied right after it is.
    private var pendingRemoteCandidates: [(candidate: RTCIceCandidate, count: Int, type: String)] = []
    private var localCandidateCount = 0
    private var remoteCandidateCount = 0

    private let factory: RTCPeerConnectionFactory
    private var peerConnection: RTCPeerConnection?
    private var audioSource: RTCAudioSource?
    private var localAudioTrack: RTCAudioTrack?
    private var videoSource: RTCVideoSource?
    private var localVideoTrack: RTCVideoTrack?
    private var capturer: RTCCameraVideoCapturer?
    /// Shared camera source when in a group call (H18); nil for
    /// a 1:1 call, which owns its own capturer as before.
    private var sharedVideo: SharedLocalVideo?
    private(set) public var remoteVideoTrack: RTCVideoTrack?
    public private(set) var remoteAudioTrack: RTCAudioTrack?
    private(set) public var usingFrontCamera = true
    public private(set) var wantsVideo = false
    private var muteState = CallMuteState()
    public var isMuted: Bool { muteState.isMuted }
    public private(set) var isSpeakerOn = false

    /// CallKit activated the session before/without an engine
    /// being ready; `prepare` seeds its gate from this instead
    /// of losing the activation.
    private static var callKitAudioActive = false
    /// Shared audio ownership for this call (H17): the first
    /// live engine owns the singleton `RTCAudioSession`; pair
    /// engines after it never configure, enable, or disable it.
    private static var audioOwnership = CallAudioOwnership()
    private static var liveEnginesById: [String: WeakCallEngine] = [:]
    private let audioId = UUID().uuidString
    private var audioRegistered = false
    /// True when this engine is the call's one audio owner.
    public var isAudioOwner: Bool { Self.audioOwnership.isOwner(audioId) }
    private var audioGate = CallAudioGate()

    private final class WeakCallEngine {
        weak var engine: CallEngine?
        init(_ engine: CallEngine) { self.engine = engine }
    }

    /// True while any call engine (1:1 or group pair) is live.
    /// The voice lobby checks this before claiming the shared
    /// audio session, so lobby and call can never own it at once.
    public static var hasLiveAudioEngines: Bool { !audioOwnership.isEmpty }

    /// The call's current audio-owning engine, if any.
    private static var audioOwnerEngine: CallEngine? {
        guard let ownerId = audioOwnership.ownerId else { return nil }
        return liveEnginesById[ownerId]?.engine
    }

    public var localVideoTrackForPreview: RTCVideoTrack? { localVideoTrack }

    public override init() {
        RTCInitializeSSL()
        factory = RTCPeerConnectionFactory(
            encoderFactory: RTCDefaultVideoEncoderFactory(),
            decoderFactory: RTCDefaultVideoDecoderFactory()
        )
        super.init()
    }

    // MARK: Media + peer connection

    public func prepare(wantsVideo: Bool) {
        prepare(wantsVideo: wantsVideo, iceServers: CallIceConfiguration.servers(relay: []))
    }

    public func prepare(wantsVideo: Bool, iceServers: [IceServerConfig]) {
        prepare(wantsVideo: wantsVideo, iceServers: iceServers, sharedVideo: nil)
    }

    /// Group-call prepare: video comes from the call's one
    /// shared camera source instead of a per-pair capturer.
    public func prepare(
        wantsVideo: Bool, iceServers: [IceServerConfig], sharedVideo: SharedLocalVideo?
    ) {
        close()
        self.sharedVideo = sharedVideo
        audioGate = CallAudioGate()
        if Self.callKitAudioActive { audioGate.callKitActivated() }
        self.wantsVideo = wantsVideo
        muteState = CallMuteState()
        isSpeakerOn = wantsVideo
        // Prune engines that went away without closing, so a
        // dead id can never keep ownership from a live engine.
        Self.liveEnginesById = Self.liveEnginesById.filter { $0.value.engine != nil }
        for id in Self.audioOwnership.liveIds where Self.liveEnginesById[id] == nil {
            Self.audioOwnership.unregister(id)
        }
        Self.liveEnginesById[audioId] = WeakCallEngine(self)
        Self.audioOwnership.register(audioId)
        audioRegistered = true
        Self.log.info("Engine started at \(Date().timeIntervalSince1970, privacy: .public) (video=\(wantsVideo, privacy: .public), CallKit audio already active=\(Self.callKitAudioActive, privacy: .public), audio owner=\(self.isAudioOwner, privacy: .public))")
        let config = RTCConfiguration()
        config.iceServers = iceServers.map { server in
            RTCIceServer(urlStrings: server.urls, username: server.username, credential: server.credential)
        }
        Self.log.info("Peer connection built with \(iceServers.count, privacy: .public) ICE server(s); relay servers included: \(CallIceConfiguration.relayCount(in: iceServers), privacy: .public)")
        config.sdpSemantics = .unifiedPlan
        config.continualGatheringPolicy = .gatherContinually
        let constraints = RTCMediaConstraints(
            mandatoryConstraints: nil,
            optionalConstraints: ["DtlsSrtpKeyAgreement": "true"]
        )
        peerConnection = factory.peerConnection(with: config, constraints: constraints, delegate: self)

        audioSource = factory.audioSource(with: RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil))
        if let audioSource {
            localAudioTrack = factory.audioTrack(with: audioSource, trackId: "audio0")
            if let localAudioTrack {
                localAudioTrack.isEnabled = muteState.trackEnabled
                peerConnection?.add(localAudioTrack, streamIds: ["stream0"])
                Self.log.info("Local audio track created, enabled=\(localAudioTrack.isEnabled, privacy: .public)")
            } else {
                Self.log.error("Local audio track could not be created; this call will have no outgoing audio")
            }
        } else {
            Self.log.error("Local audio source could not be created; this call will have no outgoing audio")
        }
        if wantsVideo {
            if let sharedVideo {
                // One camera for the whole group call: fan the
                // shared source out as this pair's own track.
                _ = sharedVideo.acquireSource()
                localVideoTrack = sharedVideo.makeTrack(using: factory)
                if let localVideoTrack {
                    peerConnection?.add(localVideoTrack, streamIds: ["stream0"])
                } else {
                    Self.log.error("Shared local video track could not be created; this pair will have no outgoing video")
                }
            } else {
                videoSource = factory.videoSource()
                if let videoSource {
                    localVideoTrack = factory.videoTrack(with: videoSource, trackId: "video0")
                    if let localVideoTrack { peerConnection?.add(localVideoTrack, streamIds: ["stream0"]) }
                    capturer = RTCCameraVideoCapturer(delegate: videoSource)
                    startCapture()
                }
            }
        }
        // Only the call's audio owner configures the shared
        // session; other pair engines leave the singleton alone.
        if isAudioOwner {
            configureAudioSession(video: wantsVideo)
        } else {
            Self.log.info("Audio session left to the call's audio owner; this pair engine does not configure it")
        }
    }

    /// This engine just became the call's audio owner (the old
    /// owner closed while pairs remain): take over the shared
    /// session — configure it and apply the gate, seeding from
    /// any CallKit activation that already arrived.
    private func becomeAudioOwner() {
        if Self.callKitAudioActive { audioGate.callKitActivated() }
        configureAudioSession(video: wantsVideo)
    }

    /// Configures WebRTC's audio session for this call.
    /// Manual audio is on: enablement goes through the gate, so
    /// a CallKit didActivate that already arrived is honored
    /// (without reconfiguring the live session away) and one
    /// that arrives later enables then. Every call — outgoing,
    /// in-app answer, system-UI answer — is placed through
    /// CallKit, so didActivate always arrives; the app itself
    /// never activates the session.
    private func configureAudioSession(video: Bool) {
        if LobbyAudioEngine.sessionClaimed {
            Self.log.error("Audio session is claimed by the voice lobby; a call must not configure it until the lobby leaves")
        }
        let config = CallAudioSessionConfig.forCall(video: video)
        let rtcSession = RTCAudioSession.sharedInstance()
        rtcSession.useManualAudio = true
        rtcSession.lockForConfiguration()
        do {
            try rtcSession.setConfiguration(
                config.rtcConfiguration, active: audioGate.isCallKitActive)
            Self.log.info("Audio session configured for call: category=\(config.category.rawValue, privacy: .public) mode=\(config.mode.rawValue, privacy: .public)")
        } catch {
            Self.log.error("Audio session configuration failed: \(error.localizedDescription, privacy: .public)")
        }
        rtcSession.unlockForConfiguration()
        audioGate.sessionConfigured()
        refreshAudioEnablement(reason: "call start")
    }

    /// Applies the gate's current decision to WebRTC. Safe to
    /// call again (didActivate, peer connected): each call
    /// re-asserts the CallKit activation, so no ordering of
    /// didActivate vs prepare can strand the unit. Without a
    /// CallKit activation the unit stays off — the app never
    /// activates the session itself.
    private func refreshAudioEnablement(reason: String) {
        guard isAudioOwner else {
            Self.log.info("Audio enablement left to the call's audio owner (\(reason, privacy: .public))")
            return
        }
        let rtcSession = RTCAudioSession.sharedInstance()
        rtcSession.useManualAudio = true
        guard audioGate.isConfigured else {
            Self.log.info("Audio enablement deferred (\(reason, privacy: .public)): session not configured yet; \(Self.audioStateSummary(rtcSession), privacy: .public)")
            return
        }
        guard audioGate.isCallKitActive else {
            Self.log.info("Audio enablement deferred (\(reason, privacy: .public)): waiting for CallKit didActivate; \(Self.audioStateSummary(rtcSession), privacy: .public)")
            return
        }
        rtcSession.audioSessionDidActivate(rtcSession.session)
        rtcSession.isAudioEnabled = true
        audioGate.markEnabled()
        Self.log.info("Audio unit enabled via CallKit (\(reason, privacy: .public)) at \(Date().timeIntervalSince1970, privacy: .public); \(Self.audioStateSummary(rtcSession), privacy: .public) local track enabled=\(self.localAudioTrack?.isEnabled ?? false, privacy: .public)")
        applySpeakerOverride()
    }

    /// One-line RTCAudioSession state for the Calls log: the
    /// values the next field test reads to prove audio state.
    public static func audioStateSummary(_ rtcSession: RTCAudioSession) -> String {
        "RTCAudioSession isAudioEnabled=\(rtcSession.isAudioEnabled) useManualAudio=\(rtcSession.useManualAudio) category=\(rtcSession.category) mode=\(rtcSession.mode)"
    }

    private func callKitAudioActivated() {
        audioGate.callKitActivated()
        refreshAudioEnablement(reason: "CallKit didActivate")
    }

    private func callKitAudioDeactivated() {
        audioGate.callKitDeactivated()
    }

    private func applySpeakerOverride() {
        guard isAudioOwner else { return }
        let rtcSession = RTCAudioSession.sharedInstance()
        rtcSession.lockForConfiguration()
        do {
            try rtcSession.overrideOutputAudioPort(isSpeakerOn ? .speaker : .none)
        } catch {
            Self.log.error("Speaker override failed (speaker=\(self.isSpeakerOn, privacy: .public)): \(error.localizedDescription, privacy: .public)")
        }
        rtcSession.unlockForConfiguration()
    }

    // MARK: CallKit audio activation

    /// CallKit activated the audio session: hand it to WebRTC
    /// and enable the audio unit, or no audio flows either way.
    public static func handleCallKitAudioActivated(_ session: AVAudioSession) {
        callKitAudioActive = true
        log.info("CallKit didActivate audio session (category=\(session.category.rawValue, privacy: .public) mode=\(session.mode.rawValue, privacy: .public)) at \(Date().timeIntervalSince1970, privacy: .public)")
        if let audioOwnerEngine {
            // Engine already running: its gate forwards the
            // activation to RTCAudioSession and enables.
            log.info("audioSessionDidActivate forwarded to RTCAudioSession via the call's audio owner")
            audioOwnerEngine.callKitAudioActivated()
        } else {
            // No engine yet: forward now and remember it;
            // prepare seeds its gate from callKitAudioActive
            // and enables the unit there.
            let rtcSession = RTCAudioSession.sharedInstance()
            rtcSession.useManualAudio = true
            rtcSession.audioSessionDidActivate(session)
            log.info("audioSessionDidActivate forwarded to RTCAudioSession (no engine yet, remembered); \(audioStateSummary(rtcSession), privacy: .public)")
            log.info("CallKit audio activation remembered until the engine starts")
        }
    }

    /// CallKit deactivated the audio session: tell WebRTC and
    /// stop the audio unit.
    public static func handleCallKitAudioDeactivated(_ session: AVAudioSession) {
        callKitAudioActive = false
        audioOwnerEngine?.callKitAudioDeactivated()
        let rtcSession = RTCAudioSession.sharedInstance()
        rtcSession.audioSessionDidDeactivate(session)
        rtcSession.isAudioEnabled = false
        log.info("CallKit didDeactivate audio session; audioSessionDidDeactivate forwarded to RTCAudioSession, audio unit disabled")
    }

    private func startCapture() {
        guard let capturer else { return }
        let devices = RTCCameraVideoCapturer.captureDevices()
        let position: AVCaptureDevice.Position = usingFrontCamera ? .front : .back
        guard let device = devices.first(where: { $0.position == position }) ?? devices.first else { return }
        let formats = RTCCameraVideoCapturer.supportedFormats(for: device)
        let format = formats.min(by: { abs($0.formatDescription.dimensions.width - 640) < abs($1.formatDescription.dimensions.width - 640) }) ?? formats.first
        guard let format else { return }
        capturer.startCapture(with: device, format: format, fps: 30)
    }

    // MARK: Signaling steps

    public func makeOffer() async throws -> (sdp: String, fingerprint: String) {
        try await createOffer(iceRestart: false)
    }

    /// Fresh offer with ICE restart, for the reconnect path.
    public func makeRestartOffer() async throws -> (sdp: String, fingerprint: String) {
        try await createOffer(iceRestart: true)
    }

    private func createOffer(iceRestart: Bool) async throws -> (sdp: String, fingerprint: String) {
        guard let pc = peerConnection else { throw CallEngineError.noPeerConnection }
        let constraints = iceRestart
            ? RTCMediaConstraints(mandatoryConstraints: ["IceRestart": "true"], optionalConstraints: nil)
            : RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        let raw: RTCSessionDescription = try await withCheckedThrowingContinuation { cont in
            pc.offer(for: constraints) { sdp, error in
                if let sdp { cont.resume(returning: sdp) }
                else { cont.resume(throwing: error ?? CallEngineError.noDescription) }
            }
        }
        let protectedSDP = Calls.applyingOpusAudioProtection(toSDP: raw.sdp)
        let offer = protectedSDP == raw.sdp ? raw : RTCSessionDescription(type: raw.type, sdp: protectedSDP)
        try await setLocal(offer)
        return (offer.sdp, Calls.fingerprintValue(fromSDP: offer.sdp) ?? "")
    }

    public func setRemoteOffer(_ sdp: String) async throws {
        guard let pc = peerConnection else { throw CallEngineError.noPeerConnection }
        let remote = RTCSessionDescription(type: .offer, sdp: sdp)
        do {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                pc.setRemoteDescription(remote) { error in
                    if let error { cont.resume(throwing: error) } else { cont.resume() }
                }
            }
            Self.log.info("Remote offer applied")
            await flushPendingRemoteCandidates()
        } catch {
            Self.log.error("Remote offer failed to apply: \(error.localizedDescription, privacy: .public)")
            throw error
        }
    }

    public func makeAnswer() async throws -> (sdp: String, fingerprint: String) {
        guard let pc = peerConnection else { throw CallEngineError.noPeerConnection }
        let raw: RTCSessionDescription = try await withCheckedThrowingContinuation { cont in
            pc.answer(for: RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)) { sdp, error in
                if let sdp { cont.resume(returning: sdp) }
                else { cont.resume(throwing: error ?? CallEngineError.noDescription) }
            }
        }
        let protectedSDP = Calls.applyingOpusAudioProtection(toSDP: raw.sdp)
        let answer = protectedSDP == raw.sdp ? raw : RTCSessionDescription(type: raw.type, sdp: protectedSDP)
        try await setLocal(answer)
        return (answer.sdp, Calls.fingerprintValue(fromSDP: answer.sdp) ?? "")
    }

    /// One sampled snapshot of the live connection, or nil
    /// when no usable statistics are available yet.
    public func getStatsSnapshot() async -> CallStatsSnapshot? {
        guard let pc = peerConnection else { return nil }
        let report: RTCStatisticsReport = await withCheckedContinuation { cont in
            pc.statistics { report in cont.resume(returning: report) }
        }
        let entries: [CallStatsSnapshot.Entry] = report.statistics.values.map { stat in
            var values: [String: String] = [:]
            for (key, value) in stat.values {
                if let number = value as? NSNumber {
                    values[key] = number.stringValue
                } else {
                    values[key] = String(describing: value)
                }
            }
            return CallStatsSnapshot.Entry(id: stat.id, type: stat.type, values: values)
        }
        return CallStatsSnapshot.from(entries: entries)
    }

    public func setRemoteAnswer(_ sdp: String) async throws {
        guard let pc = peerConnection else { throw CallEngineError.noPeerConnection }
        let remote = RTCSessionDescription(type: .answer, sdp: sdp)
        do {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                pc.setRemoteDescription(remote) { error in
                    if let error { cont.resume(throwing: error) } else { cont.resume() }
                }
            }
            Self.log.info("Remote answer applied")
            await flushPendingRemoteCandidates()
        } catch {
            Self.log.error("Remote answer failed to apply: \(error.localizedDescription, privacy: .public)")
            throw error
        }
    }

    private func setLocal(_ description: RTCSessionDescription) async throws {
        guard let pc = peerConnection else { throw CallEngineError.noPeerConnection }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            pc.setLocalDescription(description) { error in
                if let error { cont.resume(throwing: error) } else { cont.resume() }
            }
        }
    }

    public func addCandidate(json: String) async {
        guard let parsed = Calls.parseCandidateJSON(json) else {
            Self.log.error("Remote candidate could not be read and was dropped")
            return
        }
        guard let pc = peerConnection else {
            Self.log.error("Remote candidate arrived with no peer connection and was dropped")
            return
        }
        let candidate = RTCIceCandidate(sdp: parsed.candidate, sdpMLineIndex: parsed.sdpMLineIndex, sdpMid: parsed.sdpMid)
        remoteCandidateCount += 1
        let count = remoteCandidateCount
        let type = Calls.candidateType(fromCandidate: parsed.candidate)
        if pc.remoteDescription == nil {
            pendingRemoteCandidates.append((candidate, count, type))
            Self.log.info("Remote candidate \(count, privacy: .public) (\(type, privacy: .public)) arrived before the remote description; queued (\(self.pendingRemoteCandidates.count, privacy: .public) waiting)")
            return
        }
        await applyRemoteCandidate(candidate, count: count, type: type)
    }

    private func applyRemoteCandidate(_ candidate: RTCIceCandidate, count: Int, type: String) async {
        guard let pc = peerConnection else {
            Self.log.error("Remote candidate \(count, privacy: .public) could not be applied: no peer connection")
            return
        }
        let failure: Error? = await withCheckedContinuation { (cont: CheckedContinuation<Error?, Never>) in
            pc.add(candidate) { error in cont.resume(returning: error) }
        }
        if let failure {
            Self.log.error("Remote candidate \(count, privacy: .public) (\(type, privacy: .public)) failed to apply: \(failure.localizedDescription, privacy: .public)")
        } else {
            Self.log.info("Remote candidate \(count, privacy: .public) (\(type, privacy: .public)) applied")
        }
    }

    private func flushPendingRemoteCandidates() async {
        guard !pendingRemoteCandidates.isEmpty else { return }
        let queued = pendingRemoteCandidates
        pendingRemoteCandidates = []
        Self.log.info("Applying \(queued.count, privacy: .public) queued remote candidate(s) now that the remote description is set")
        for item in queued {
            await applyRemoteCandidate(item.candidate, count: item.count, type: item.type)
        }
    }

    /// My DTLS fingerprint value (hex only) from the current
    /// local description.
    public var localFingerprint: String? {
        peerConnection?.localDescription.flatMap { Calls.fingerprintValue(fromSDP: $0.sdp) }
    }

    /// The remote side's DTLS fingerprint value (hex only) from
    /// their SDP, when set.
    public var remoteFingerprint: String? {
        peerConnection?.remoteDescription.flatMap { Calls.fingerprintValue(fromSDP: $0.sdp) }
    }

    // MARK: In-call controls

    public func setMuted(_ muted: Bool) {
        muteState.setMuted(muted)
        localAudioTrack?.isEnabled = muteState.trackEnabled
        Self.log.info("Local audio track muted=\(muted, privacy: .public) enabled=\(self.muteState.trackEnabled, privacy: .public)")
    }

    public func setCameraEnabled(_ enabled: Bool) {
        localVideoTrack?.isEnabled = enabled
        if let sharedVideo {
            sharedVideo.setCapturerEnabled(enabled)
        } else if enabled { startCapture() } else { capturer?.stopCapture() }
    }

    public func flipCamera() {
        if let sharedVideo {
            sharedVideo.flipCamera()
            return
        }
        usingFrontCamera.toggle()
        capturer?.stopCapture()
        startCapture()
    }

    public func setSpeaker(_ on: Bool) {
        isSpeakerOn = on
        applySpeakerOverride()
        Self.log.info("Speaker \(on ? "on" : "off", privacy: .public); output override applied")
    }

    public func close() {
        capturer?.stopCapture()
        capturer = nil
        // Release this pair's lease on the shared camera; the
        // capturer stops only when the last pair closes.
        sharedVideo?.release()
        sharedVideo = nil
        peerConnection?.close()
        peerConnection = nil
        pendingRemoteCandidates = []
        localCandidateCount = 0
        remoteCandidateCount = 0
        remoteVideoTrack = nil
        remoteAudioTrack = nil
        localVideoTrack = nil
        videoSource = nil
        localAudioTrack = nil
        audioSource = nil
        muteState = CallMuteState()
        isSpeakerOn = false
        audioGate.callEnded()
        // Shared-audio teardown (H17): only the owner closing as
        // the LAST live engine may disable the shared unit. A
        // non-owner's close touches nothing; an owner closing
        // with pairs remaining hands ownership to the next live
        // engine, which reconfigures and re-enables instead.
        // CallKit owns activation, so its didDeactivate does the
        // final session deactivation; the app never deactivates.
        guard audioRegistered else { return }
        audioRegistered = false
        let outcome = Self.audioOwnership.unregister(audioId)
        Self.liveEnginesById.removeValue(forKey: audioId)
        if outcome.isLast {
            let rtcSession = RTCAudioSession.sharedInstance()
            rtcSession.isAudioEnabled = false
            Self.log.info("Audio unit disabled at last engine close; CallKit deactivates the session")
        } else if let promotedId = outcome.promotedId,
                  let promoted = Self.liveEnginesById[promotedId]?.engine {
            Self.log.info("Audio ownership passed to the next live pair engine; shared unit stays enabled")
            promoted.becomeAudioOwner()
        } else if outcome.wasOwner {
            Self.log.info("Audio owner closed with pairs remaining; shared unit stays enabled")
        }
    }
}

public enum CallEngineError: Error {
    case noPeerConnection
    case noDescription
}

// MARK: - RTCPeerConnectionDelegate

extension CallEngine: RTCPeerConnectionDelegate {
    public func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {
        Self.log.info("Signaling state changed to \(String(describing: stateChanged), privacy: .public)")
    }

    public func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCPeerConnectionState) {
        Self.log.info("Peer connection state changed to \(String(describing: newState), privacy: .public)")
        if newState == .connected {
            // Final safety net: whatever order activation and
            // negotiation took, a connected call has live audio.
            refreshAudioEnablement(reason: "peer connected")
        }
    }

    public func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {
        if let track = stream.audioTracks.first {
            remoteAudioTrack = track
            track.isEnabled = true
            Self.log.info("First remote audio track state: enabled=\(track.isEnabled, privacy: .public) at \(Date().timeIntervalSince1970, privacy: .public)")
        }
        if let track = stream.videoTracks.first {
            remoteVideoTrack = track
            onRemoteVideoTrack?(track)
        }
    }

    public func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}

    public func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}

    public func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {
        Self.log.info("ICE connection state changed to \(String(describing: newState), privacy: .public)")
        switch newState {
        case .connected, .completed: onConnectionState?(.connected)
        case .failed: onConnectionState?(.failed)
        case .disconnected: onConnectionState?(.disconnected)
        case .closed: onConnectionState?(.closed)
        default: onConnectionState?(.connecting)
        }
    }

    public func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {
        Self.log.info("ICE gathering state changed to \(String(describing: newState), privacy: .public)")
    }

    public func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {
        localCandidateCount += 1
        let type = Calls.candidateType(fromCandidate: candidate.sdp)
        Self.log.info("Local candidate \(self.localCandidateCount, privacy: .public) gathered (\(type, privacy: .public)); sending it now")
        onLocalCandidate?(Calls.candidateJSON(
            candidate: candidate.sdp, sdpMid: candidate.sdpMid,
            sdpMLineIndex: candidate.sdpMLineIndex, usernameFragment: nil
        ))
    }

    public func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}

    public func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {}

    public func peerConnection(_ peerConnection: RTCPeerConnection, didAdd rtpReceiver: RTCRtpReceiver, streams: [RTCMediaStream]) {
        if let track = rtpReceiver.track as? RTCAudioTrack {
            remoteAudioTrack = track
            track.isEnabled = true
            Self.log.info("First remote audio track state: enabled=\(track.isEnabled, privacy: .public) at \(Date().timeIntervalSince1970, privacy: .public)")
        }
        if let track = rtpReceiver.track as? RTCVideoTrack {
            remoteVideoTrack = track
            onRemoteVideoTrack?(track)
        }
    }

    public func peerConnection(_ peerConnection: RTCPeerConnection, didRemove rtpReceiver: RTCRtpReceiver) {}

    public func peerConnection(_ peerConnection: RTCPeerConnection, didStartReceivingOn transceiver: RTCRtpTransceiver) {}
}

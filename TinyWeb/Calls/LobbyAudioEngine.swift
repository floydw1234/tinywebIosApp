import AVFoundation
import Foundation
import os
import WebRTC

/// One person's voice in the lobby, as `LobbySession` drives it.
protocol LobbyVoice: AnyObject {
    var onLocalCandidate: ((String) -> Void)? { get set }
    var onConnectionState: ((CallConnectionState) -> Void)? { get set }
    /// Their offer or answer is in place: this voice is spoken for.
    var hasRemoteDescription: Bool { get }
    func prepare(iceServers: [IceServerConfig])
    func setMuted(_ muted: Bool)
    func makeOffer() async throws -> String
    func makeAnswer() async throws -> String
    func setRemoteOffer(_ sdp: String) async throws
    func setRemoteAnswer(_ sdp: String) async throws
    func addCandidate(json: String) async
    func close()
}

/// The phone's sound, taken for the lobby and given back.
struct LobbyAudio {
    var claim: () throws -> Void
    var release: () -> Void

    static let phone = LobbyAudio(
        claim: LobbyAudioEngine.claimSession, release: LobbyAudioEngine.releaseSession)
}

/// Audio-only WebRTC peer for the game-room lobby. Never uses
/// CallKit, video, or the 1:1 / group-call engines.
///
/// Shared-audio ownership (H19): the lobby has no CallKit, so
/// it must activate `RTCAudioSession` itself — but exactly once
/// per lobby join, not once per peer engine. `LobbySession`
/// claims the session via `claimSession()` on join and releases
/// it via `releaseSession()` on leave (the one teardown place);
/// individual peer engines never touch the shared session, and
/// their `close()` has no audio teardown. The claim refuses
/// while a call engine is live, and `CallEngine` logs loudly if
/// it ever configures while the lobby holds the claim, so the
/// two can never interleave on the singleton.
public final class LobbyAudioEngine: NSObject, LobbyVoice {
    public static let log = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "TinyWeb", category: "Lobby")

    public var onLocalCandidate: ((String) -> Void)?
    public var onConnectionState: ((CallConnectionState) -> Void)?

    private var pendingRemoteCandidates: [RTCIceCandidate] = []
    private let factory: RTCPeerConnectionFactory
    private var peerConnection: RTCPeerConnection?
    private var audioSource: RTCAudioSource?
    private var localAudioTrack: RTCAudioTrack?
    private var muteState = CallMuteState()
    public var isMuted: Bool { muteState.isMuted }
    public var hasRemoteDescription: Bool { peerConnection?.remoteDescription != nil }

    public override init() {
        RTCInitializeSSL()
        factory = RTCPeerConnectionFactory(
            encoderFactory: RTCDefaultVideoEncoderFactory(),
            decoderFactory: RTCDefaultVideoDecoderFactory()
        )
        super.init()
    }

    public func prepare(iceServers: [IceServerConfig]) {
        close()
        muteState = CallMuteState()
        let config = RTCConfiguration()
        config.iceServers = iceServers.map {
            RTCIceServer(urlStrings: $0.urls, username: $0.username, credential: $0.credential)
        }
        config.sdpSemantics = .unifiedPlan
        config.continualGatheringPolicy = .gatherContinually
        let constraints = RTCMediaConstraints(
            mandatoryConstraints: nil,
            optionalConstraints: ["DtlsSrtpKeyAgreement": "true"]
        )
        peerConnection = factory.peerConnection(with: config, constraints: constraints, delegate: self)
        audioSource = factory.audioSource(
            with: RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil))
        if let audioSource {
            localAudioTrack = factory.audioTrack(with: audioSource, trackId: "lobby-audio")
            if let localAudioTrack {
                localAudioTrack.isEnabled = muteState.trackEnabled
                peerConnection?.add(localAudioTrack, streamIds: ["lobby"])
            }
        }
        // No per-engine session work: the session was claimed
        // once for the whole lobby join (see claimSession()).
    }

    /// Whether the lobby currently owns the shared audio session.
    public static private(set) var sessionClaimed = false

    /// Claims and configures the shared audio session once for
    /// a lobby join. Throws, holding nothing, while a call engine
    /// is live (lobby and call never own the singleton at the same
    /// time) or when the sound won't start: a lobby nobody can hear
    /// is not joined.
    public static func claimSession() throws {
        if sessionClaimed { return }
        guard !CallEngine.hasLiveAudioEngines else {
            log.error("Lobby cannot claim the audio session while a call is live")
            throw LobbySessionError.audioBusy
        }
        let voiceConfig = CallAudioSessionConfig.forLobby()
        let rtcSession = RTCAudioSession.sharedInstance()
        rtcSession.useManualAudio = true
        rtcSession.lockForConfiguration()
        defer { rtcSession.unlockForConfiguration() }
        do {
            try rtcSession.setConfiguration(voiceConfig.rtcConfiguration, active: true)
        } catch {
            log.error("Lobby audio session failed: \(error.localizedDescription, privacy: .public)")
            throw LobbySessionError.audioFailed
        }
        sessionClaimed = true
        do {
            rtcSession.audioSessionDidActivate(rtcSession.session)
            rtcSession.isAudioEnabled = true
            // Lobby default is speakerphone: the phone sits on
            // the table while people play. `.defaultToSpeaker`
            // covers the no-device case; the explicit override
            // makes the default immediate on join (mirrors the
            // video-call speaker path in CallEngine). A later
            // AVRoutePickerView pick replaces this route.
            try rtcSession.overrideOutputAudioPort(.speaker)
            log.info("Lobby audio session active (voice chat, speaker default, no CallKit; claimed once per join)")
        } catch {
            // Sound is on, only not through the speaker; the route
            // picker can still change that.
            log.error("Lobby speaker route failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// The one lobby audio teardown: disables the unit and
    /// deactivates what `claimSession` activated, so the mic
    /// does not stay live after leaving and a later call does
    /// not inherit the lobby's configuration as live audio.
    public static func releaseSession() {
        guard sessionClaimed else { return }
        sessionClaimed = false
        let rtcSession = RTCAudioSession.sharedInstance()
        rtcSession.isAudioEnabled = false
        // Drop the lobby's speaker override so a later 1:1 call
        // does not inherit the lobby's route.
        rtcSession.lockForConfiguration()
        do {
            try rtcSession.overrideOutputAudioPort(.none)
        } catch {
            log.error("Lobby speaker override clear failed: \(error.localizedDescription, privacy: .public)")
        }
        // Undo both activations the claim made, then really turn the
        // OS session off. The claim counted twice in RTCAudioSession:
        // `setConfiguration(active: true)` (+1, the real activation) and
        // `audioSessionDidActivate` (+1, isActive = true). `setActive(false)`
        // balances the first and `audioSessionDidDeactivate` the second,
        // but RTCAudioSession only deactivates AVAudioSession on the last
        // balanced `setActive(false)` while it still reads isActive. With
        // two counts outstanding that never happens, so the OS session is
        // switched off directly once the counts are square.
        // Before: only WebRTC was told, and the OS session stayed active
        // after the lobby. A CallKit call that starts on an already-active
        // session may never get didActivate, which is the one event
        // CallAudioGate waits on to enable call audio (call-ios-no-audio).
        do {
            try rtcSession.setActive(false)
        } catch {
            log.error("Lobby audio session release (setActive false) failed: \(error.localizedDescription, privacy: .public)")
        }
        rtcSession.audioSessionDidDeactivate(rtcSession.session)
        do {
            try rtcSession.session.setActive(false, options: [.notifyOthersOnDeactivation])
        } catch {
            log.error("Lobby AVAudioSession deactivation failed: \(error.localizedDescription, privacy: .public)")
        }
        rtcSession.unlockForConfiguration()
        log.info("Lobby audio session released and deactivated; audio unit disabled; \(CallEngine.audioStateSummary(rtcSession), privacy: .public)")
    }

    public func setMuted(_ muted: Bool) {
        muteState.setMuted(muted)
        localAudioTrack?.isEnabled = muteState.trackEnabled
    }

    public func makeOffer() async throws -> String {
        try await createOffer(iceRestart: false)
    }

    private func createOffer(iceRestart: Bool) async throws -> String {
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
        let protected = Calls.applyingOpusAudioProtection(toSDP: raw.sdp)
        let offer = protected == raw.sdp ? raw : RTCSessionDescription(type: raw.type, sdp: protected)
        try await setLocal(offer)
        return offer.sdp
    }

    public func setRemoteOffer(_ sdp: String) async throws {
        guard let pc = peerConnection else { throw CallEngineError.noPeerConnection }
        let remote = RTCSessionDescription(type: .offer, sdp: sdp)
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            pc.setRemoteDescription(remote) { error in
                if let error { cont.resume(throwing: error) } else { cont.resume() }
            }
        }
        await flushPendingRemoteCandidates()
    }

    public func makeAnswer() async throws -> String {
        guard let pc = peerConnection else { throw CallEngineError.noPeerConnection }
        let raw: RTCSessionDescription = try await withCheckedThrowingContinuation { cont in
            pc.answer(for: RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)) { sdp, error in
                if let sdp { cont.resume(returning: sdp) }
                else { cont.resume(throwing: error ?? CallEngineError.noDescription) }
            }
        }
        let protected = Calls.applyingOpusAudioProtection(toSDP: raw.sdp)
        let answer = protected == raw.sdp ? raw : RTCSessionDescription(type: raw.type, sdp: protected)
        try await setLocal(answer)
        return answer.sdp
    }

    public func setRemoteAnswer(_ sdp: String) async throws {
        guard let pc = peerConnection else { throw CallEngineError.noPeerConnection }
        let remote = RTCSessionDescription(type: .answer, sdp: sdp)
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            pc.setRemoteDescription(remote) { error in
                if let error { cont.resume(throwing: error) } else { cont.resume() }
            }
        }
        await flushPendingRemoteCandidates()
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
            Self.log.error("Lobby ICE candidate could not be parsed")
            return
        }
        guard let pc = peerConnection else { return }
        let candidate = RTCIceCandidate(
            sdp: parsed.candidate, sdpMLineIndex: parsed.sdpMLineIndex, sdpMid: parsed.sdpMid)
        if pc.remoteDescription == nil {
            pendingRemoteCandidates.append(candidate)
            return
        }
        _ = await withCheckedContinuation { (cont: CheckedContinuation<Error?, Never>) in
            pc.add(candidate) { error in cont.resume(returning: error) }
        }
    }

    private func flushPendingRemoteCandidates() async {
        guard let pc = peerConnection else { return }
        let queued = pendingRemoteCandidates
        pendingRemoteCandidates = []
        for candidate in queued {
            _ = await withCheckedContinuation { (cont: CheckedContinuation<Error?, Never>) in
                pc.add(candidate) { error in cont.resume(returning: error) }
            }
        }
    }

    public func close() {
        peerConnection?.close()
        peerConnection = nil
        localAudioTrack = nil
        audioSource = nil
        pendingRemoteCandidates = []
    }
}

extension LobbyAudioEngine: RTCPeerConnectionDelegate {
    public func peerConnection(_ peerConnection: RTCPeerConnection, didChange state: RTCSignalingState) {}
    public func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
    public func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    public func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}
    public func peerConnection(_ peerConnection: RTCPeerConnection, didChange state: RTCIceConnectionState) {
        let mapped: CallConnectionState = switch state {
        case .new, .checking: .connecting
        case .connected, .completed: .connected
        case .disconnected: .disconnected
        case .failed: .failed
        case .closed: .closed
        @unknown default: .connecting
        }
        onConnectionState?(mapped)
    }
    public func peerConnection(_ peerConnection: RTCPeerConnection, didChange state: RTCIceGatheringState) {}
    public func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {
        onLocalCandidate?(Calls.candidateJSON(
            candidate: candidate.sdp, sdpMid: candidate.sdpMid,
            sdpMLineIndex: candidate.sdpMLineIndex, usernameFragment: nil
        ))
    }
    public func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
    public func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {}
}
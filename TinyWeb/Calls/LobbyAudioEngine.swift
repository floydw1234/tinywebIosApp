import AVFoundation
import Foundation
import os
import WebRTC

/// Audio-only WebRTC peer for the game-room lobby. Never uses
/// CallKit, video, or the 1:1 / group-call engines.
public final class LobbyAudioEngine: NSObject {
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
        configureAudioSession()
    }

    private func configureAudioSession() {
        let voiceConfig = CallAudioSessionConfig.forCall(video: false)
        let rtcSession = RTCAudioSession.sharedInstance()
        rtcSession.useManualAudio = true
        rtcSession.lockForConfiguration()
        do {
            try rtcSession.setConfiguration(voiceConfig.rtcConfiguration, active: true)
            rtcSession.audioSessionDidActivate(rtcSession.session)
            rtcSession.isAudioEnabled = true
            Self.log.info("Lobby audio session active (voice chat, no CallKit)")
        } catch {
            Self.log.error("Lobby audio session failed: \(error.localizedDescription, privacy: .public)")
        }
        rtcSession.unlockForConfiguration()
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
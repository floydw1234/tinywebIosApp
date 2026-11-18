import AVFoundation
import Foundation
import WebRTC

/// Connection progress of the peer connection, surfaced plainly.
public enum CallConnectionState: Equatable {
    case connecting
    case connected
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
    public var onLocalCandidate: ((String) -> Void)?
    public var onConnectionState: ((CallConnectionState) -> Void)?
    public var onRemoteVideoTrack: ((RTCVideoTrack?) -> Void)?

    private let factory: RTCPeerConnectionFactory
    private var peerConnection: RTCPeerConnection?
    private var audioSource: RTCAudioSource?
    private var localAudioTrack: RTCAudioTrack?
    private var videoSource: RTCVideoSource?
    private var localVideoTrack: RTCVideoTrack?
    private var capturer: RTCCameraVideoCapturer?
    private(set) public var remoteVideoTrack: RTCVideoTrack?
    private(set) public var usingFrontCamera = true
    public private(set) var wantsVideo = false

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
        close()
        self.wantsVideo = wantsVideo
        let config = RTCConfiguration()
        config.iceServers = [] // direct only, no box relay/TURN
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
            if let localAudioTrack { peerConnection?.add(localAudioTrack, streamIds: ["stream0"]) }
        }
        if wantsVideo {
            videoSource = factory.videoSource()
            if let videoSource {
                localVideoTrack = factory.videoTrack(with: videoSource, trackId: "video0")
                if let localVideoTrack { peerConnection?.add(localVideoTrack, streamIds: ["stream0"]) }
                capturer = RTCCameraVideoCapturer(delegate: videoSource)
                startCapture()
            }
        }
        configureAudioSession(video: wantsVideo)
    }

    private func configureAudioSession(video: Bool) {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playAndRecord, mode: video ? .videoChat : .voiceChat, options: [.allowBluetooth])
        try? session.setActive(true)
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
        guard let pc = peerConnection else { throw CallEngineError.noPeerConnection }
        let offer: RTCSessionDescription = try await withCheckedThrowingContinuation { cont in
            pc.offer(for: RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)) { sdp, error in
                if let sdp { cont.resume(returning: sdp) }
                else { cont.resume(throwing: error ?? CallEngineError.noDescription) }
            }
        }
        try await setLocal(offer)
        return (offer.sdp, Calls.fingerprintValue(fromSDP: offer.sdp) ?? "")
    }

    public func setRemoteOffer(_ sdp: String) async throws {
        guard let pc = peerConnection else { throw CallEngineError.noPeerConnection }
        let remote = RTCSessionDescription(type: .offer, sdp: sdp)
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            pc.setRemoteDescription(remote) { error in
                if let error { cont.resume(throwing: error) } else { cont.resume() }
            }
        }
    }

    public func makeAnswer() async throws -> (sdp: String, fingerprint: String) {
        guard let pc = peerConnection else { throw CallEngineError.noPeerConnection }
        let answer: RTCSessionDescription = try await withCheckedThrowingContinuation { cont in
            pc.answer(for: RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)) { sdp, error in
                if let sdp { cont.resume(returning: sdp) }
                else { cont.resume(throwing: error ?? CallEngineError.noDescription) }
            }
        }
        try await setLocal(answer)
        return (answer.sdp, Calls.fingerprintValue(fromSDP: answer.sdp) ?? "")
    }

    public func setRemoteAnswer(_ sdp: String) async throws {
        guard let pc = peerConnection else { throw CallEngineError.noPeerConnection }
        let remote = RTCSessionDescription(type: .answer, sdp: sdp)
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            pc.setRemoteDescription(remote) { error in
                if let error { cont.resume(throwing: error) } else { cont.resume() }
            }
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
        guard let pc = peerConnection, let parsed = Calls.parseCandidateJSON(json) else { return }
        let candidate = RTCIceCandidate(sdp: parsed.candidate, sdpMLineIndex: parsed.sdpMLineIndex, sdpMid: parsed.sdpMid)
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            pc.add(candidate) { _ in cont.resume() }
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
        localAudioTrack?.isEnabled = !muted
    }

    public func setCameraEnabled(_ enabled: Bool) {
        localVideoTrack?.isEnabled = enabled
        if enabled { startCapture() } else { capturer?.stopCapture() }
    }

    public func flipCamera() {
        usingFrontCamera.toggle()
        capturer?.stopCapture()
        startCapture()
    }

    public func setSpeaker(_ on: Bool) {
        try? AVAudioSession.sharedInstance().overrideOutputAudioPort(on ? .speaker : .none)
    }

    public func close() {
        capturer?.stopCapture()
        capturer = nil
        peerConnection?.close()
        peerConnection = nil
        remoteVideoTrack = nil
        localVideoTrack = nil
        videoSource = nil
        localAudioTrack = nil
        audioSource = nil
    }
}

public enum CallEngineError: Error {
    case noPeerConnection
    case noDescription
}

// MARK: - RTCPeerConnectionDelegate

extension CallEngine: RTCPeerConnectionDelegate {
    public func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}

    public func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {
        if let track = stream.videoTracks.first {
            remoteVideoTrack = track
            onRemoteVideoTrack?(track)
        }
    }

    public func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}

    public func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}

    public func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {
        switch newState {
        case .connected, .completed: onConnectionState?(.connected)
        case .failed: onConnectionState?(.failed)
        case .disconnected: onConnectionState?(.connecting)
        case .closed: onConnectionState?(.closed)
        default: onConnectionState?(.connecting)
        }
    }

    public func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {}

    public func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {
        onLocalCandidate?(Calls.candidateJSON(
            candidate: candidate.sdp, sdpMid: candidate.sdpMid,
            sdpMLineIndex: candidate.sdpMLineIndex, usernameFragment: nil
        ))
    }

    public func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}

    public func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {}

    public func peerConnection(_ peerConnection: RTCPeerConnection, didAdd rtpReceiver: RTCRtpReceiver, streams: [RTCMediaStream]) {
        if let track = rtpReceiver.track as? RTCVideoTrack {
            remoteVideoTrack = track
            onRemoteVideoTrack?(track)
        }
    }

    public func peerConnection(_ peerConnection: RTCPeerConnection, didRemove rtpReceiver: RTCRtpReceiver) {}

    public func peerConnection(_ peerConnection: RTCPeerConnection, didStartReceivingOn transceiver: RTCRtpTransceiver) {}
}

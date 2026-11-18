import AVFoundation
import Foundation
import os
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
        pendingRemoteCandidates = []
        localCandidateCount = 0
        remoteCandidateCount = 0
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
    public func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {
        Self.log.info("Signaling state changed to \(String(describing: stateChanged), privacy: .public)")
    }

    public func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCPeerConnectionState) {
        Self.log.info("Peer connection state changed to \(String(describing: newState), privacy: .public)")
    }

    public func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {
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
        case .disconnected: onConnectionState?(.connecting)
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
        if let track = rtpReceiver.track as? RTCVideoTrack {
            remoteVideoTrack = track
            onRemoteVideoTrack?(track)
        }
    }

    public func peerConnection(_ peerConnection: RTCPeerConnection, didRemove rtpReceiver: RTCRtpReceiver) {}

    public func peerConnection(_ peerConnection: RTCPeerConnection, didStartReceivingOn transceiver: RTCRtpTransceiver) {}
}

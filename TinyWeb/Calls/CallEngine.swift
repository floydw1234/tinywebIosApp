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
    public private(set) var remoteAudioTrack: RTCAudioTrack?
    private(set) public var usingFrontCamera = true
    public private(set) var wantsVideo = false
    private var muteState = CallMuteState()
    public var isMuted: Bool { muteState.isMuted }
    public private(set) var isSpeakerOn = false

    /// CallKit activated the session before/without an engine
    /// being ready; `prepare` picks this up instead of activating
    /// a second time.
    private static var callKitAudioActive = false
    private static weak var activeEngine: CallEngine?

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
        muteState = CallMuteState()
        isSpeakerOn = wantsVideo
        Self.activeEngine = self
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

    /// Configures WebRTC's audio session for this call. Manual
    /// audio is on, so the audio unit starts only when the
    /// session is activated — by CallKit (`handleCallKitAudioActivated`)
    /// or, for calls with no CallKit activation, right here.
    /// Configuring AVAudioSession directly instead bypassed
    /// RTCAudioSession and left the audio unit stopped.
    private func configureAudioSession(video: Bool) {
        let config = CallAudioSessionConfig.forCall(video: video)
        let rtcSession = RTCAudioSession.sharedInstance()
        rtcSession.useManualAudio = true
        rtcSession.lockForConfiguration()
        do {
            try rtcSession.setConfiguration(config.rtcConfiguration, active: false)
            Self.log.info("Audio session configured for call: category=\(config.category.rawValue, privacy: .public) mode=\(config.mode.rawValue, privacy: .public)")
        } catch {
            Self.log.error("Audio session configuration failed: \(error.localizedDescription, privacy: .public)")
        }
        rtcSession.unlockForConfiguration()
        if Self.callKitAudioActive {
            rtcSession.audioSessionDidActivate(rtcSession.session)
            rtcSession.isAudioEnabled = true
            Self.log.info("Audio unit enabled on the already-active CallKit audio session")
            applySpeakerOverride()
        } else {
            activateAudioSession()
        }
    }

    /// Activates the session ourselves (outgoing and in-app
    /// answers, where CallKit does not activate it for us).
    private func activateAudioSession() {
        let rtcSession = RTCAudioSession.sharedInstance()
        do {
            try rtcSession.setActive(true)
            rtcSession.isAudioEnabled = true
            Self.log.info("Audio session activated by the app; audio unit enabled")
            applySpeakerOverride()
        } catch {
            Self.log.error("Audio session activation failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func applySpeakerOverride() {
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
        let rtcSession = RTCAudioSession.sharedInstance()
        rtcSession.useManualAudio = true
        rtcSession.audioSessionDidActivate(session)
        rtcSession.isAudioEnabled = true
        log.info("CallKit didActivate audio session (category=\(session.category.rawValue, privacy: .public) mode=\(session.mode.rawValue, privacy: .public)); audio unit enabled")
        activeEngine?.applySpeakerOverride()
    }

    /// CallKit deactivated the audio session: tell WebRTC and
    /// stop the audio unit.
    public static func handleCallKitAudioDeactivated(_ session: AVAudioSession) {
        callKitAudioActive = false
        let rtcSession = RTCAudioSession.sharedInstance()
        rtcSession.audioSessionDidDeactivate(session)
        rtcSession.isAudioEnabled = false
        log.info("CallKit didDeactivate audio session; audio unit disabled")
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
        muteState.setMuted(muted)
        localAudioTrack?.isEnabled = muteState.trackEnabled
        Self.log.info("Local audio track muted=\(muted, privacy: .public) enabled=\(self.muteState.trackEnabled, privacy: .public)")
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
        isSpeakerOn = on
        applySpeakerOverride()
        Self.log.info("Speaker \(on ? "on" : "off", privacy: .public); output override applied")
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
        remoteAudioTrack = nil
        localVideoTrack = nil
        videoSource = nil
        localAudioTrack = nil
        audioSource = nil
        muteState = CallMuteState()
        isSpeakerOn = false
        if Self.activeEngine === self { Self.activeEngine = nil }
        // Stop the audio unit. When CallKit owns the session its
        // didDeactivate does the final deactivation; deactivating
        // here too is balanced by RTCAudioSession's counting.
        let rtcSession = RTCAudioSession.sharedInstance()
        rtcSession.isAudioEnabled = false
        if !Self.callKitAudioActive {
            do {
                try rtcSession.setActive(false)
            } catch {
                Self.log.error("Audio session deactivation failed: \(error.localizedDescription, privacy: .public)")
            }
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
    }

    public func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {
        if let track = stream.audioTracks.first {
            remoteAudioTrack = track
            track.isEnabled = true
            Self.log.info("Remote audio track received, enabled=\(track.isEnabled, privacy: .public)")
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
        if let track = rtpReceiver.track as? RTCAudioTrack {
            remoteAudioTrack = track
            track.isEnabled = true
            Self.log.info("Remote audio track received, enabled=\(track.isEnabled, privacy: .public)")
        }
        if let track = rtpReceiver.track as? RTCVideoTrack {
            remoteVideoTrack = track
            onRemoteVideoTrack?(track)
        }
    }

    public func peerConnection(_ peerConnection: RTCPeerConnection, didRemove rtpReceiver: RTCRtpReceiver) {}

    public func peerConnection(_ peerConnection: RTCPeerConnection, didStartReceivingOn transceiver: RTCRtpTransceiver) {}
}

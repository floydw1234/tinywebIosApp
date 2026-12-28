import AVFoundation
import Foundation
import os

extension Logger {
    static let calls = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "TinyWeb", category: "Calls")
}

/// What every kind of call needs from the family it belongs to.
@MainActor
protocol CallHost: FeatureHost {
    var groupSessions: GroupSessionManager { get }
    var errorMessage: String? { get set }
    var voIPPushManager: VoIPPushManager { get }
    var isInAnyCall: Bool { get }
    /// In a call here, or in another family's: the phone takes one at a time.
    var isBusyWithACall: Bool { get }
    func userName(forPubkeyHex hex: String) -> String
    func devices(forMemberHex memberHex: String) async -> [String]
    func requestMediaPermission(_ type: AVMediaType) async -> Bool
    /// Out of the voice lobby, whichever family's it is.
    func leaveLobbyForCall()
    func relayIceServers() async -> [IceServerConfig]
    func sendSignal(
        kind: String, callId: Data, toMember: Data, toDevice: Data,
        fingerprint: String, payload: String) async
}

/// A feature that places or answers calls.
@MainActor
protocol CallFeature: FeatureModel {
    var callHost: (any CallHost)? { get }
}

extension CallFeature {
    var featureHost: (any FeatureHost)? { callHost }
    var errorMessage: String? {
        get { callHost?.errorMessage }
        set { callHost?.errorMessage = newValue }
    }
    var voIPPushManager: VoIPPushManager? { callHost?.voIPPushManager }

    func surface(_ error: Error) { callHost?.surface(error) }

    func userName(forPubkeyHex hex: String) -> String {
        callHost?.userName(forPubkeyHex: hex) ?? TinyWebHex.short(hex)
    }

    /// The signals that are what their caller signed; the others are
    /// dropped here, before anything rings or connects.
    func genuine(_ signals: [NodeCallSignal]) -> [NodeCallSignal] {
        let kept = callHost?.groupSessions.genuine(signals) ?? []
        if kept.count < signals.count {
            Logger.calls.error("Dropped \(signals.count - kept.count, privacy: .public) call signals their caller did not sign")
        }
        return kept
    }

    func devices(forMemberHex memberHex: String) async -> [String] {
        await callHost?.devices(forMemberHex: memberHex) ?? []
    }

    func requestMediaPermission(_ type: AVMediaType) async -> Bool {
        await callHost?.requestMediaPermission(type) ?? false
    }

    func relayIceServers() async -> [IceServerConfig] {
        await callHost?.relayIceServers() ?? CallIceConfiguration.servers(relay: [])
    }

    func sendSignal(
        kind: String, callId: Data, toMember: Data, toDevice: Data,
        fingerprint: String = "", payload: String = ""
    ) async {
        await callHost?.sendSignal(
            kind: kind, callId: callId, toMember: toMember, toDevice: toDevice,
            fingerprint: fingerprint, payload: payload)
    }
}

extension AppModel {
    func leaveLobbyForCall() {
        if let phone { phone.leaveLobbiesForCall() } else { lobby.leaveForCall() }
    }

    func sendSignal(
        kind: String, callId: Data, toMember: Data, toDevice: Data,
        fingerprint: String, payload: String
    ) async {
        guard let client = signedClient else {
            Logger.calls.error("Call signal \(kind, privacy: .public) could not be sent: no signed connection to the box")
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
            Logger.calls.error("Call signal \(kind, privacy: .public) failed to send: \(error.localizedDescription, privacy: .public)")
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

    /// Relay servers for a new peer connection: cached for up
    /// to an hour; empty on any fetch failure (local-network ICE
    /// only; never blocks the call). Only the relay count is logged.
    func relayIceServers() async -> [IceServerConfig] {
        let relay = await turnCaches.cacheFor(familyId: activeFamilyId).resolve { [weak self] in
            guard let client = self?.signedClient else {
                throw TinyWebClientError.missingIdentity
            }
            let credentials = try await client.getTurnCredentials()
            return CallIceConfiguration.servers(from: credentials)
        }
        let servers = relay
        Logger.calls.info("Relay servers included in call setup: \(CallIceConfiguration.relayCount(in: servers), privacy: .public)")
        return servers
    }

    func requestMediaPermission(_ type: AVMediaType) async -> Bool {
        if let mediaPermissionRequester { return await mediaPermissionRequester(type) }
        return await AVCaptureDevice.requestAccess(for: type)
    }
}

/// The end of one call of a family being left, with the client and
/// identity that owned it: the family is gone when this is sent.
struct CallLeaveEnd {
    var client: TinyWebClient
    var identity: TinyWebIdentity
    var callId: Data
    var toMember: Data
    var toDevice: Data

    /// Failures are logged, never surfaced: the family is already
    /// forgotten here and its box converges without this.
    func post() async {
        do {
            let bytes = try Calls.buildSignalEnvelope(
                callId: callId, kind: "end",
                toMemberPubkey: toMember, toDevicePubkey: toDevice,
                mediaFingerprint: "", payload: "", identity: identity)
            try await client.submitCallSignal(bytes)
        } catch {
            Logger.calls.error(
                "Family-leave end signal could not be sent: \(error.localizedDescription, privacy: .public)")
        }
    }
}

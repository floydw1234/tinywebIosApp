import Foundation

/// Whether a call carries video (from the offer/answer SDP).
public enum CallMedia: String, Equatable {
    case voice
    case video

    /// Video when the SDP has a video media section.
    public static func fromSDP(_ sdp: String) -> CallMedia {
        // SDP lines end CRLF (one grapheme cluster), so split on
        // the LF scalar via Foundation, never on Character "\n".
        for line in sdp.components(separatedBy: "\n") {
            if line.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("m=video") {
                return .video
            }
        }
        return .voice
    }
}

/// Call-signal record construction + DTLS fingerprint and ICE
/// candidate helpers. Mirrors `Watch`/`Locations`: the
/// CallSignal record is signed by the FROM device key over
/// TWCALL and carried in the clear (content type 168).
public enum Calls {
    public static let ringingTimeout: TimeInterval = 30

    // MARK: Record + envelope

    /// Builds the signed call envelope for POST /content/submit,
    /// exactly like the watch-progress envelope: header v1,
    /// schema 1, timestamp = created_at, sender = from device
    /// pubkey, zero nonce, device key as ephemeral.
    public static func buildSignalEnvelope(
        callId: Data,
        kind: String,
        toMemberPubkey: Data,
        toDevicePubkey: Data,
        mediaFingerprint: String = "",
        payload: String = "",
        identity: TinyWebIdentity,
        now: UInt64 = UInt64(Date().timeIntervalSince1970)
    ) throws -> Data {
        var record = CallSignal(
            callId: callId,
            kind: kind,
            fromMemberPubkey: identity.member.publicKey,
            fromDevicePubkey: identity.device.publicKey,
            toMemberPubkey: toMemberPubkey,
            toDevicePubkey: toDevicePubkey,
            mediaFingerprint: mediaFingerprint,
            payload: payload,
            createdAt: now,
            actorMemberPubkey: identity.member.publicKey,
            actorDevicePubkey: identity.device.publicKey
        )
        record.signature = try SodiumKit.signDetached(
            message: Digests.callSignalDigest(signal: record),
            secretKey: identity.device.secretKey
        )
        let payloadBytes = record.encoded()
        let header = EnvelopeHeader(
            version: 1,
            contentType: TinyWebContentType.callSignal,
            schemaVersion: 1,
            timestamp: record.createdAt,
            senderPubkey: identity.device.publicKey,
            recipientsPubkey: [],
            groupId: nil
        )
        let envelopeDigest = try Digests.envelopeDigest(header: header, ciphertext: payloadBytes)
        let envelopeSignature = try SodiumKit.signDetached(
            message: envelopeDigest, secretKey: identity.device.secretKey
        )
        return Envelope(
            header: header,
            payloadNonce: Data(repeating: 0, count: 24),
            ephemeralPubkey: identity.device.publicKey,
            payloadCiphertext: payloadBytes,
            keywraps: [],
            signature: envelopeSignature
        ).encoded()
    }

    /// The record inside a call envelope built locally.
    public static func signal(inEnvelopeBytes bytes: Data) throws -> CallSignal {
        try CallSignal(decoding: Envelope(decoding: bytes).payloadCiphertext)
    }

    /// Verifies a record's device signature over TWCALL.
    public static func verify(_ signal: CallSignal) -> Bool {
        guard signal.fromDevicePubkey.count == 32, signal.signature.count == 64 else { return false }
        return SodiumKit.verifyDetached(
            signature: signal.signature,
            message: Digests.callSignalDigest(signal: signal),
            publicKey: signal.fromDevicePubkey
        )
    }

    // MARK: DTLS fingerprint

    /// The `a=fingerprint:` value from an SDP (first one wins;
    /// normalized to uppercase, single spaces).
    public static func fingerprint(fromSDP sdp: String) -> String? {
        for rawLine in sdp.components(separatedBy: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard line.lowercased().hasPrefix("a=fingerprint:") else { continue }
            let value = line.dropFirst("a=fingerprint:".count)
                .trimmingCharacters(in: .whitespaces)
                .uppercased()
            let parts = value.split(separator: " ")
            guard parts.count == 2, !parts[1].isEmpty else { return nil }
            return "\(parts[0]) \(parts[1])"
        }
        return nil
    }

    /// Fingerprints match when algorithm + hash match,
    /// case/whitespace-insensitively.
    public static func fingerprintsMatch(_ a: String, _ b: String) -> Bool {
        func norm(_ s: String) -> String {
            s.uppercased().split(whereSeparator: { $0 == " " || $0 == "\t" }).joined(separator: " ")
        }
        return !a.isEmpty && norm(a) == norm(b)
    }

    /// True when the signed fingerprint equals the one in the SDP.
    public static func fingerprintMatchesSDP(_ fingerprint: String, sdp: String) -> Bool {
        guard let inSDP = Self.fingerprint(fromSDP: sdp) else { return false }
        return fingerprintsMatch(fingerprint, inSDP)
    }

    // MARK: ICE candidate JSON (one candidate per candidate signal)

    /// `{"candidate":...,"sdpMid":...,"sdpMLineIndex":...}` — the
    /// shape the test page exchanges; ufrag is carried through
    /// when the stack provides it.
    public static func candidateJSON(candidate: String, sdpMid: String?, sdpMLineIndex: Int32, usernameFragment: String? = nil) -> String {
        var object: [String: Any] = [
            "candidate": candidate,
            "sdpMLineIndex": NSNumber(value: sdpMLineIndex),
        ]
        if let sdpMid { object["sdpMid"] = sdpMid }
        if let usernameFragment { object["usernameFragment"] = usernameFragment }
        guard let data = try? JSONSerialization.data(withJSONObject: object),
              let string = String(data: data, encoding: .utf8) else { return "{}" }
        return string
    }

    public static func parseCandidateJSON(_ json: String) -> (candidate: String, sdpMid: String?, sdpMLineIndex: Int32, usernameFragment: String?)? {
        guard let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data),
              let dict = object as? [String: Any],
              let candidate = dict["candidate"] as? String, !candidate.isEmpty else { return nil }
        let index = (dict["sdpMLineIndex"] as? NSNumber)?.int32Value ?? 0
        return (candidate, dict["sdpMid"] as? String, index, dict["usernameFragment"] as? String)
    }

    // MARK: Busy / missed decisions (pure, unit-tested)

    /// A new invite while any call is ringing or connected is
    /// auto-declined (client behavior in the contract).
    public static func shouldAutoDeclineInvite(hasActiveCall: Bool) -> Bool { hasActiveCall }

    /// A missed note is owed when a call never connected and the
    /// other side declined it or it rang out (ended unanswered).
    public static func owesMissedNote(connected: Bool, endedByRemoteDeclineOrTimeout: Bool) -> Bool {
        !connected && endedByRemoteDeclineOrTimeout
    }
}

/// "Missed call" notes, local to this device only: one note per
/// person (member pubkey hex) whose call was missed or declined,
/// shown at the top of that person's room until dismissed or
/// you talk (a connected call clears it).
public final class MissedCallStore {
    public let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    private func key(familyId: String, memberHex: String) -> String {
        "calls.missed.v1.\(familyId).\(memberHex)"
    }

    public func hasMissed(familyId: String, memberHex: String) -> Bool {
        defaults.object(forKey: key(familyId: familyId, memberHex: memberHex)) != nil
    }

    public func markMissed(familyId: String, memberHex: String, at date: Date = Date()) {
        defaults.set(date.timeIntervalSince1970, forKey: key(familyId: familyId, memberHex: memberHex))
    }

    public func clear(familyId: String, memberHex: String) {
        defaults.removeObject(forKey: key(familyId: familyId, memberHex: memberHex))
    }

    public func missedAt(familyId: String, memberHex: String) -> Date? {
        let value = defaults.double(forKey: key(familyId: familyId, memberHex: memberHex))
        guard value > 0 else { return nil }
        return Date(timeIntervalSince1970: value)
    }
}

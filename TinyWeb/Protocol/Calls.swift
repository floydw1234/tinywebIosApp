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
            mediaFingerprint: fingerprintValue(mediaFingerprint),
            payload: payload,
            createdAt: now
        )
        record.signature = try SodiumKit.signDetached(
            message: try Digests.callSignalDigest(signal: record),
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
        guard signal.fromDevicePubkey.count == 32, signal.signature.count == 64,
              let digest = try? Digests.callSignalDigest(signal: signal) else { return false }
        return SodiumKit.verifyDetached(
            signature: signal.signature,
            message: digest,
            publicKey: signal.fromDevicePubkey
        )
    }

    /// Whether the box returned this signal as `from` signed it, to me.
    /// To me on any of my phones: a caller may address only one of them,
    /// and the box gives every signal to all.
    /// Who is calling, what is in it and that the phone is theirs all
    /// rest on signatures. With no record there is nothing to check,
    /// which only a box that never sent one is believed on.
    static func isGenuine(
        _ signal: NodeCallSignal, to me: TinyWebIdentity, boxVouches: Bool, now: UInt64
    ) -> Bool {
        guard let hex = signal.record else { return !boxVouches }
        guard let bytes = try? TinyWebHex.decode(hex),
              let record = try? CallSignal(decoding: bytes), verify(record),
              record.toMemberPubkey == me.member.publicKey,
              record.callId.twHex == signal.call_id.lowercased(),
              record.kind == signal.kind,
              record.fromMemberPubkey.twHex == signal.from_member_pubkey.lowercased(),
              record.fromDevicePubkey.twHex == signal.from_device_pubkey.lowercased(),
              record.mediaFingerprint == signal.media_fingerprint,
              record.payload == signal.payload,
              record.createdAt == signal.created_at,
              let voucher = signal.from_voucher
        else { return false }
        return voucher.standing(
            member: record.fromMemberPubkey, device: record.fromDevicePubkey, now: now) != .refused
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
            let parts = value.split(whereSeparator: { $0 == " " || $0 == "\t" })
            if parts.count == 1, !parts[0].isEmpty {
                return String(parts[0])
            }
            guard parts.count == 2, !parts[1].isEmpty else { return nil }
            return "\(parts[0]) \(parts[1])"
        }
        return nil
    }

    /// The fingerprint value only: the last whitespace-separated
    /// token, uppercased (any "SHA-256" algorithm prefix dropped).
    /// Empty or whitespace-only input gives "".
    public static func fingerprintValue(_ fingerprint: String) -> String {
        let tokens = fingerprint.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" || $0 == "\r" })
        guard let last = tokens.last else { return "" }
        return String(last).uppercased()
    }

    /// The fingerprint value only from an SDP, or nil when the
    /// SDP has no fingerprint line.
    public static func fingerprintValue(fromSDP sdp: String) -> String? {
        guard let full = fingerprint(fromSDP: sdp) else { return nil }
        let value = fingerprintValue(full)
        return value.isEmpty ? nil : value
    }

    /// First 8 hex characters of the fingerprint value, for logs.
    public static func fingerprintPrefix(_ fingerprint: String) -> String {
        let hex = fingerprintValue(fingerprint).filter { $0.isHexDigit }
        return hex.isEmpty ? "none" : String(hex.prefix(8))
    }

    /// Fingerprints match when their values match (algorithm
    /// prefix ignored), case-insensitively. Empty never matches.
    public static func fingerprintsMatch(_ a: String, _ b: String) -> Bool {
        let valueA = fingerprintValue(a)
        let valueB = fingerprintValue(b)
        return !valueA.isEmpty && valueA == valueB
    }

    /// True when the signed fingerprint value equals the value
    /// in the SDP. Empty signed or missing SDP line never matches.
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

    /// The candidate type (`host`, `srflx`, `relay`, …) from a
    /// candidate string, for plain-word logs; "unknown" when the
    /// string carries no `typ` token.
    public static func candidateType(fromCandidate candidate: String) -> String {
        let tokens = candidate.split(whereSeparator: { $0 == " " || $0 == "\t" })
        for index in tokens.indices where tokens[index] == "typ" {
            let next = tokens.index(after: index)
            if next < tokens.endIndex { return String(tokens[next]) }
        }
        return "unknown"
    }

    /// The candidate type from a candidate JSON payload.
    public static func candidateType(fromJSON json: String) -> String {
        guard let parsed = parseCandidateJSON(json) else { return "unknown" }
        return candidateType(fromCandidate: parsed.candidate)
    }

    // MARK: Opus audio protection (FEC + DTX)

    /// Ensures the Opus description in an offer/answer carries
    /// in-band FEC and DTX (`useinbandfec=1;usedtx=1` on the
    /// audio fmtp line). An existing fmtp line is rewritten in
    /// place (other parameters kept, the two forced to 1); a
    /// missing one is inserted after the opus rtpmap line.
    /// Non-audio sections and non-Opus payloads are untouched,
    /// so the fingerprint line and candidate flow never move.
    public static func applyingOpusAudioProtection(toSDP sdp: String) -> String {
        var lines = sdp.components(separatedBy: "\n")
        // Payload types whose rtpmap names opus, in the audio
        // section only.
        var inAudio = false
        var opusPayloads: [String] = []
        for raw in lines {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.hasPrefix("m=") {
                inAudio = line.hasPrefix("m=audio")
                continue
            }
            guard inAudio, line.hasPrefix("a=rtpmap:") else { continue }
            let rest = line.dropFirst("a=rtpmap:".count)
            guard let space = rest.firstIndex(of: " ") else { continue }
            let payload = String(rest[..<space])
            let format = rest[rest.index(after: space)...].lowercased()
            if format.hasPrefix("opus/") { opusPayloads.append(payload) }
        }
        guard !opusPayloads.isEmpty else { return sdp }

        for payload in opusPayloads {
            let fmtpPrefix = "a=fmtp:\(payload)"
            if let index = lines.firstIndex(where: {
                $0.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix(fmtpPrefix)
            }) {
                let raw = lines[index]
                let hadCR = raw.hasSuffix("\r")
                let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                let paramsPart = line.dropFirst(fmtpPrefix.count)
                    .trimmingCharacters(in: .whitespaces)
                var params: [String] = paramsPart.isEmpty ? [] : paramsPart
                    .split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }
                func setParam(_ key: String) {
                    if let i = params.firstIndex(where: {
                        $0.split(separator: "=", maxSplits: 1).first.map(String.init) == key
                    }) {
                        params[i] = "\(key)=1"
                    } else {
                        params.append("\(key)=1")
                    }
                }
                setParam("useinbandfec")
                setParam("usedtx")
                lines[index] = "\(fmtpPrefix) \(params.joined(separator: ";"))" + (hadCR ? "\r" : "")
            } else if let rtpIndex = lines.firstIndex(where: {
                $0.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("a=rtpmap:\(payload) ")
            }) {
                let hadCR = lines[rtpIndex].hasSuffix("\r")
                lines.insert(
                    "\(fmtpPrefix) useinbandfec=1;usedtx=1" + (hadCR ? "\r" : ""),
                    at: rtpIndex + 1)
            }
        }
        return lines.joined(separator: "\n")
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

    // MARK: Ring window + duplicate-invite decision (pure)

    /// Seconds an invite stays ringable after it was created.
    /// One window for the wake decision, the polled-invite
    /// staleness check, and the cold-start poll cursor, so the
    /// three can never disagree on a cold start.
    public static let ringWindow: UInt64 = 45

    /// Live when its age is within the ring window. A future
    /// timestamp is clock skew, not age.
    public static func isInviteLive(createdAt: UInt64, now: UInt64) -> Bool {
        guard createdAt <= now else { return true }
        return now - createdAt <= ringWindow
    }

    /// Where a cold start's first poll must look back to: an
    /// invite that arrived just before launch (the locked-phone
    /// case) is inside the ring window, not already consumed.
    public static func coldStartPollCursor(now: UInt64) -> UInt64 {
        now >= ringWindow ? now - ringWindow : 0
    }

    /// The `since` to poll with for a cursor at the newest
    /// `created_at` second seen. The box returns only
    /// `created_at > since` at second granularity, so polling
    /// at the cursor itself loses every signal written in that
    /// same second after the first poll of it (the invite's
    /// own second's ICE candidates are the common case).
    /// Stepping back one second re-delivers that second;
    /// `CallSignalHandledSet` dedupes the re-delivery.
    public static func pollSince(forCursor cursor: UInt64) -> UInt64 {
        cursor > 0 ? cursor - 1 : 0
    }

    /// What to do with one invite signal.
    public enum InviteDisposition: Equatable {
        /// No call is active and the invite is live: ring it.
        case ring
        /// Same call as the active one, in any phase: the wake
        /// fetch and the signal poll both deliver it on a cold
        /// start. Ignore it; never decline the ringing/live call.
        case ignoreDuplicate
        /// A different call while busy: the genuine busy decline.
        case declineBusy
        /// Idle but past the ring window: a missed call.
        case missedStale
    }

    public static func inviteDisposition(
        signalCallId: String, activeCallId: String?,
        hasActiveCall: Bool, createdAt: UInt64, now: UInt64
    ) -> InviteDisposition {
        if hasActiveCall, let activeCallId, activeCallId == signalCallId {
            return .ignoreDuplicate
        }
        if shouldAutoDeclineInvite(hasActiveCall: hasActiveCall) {
            return .declineBusy
        }
        guard isInviteLive(createdAt: createdAt, now: now) else {
            return .missedStale
        }
        return .ring
    }
}

/// Bounded set of call signals already handled, so polling
/// with `Calls.pollSince` (cursor − 1) never handles the same
/// signal twice. Keyed by call, kind, second, sender device
/// and a hash of the payload (candidates in one second differ
/// only by payload). Oldest-inserted entries are evicted past
/// the cap, so a long session cannot grow it without bound;
/// an evicted key can only be re-delivered while its second is
/// still the poll's stepped-back second, which is one poll.
public struct CallSignalHandledSet: Equatable {
    public static let maxEntries = 2048

    private var keys: Set<String> = []
    private var order: [String] = []

    public init() {}

    public var count: Int { keys.count }

    public static func key(for signal: NodeCallSignal) -> String {
        let payloadHash = Digests.sha256(Data(signal.payload.utf8)).twHex
        return "\(signal.call_id.lowercased())|\(signal.kind)"
            + "|\(signal.created_at)|\(signal.from_device_pubkey.lowercased())"
            + "|\(payloadHash)"
    }

    /// True (and records the signal) when it was not handled
    /// before; false for a re-delivery to skip.
    public mutating func markIfNew(_ signal: NodeCallSignal) -> Bool {
        let key = Self.key(for: signal)
        guard !keys.contains(key) else { return false }
        keys.insert(key)
        order.append(key)
        while order.count > Self.maxEntries {
            keys.remove(order.removeFirst())
        }
        return true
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

    /// Shared prefix of every missed mark for one family (the
    /// manifest erases by prefix on forget).
    func keyPrefix(familyId: String) -> String {
        "calls.missed.v1.\(familyId)."
    }

    private func key(familyId: String, memberHex: String) -> String {
        "\(keyPrefix(familyId: familyId))\(memberHex)"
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

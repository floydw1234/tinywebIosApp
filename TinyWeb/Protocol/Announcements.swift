import Foundation

/// How long an announcement shows, picked by whoever posts it. The
/// raw value is the seconds the signed payload carries.
public enum AnnouncementLifetime: UInt64, CaseIterable, Identifiable, Codable {
    case fourHours = 14_400
    case oneDay = 86_400
    case oneWeek = 604_800

    /// Picked to start with, and what an announcement that names no
    /// time gets: every one from before the choice.
    public static let standard = AnnouncementLifetime.oneDay

    public var id: UInt64 { rawValue }

    public var title: String {
        switch self {
        case .fourHours: return "4 hours"
        case .oneDay: return "1 day"
        case .oneWeek: return "1 week"
        }
    }
}

/// One house announcement as `GET /announcements` returns it
/// (newest first; the node caps the list). The box's
/// `handle_announcements` sends only `text`, `created_at`,
/// `member_pubkey` and `device_pubkey` per entry — it never
/// sends `announcement_id` — so decoding tolerates its absence
/// and `Identifiable` identity is synthesized from
/// member + created_at + text when no id was sent.
public struct NodeAnnouncement: Codable, Equatable, Identifiable {
    public var announcement_id: String // hex, 16 bytes; "" when the box sent none
    public var text: String
    public var member_pubkey: String
    public var device_pubkey: String
    public var created_at: UInt64
    /// When it stops showing (Unix seconds).
    public var show_until: UInt64

    public var id: String {
        if !announcement_id.isEmpty { return announcement_id }
        return "\(member_pubkey)|\(created_at)|\(text)"
    }

    public init(
        announcement_id: String = "", text: String,
        member_pubkey: String, device_pubkey: String = "", created_at: UInt64,
        show_until: UInt64? = nil
    ) {
        self.announcement_id = announcement_id
        self.text = text
        self.member_pubkey = member_pubkey
        self.device_pubkey = device_pubkey
        self.created_at = created_at
        self.show_until = show_until ?? Self.usualEnd(created_at)
    }

    /// A box that says no end is one from before the choice.
    private static func usualEnd(_ created: UInt64) -> UInt64 {
        let (end, tooFar) = created.addingReportingOverflow(AnnouncementLifetime.standard.rawValue)
        return tooFar ? .max : end
    }

    func isShowing(at now: Date) -> Bool {
        TimeInterval(show_until) > now.timeIntervalSince1970
    }

    private enum CodingKeys: String, CodingKey {
        case announcement_id, text, member_pubkey, device_pubkey, created_at, show_until
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        announcement_id = try c.decodeIfPresent(String.self, forKey: .announcement_id) ?? ""
        text = try c.decode(String.self, forKey: .text)
        member_pubkey = try c.decode(String.self, forKey: .member_pubkey)
        device_pubkey = try c.decodeIfPresent(String.self, forKey: .device_pubkey) ?? ""
        created_at = try c.decode(UInt64.self, forKey: .created_at)
        show_until = try c.decodeIfPresent(UInt64.self, forKey: .show_until)
            ?? Self.usualEnd(created_at)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(announcement_id, forKey: .announcement_id)
        try c.encode(text, forKey: .text)
        try c.encode(member_pubkey, forKey: .member_pubkey)
        try c.encode(device_pubkey, forKey: .device_pubkey)
        try c.encode(created_at, forKey: .created_at)
        try c.encode(show_until, forKey: .show_until)
    }
}

/// JSON payload inside a house-announcement envelope (content
/// type 179): `{"show_for_seconds":14400,"text":"<text>"}`. The time
/// is left out by apps from before the choice, and means one day. The
/// box rejects other fields and times, empty text, and text over 4096 UTF-8 bytes
/// (`parse_house_announcement_payload` in intercom.rs).
public struct AnnouncementPayload: Codable, Equatable {
    public var text: String
    public var show_for_seconds: AnnouncementLifetime?

    public init(text: String, showFor: AnnouncementLifetime?) {
        self.text = text
        show_for_seconds = showFor
    }
}

/// House intercom (content type 179): the JSON payload is carried
/// in the clear and the envelope is signed by the actor DEVICE
/// key; there is no record-internal signature. The box says who
/// may publish: `can_post` in the `GET /announcements` reply.
public enum Announcements {
    /// JSON bytes for an announcement payload (sorted keys, no slash
    /// escaping).
    public static func encodePayload(text: String, showFor: AnnouncementLifetime) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(AnnouncementPayload(text: text, showFor: showFor))
    }

    /// Parses payload bytes: one JSON object with a non-empty
    /// `text`, and `show_for_seconds` or nothing else. Throws on anything else.
    public static func decodePayload(_ data: Data) throws -> AnnouncementPayload {
        let payload = try JSONDecoder().decode(AnnouncementPayload.self, from: data)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(object.keys).isSubset(of: ["text", "show_for_seconds"]) else {
            throw AnnouncementPayloadError.malformedPayload
        }
        guard !payload.text.isEmpty else {
            throw AnnouncementPayloadError.malformedPayload
        }
        return payload
    }

    public static func buildEnvelope(
        text: String,
        showFor: AnnouncementLifetime,
        identity: TinyWebIdentity,
        now: UInt64 = UInt64(Date().timeIntervalSince1970)
    ) throws -> Data {
        let payload = try encodePayload(text: text, showFor: showFor)
        let header = EnvelopeHeader(
            version: 1,
            contentType: TinyWebContentType.announcement,
            schemaVersion: 1,
            timestamp: now,
            senderPubkey: identity.device.publicKey,
            recipientsPubkey: [],
            groupId: nil
        )
        let envelopeDigest = try Digests.envelopeDigest(header: header, ciphertext: payload)
        let envelopeSignature = try SodiumKit.signDetached(
            message: envelopeDigest, secretKey: identity.device.secretKey
        )
        return Envelope(
            header: header,
            payloadNonce: Data(repeating: 0, count: 24),
            ephemeralPubkey: identity.device.publicKey,
            payloadCiphertext: payload,
            keywraps: [],
            signature: envelopeSignature
        ).encoded()
    }

    /// The JSON payload inside an announcement envelope's bytes.
    public static func payload(inEnvelopeBytes bytes: Data) throws -> AnnouncementPayload {
        try decodePayload(Envelope(decoding: bytes).payloadCiphertext)
    }

    /// Verifies a fetched announcement envelope's signature: the
    /// header's sender (a DEVICE key) signed the envelope digest.
    public static func verifyEnvelope(_ envelope: Envelope) -> Bool {
        guard envelope.header.senderPubkey.count == 32,
              envelope.signature.count == 64,
              let digest = try? Digests.envelopeDigest(
                header: envelope.header, ciphertext: envelope.payloadCiphertext)
        else { return false }
        return SodiumKit.verifyDetached(
            signature: envelope.signature, message: digest,
            publicKey: envelope.header.senderPubkey)
    }

    /// The announcement carried by one fetched type-179 envelope;
    /// nil for the wrong content type, a bad envelope signature,
    /// or a malformed JSON payload. Text comes from the payload;
    /// `created_at` and the device pubkey come from the envelope
    /// header. The envelope carries no member pubkey, so
    /// `member_pubkey` stays empty here — callers resolve it from
    /// the household roster by device pubkey when they can.
    public static func nodeAnnouncement(inEnvelopeBytes bytes: Data) -> NodeAnnouncement? {
        guard let envelope = try? Envelope(decoding: bytes),
              envelope.header.contentType == TinyWebContentType.announcement,
              envelope.header.senderPubkey.count == 32,
              verifyEnvelope(envelope),
              let payload = try? decodePayload(envelope.payloadCiphertext)
        else { return nil }
        return NodeAnnouncement(
            text: payload.text,
            member_pubkey: "",
            device_pubkey: envelope.header.senderPubkey.twHex,
            created_at: envelope.header.timestamp,
            show_until: envelope.header.timestamp.addingReportingOverflow(
                (payload.show_for_seconds ?? .standard).rawValue).partialValue
        )
    }

    /// Newest first, each once. One read from an envelope may not know
    /// its member, so the device, time and words tell it apart too:
    /// closing one must not bring up its double.
    public static func merge(
        _ primary: [NodeAnnouncement], with extras: [NodeAnnouncement]
    ) -> [NodeAnnouncement] {
        var seen = Set<String>()
        var out: [NodeAnnouncement] = []
        for item in (primary + extras).sorted(by: { $0.created_at > $1.created_at }) {
            let isNew = seen.insert(item.id).inserted
            let double = "\(item.device_pubkey) \(item.created_at) \(item.text)"
            guard item.device_pubkey.isEmpty || seen.insert(double).inserted, isNew else { continue }
            out.append(item)
        }
        return out
    }
}

/// A type-179 payload that is not the box's JSON.
public enum AnnouncementPayloadError: Error, Equatable {
    case malformedPayload
}

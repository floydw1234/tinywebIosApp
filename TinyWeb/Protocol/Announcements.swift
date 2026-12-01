import Foundation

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

    public var id: String {
        if !announcement_id.isEmpty { return announcement_id }
        return "\(member_pubkey)|\(created_at)|\(text)"
    }

    public init(
        announcement_id: String = "", text: String,
        member_pubkey: String, device_pubkey: String = "", created_at: UInt64
    ) {
        self.announcement_id = announcement_id
        self.text = text
        self.member_pubkey = member_pubkey
        self.device_pubkey = device_pubkey
        self.created_at = created_at
    }

    private enum CodingKeys: String, CodingKey {
        case announcement_id, text, member_pubkey, device_pubkey, created_at
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        announcement_id = try c.decodeIfPresent(String.self, forKey: .announcement_id) ?? ""
        text = try c.decode(String.self, forKey: .text)
        member_pubkey = try c.decode(String.self, forKey: .member_pubkey)
        device_pubkey = try c.decodeIfPresent(String.self, forKey: .device_pubkey) ?? ""
        created_at = try c.decode(UInt64.self, forKey: .created_at)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(announcement_id, forKey: .announcement_id)
        try c.encode(text, forKey: .text)
        try c.encode(member_pubkey, forKey: .member_pubkey)
        try c.encode(device_pubkey, forKey: .device_pubkey)
        try c.encode(created_at, forKey: .created_at)
    }
}

/// JSON payload inside a house-announcement envelope (content
/// type 179): `{"text":"<text>"}`. Exactly that one field — the
/// box rejects extras, empty text, and text over 4096 UTF-8 bytes
/// (`parse_house_announcement_payload` in intercom.rs).
public struct AnnouncementPayload: Codable, Equatable {
    public var text: String

    public init(text: String) {
        self.text = text
    }
}

/// House intercom (content type 179): the JSON payload is carried
/// in the clear and the envelope is signed by the actor DEVICE
/// key; there is no record-internal signature. Parents may
/// publish; the node enforces that — the app only offers the
/// composer when `HouseholdMembers.isParent` is true.
public enum Announcements {
    /// Matches couch-chat limits.
    public static let maxTextLength = TV.maxChatTextLength

    /// Canonical JSON bytes for an announcement payload: exactly
    /// `{"text":"<text>"}` (sorted keys, no slash escaping), the
    /// box's `house_announcement_payload_json` contract.
    public static func encodePayload(text: String) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(AnnouncementPayload(text: text))
    }

    /// Parses payload bytes with the box's strictness: one JSON
    /// object with only the `text` field, non-empty, at most 4096
    /// UTF-8 bytes. Throws on anything else.
    public static func decodePayload(_ data: Data) throws -> AnnouncementPayload {
        let payload = try JSONDecoder().decode(AnnouncementPayload.self, from: data)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              object.count == 1, object["text"] != nil else {
            throw AnnouncementPayloadError.malformedPayload
        }
        guard !payload.text.isEmpty, payload.text.utf8.count <= 4096 else {
            throw AnnouncementPayloadError.malformedPayload
        }
        return payload
    }

    public static func buildEnvelope(
        text: String,
        identity: TinyWebIdentity,
        now: UInt64 = UInt64(Date().timeIntervalSince1970)
    ) throws -> Data {
        let payload = try encodePayload(text: text)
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
            created_at: envelope.header.timestamp
        )
    }

    /// Newest first, deduped by announcement id.
    public static func merge(
        _ primary: [NodeAnnouncement], with extras: [NodeAnnouncement]
    ) -> [NodeAnnouncement] {
        var seen = Set<String>()
        var out: [NodeAnnouncement] = []
        for item in (primary + extras).sorted(by: { $0.created_at > $1.created_at }) {
            guard seen.insert(item.id).inserted else { continue }
            out.append(item)
        }
        return out
    }
}

/// A type-179 payload that is not the box's `{"text": ...}` JSON.
public enum AnnouncementPayloadError: Error, Equatable {
    case malformedPayload
}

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

/// House intercom (content type 179, `HouseAnnouncement` in
/// content.proto fields 1–6): signed by the actor DEVICE key
/// over TWANN and carried in the clear. Parents may publish;
/// the node enforces that — the app only offers the composer
/// when `HouseholdMembers.isParent` is true.
public struct HouseAnnouncementRecord: Equatable {
    public var announcementId: Data // 16 bytes
    public var text: String
    public var createdAt: UInt64
    public var actorMemberPubkey: Data
    public var actorDevicePubkey: Data
    public var signature: Data

    public init(
        announcementId: Data = Data(),
        text: String = "",
        createdAt: UInt64 = 0,
        actorMemberPubkey: Data = Data(),
        actorDevicePubkey: Data = Data(),
        signature: Data = Data()
    ) {
        self.announcementId = announcementId
        self.text = text
        self.createdAt = createdAt
        self.actorMemberPubkey = actorMemberPubkey
        self.actorDevicePubkey = actorDevicePubkey
        self.signature = signature
    }

    public func encoded() -> Data {
        var w = ProtobufWriter()
        w.writeBytesField(1, announcementId)
        w.writeStringField(2, text)
        w.writeUInt64Field(3, createdAt)
        w.writeBytesField(4, actorMemberPubkey)
        w.writeBytesField(5, actorDevicePubkey)
        w.writeBytesField(6, signature)
        return w.data
    }

    public init(decoding data: Data) throws {
        self.init()
        var r = ProtobufReader(data)
        while !r.isAtEnd {
            let tag = try r.readTag()
            switch (tag.fieldNumber, tag.wireType) {
            case (1, 2): announcementId = try r.readLengthDelimited()
            case (2, 2): text = String(decoding: try r.readLengthDelimited(), as: UTF8.self)
            case (3, 0): createdAt = try r.readVarint()
            case (4, 2): actorMemberPubkey = try r.readLengthDelimited()
            case (5, 2): actorDevicePubkey = try r.readLengthDelimited()
            case (6, 2): signature = try r.readLengthDelimited()
            default: try r.skipField(wireType: tag.wireType)
            }
        }
    }
}

public enum Announcements {
    /// Matches couch-chat limits.
    public static let maxTextLength = TV.maxChatTextLength

    public static func buildEnvelope(
        announcementId: Data,
        text: String,
        identity: TinyWebIdentity,
        now: UInt64 = UInt64(Date().timeIntervalSince1970)
    ) throws -> Data {
        var record = HouseAnnouncementRecord(
            announcementId: announcementId,
            text: text,
            createdAt: now,
            actorMemberPubkey: identity.member.publicKey,
            actorDevicePubkey: identity.device.publicKey
        )
        record.signature = try SodiumKit.signDetached(
            message: try Digests.announcementDigest(record: record),
            secretKey: identity.device.secretKey
        )
        let payload = record.encoded()
        let header = EnvelopeHeader(
            version: 1,
            contentType: TinyWebContentType.announcement,
            schemaVersion: 1,
            timestamp: record.createdAt,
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

    public static func verify(_ record: HouseAnnouncementRecord) -> Bool {
        guard record.announcementId.count == 16,
              record.actorMemberPubkey.count == 32,
              record.actorDevicePubkey.count == 32,
              record.signature.count == 64,
              let digest = try? Digests.announcementDigest(record: record) else { return false }
        return SodiumKit.verifyDetached(
            signature: record.signature,
            message: digest,
            publicKey: record.actorDevicePubkey
        )
    }

    public static func record(inEnvelopeBytes bytes: Data) throws -> HouseAnnouncementRecord {
        try HouseAnnouncementRecord(decoding: Envelope(decoding: bytes).payloadCiphertext)
    }

    public static func nodeAnnouncement(from record: HouseAnnouncementRecord) -> NodeAnnouncement? {
        guard record.announcementId.count == 16, verify(record) else { return nil }
        return NodeAnnouncement(
            announcement_id: record.announcementId.twHex,
            text: record.text,
            member_pubkey: record.actorMemberPubkey.twHex,
            created_at: record.createdAt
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
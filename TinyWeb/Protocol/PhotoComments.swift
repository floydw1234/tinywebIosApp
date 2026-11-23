import Foundation

/// JSON payload inside a photo-comment envelope (content type
/// 176): `{"photo":"<blob id hex>","text":"<comment>"}`.
public struct PhotoCommentPayload: Codable, Equatable {
    public var photo: String
    public var text: String

    public init(photo: String, text: String) {
        self.photo = photo
        self.text = text
    }
}

/// One comment as `GET /photo-comments` returns it, oldest first.
public struct NodePhotoComment: Codable, Equatable, Identifiable {
    public var comment_id: String
    public var member_pubkey: String
    public var text: String
    public var created_at: UInt64

    public var id: String { comment_id.isEmpty ? "\(member_pubkey)-\(created_at)-\(text.hashValue)" : comment_id }

    public init(comment_id: String, member_pubkey: String, text: String, created_at: UInt64) {
        self.comment_id = comment_id
        self.member_pubkey = member_pubkey
        self.text = text
        self.created_at = created_at
    }

    private enum CodingKeys: String, CodingKey {
        case comment_id, member_pubkey, author_member_pubkey, text, created_at
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        comment_id = try c.decodeIfPresent(String.self, forKey: .comment_id) ?? ""
        let author = try c.decodeIfPresent(String.self, forKey: .member_pubkey)
            ?? c.decodeIfPresent(String.self, forKey: .author_member_pubkey)
        member_pubkey = author ?? ""
        text = try c.decode(String.self, forKey: .text)
        created_at = try c.decode(UInt64.self, forKey: .created_at)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(comment_id, forKey: .comment_id)
        try c.encode(member_pubkey, forKey: .member_pubkey)
        try c.encode(text, forKey: .text)
        try c.encode(created_at, forKey: .created_at)
    }
}

/// One family photo on the wall as `GET /photo-wall` returns it.
public struct NodeWallPhoto: Codable, Equatable, Identifiable {
    public var blob_id: String
    public var created_at: UInt64
    public var member_pubkey: String

    public var id: String { blob_id }

    public init(blob_id: String, created_at: UInt64, member_pubkey: String = "") {
        self.blob_id = blob_id
        self.created_at = created_at
        self.member_pubkey = member_pubkey
    }
}

/// Photo-comment record construction (content type 176), mirroring
/// the reaction envelope submit path: the JSON record is carried
/// in the clear and the envelope is signed by the DEVICE key.
public enum PhotoComments {
    /// Canonical JSON bytes for a comment payload (sorted keys).
    public static func encodePayload(photoBlobIdHex: String, text: String) throws -> Data {
        let normalizedPhoto = photoBlobIdHex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let payload = PhotoCommentPayload(photo: normalizedPhoto, text: text)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(payload)
    }

    public static func decodePayload(_ data: Data) throws -> PhotoCommentPayload {
        try JSONDecoder().decode(PhotoCommentPayload.self, from: data)
    }

    public static func buildEnvelope(
        photoBlobIdHex: String,
        text: String,
        identity: TinyWebIdentity,
        now: UInt64 = UInt64(Date().timeIntervalSince1970)
    ) throws -> Data {
        let payload = try encodePayload(photoBlobIdHex: photoBlobIdHex, text: text)
        let header = EnvelopeHeader(
            version: 1,
            contentType: TinyWebContentType.photoComment,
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

    /// The JSON payload inside a photo-comment envelope built locally.
    public static func payload(inEnvelopeBytes bytes: Data) throws -> PhotoCommentPayload {
        try decodePayload(Envelope(decoding: bytes).payloadCiphertext)
    }

    /// Verifies a fetched comment envelope's signature: the
    /// header's sender (a DEVICE key) signed the envelope digest.
    /// Callers must check this before trusting `senderPubkey`
    /// for attribution — an unverified header is just a claim.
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

    /// The member behind a sender device, from the household
    /// device list (`device_pubkey` → owning member). Only
    /// active devices map; anything else returns nil and the
    /// comment must be dropped, never attributed to the raw
    /// device hex.
    public static func memberHex(
        forDeviceHex deviceHex: String, in members: [HouseholdMember]
    ) -> String? {
        let needle = deviceHex.lowercased()
        for member in members {
            for device in member.devices where device.status == "active" {
                if device.device_pubkey.lowercased() == needle {
                    return member.member.lowercased()
                }
            }
        }
        return nil
    }
}
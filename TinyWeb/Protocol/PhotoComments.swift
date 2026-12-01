import Foundation

/// JSON payload inside a photo-comment envelope (content type
/// 176), exactly the seven fields the box's
/// `parse_photo_comment_payload` (photocomments.rs) requires:
/// `{"photo":"<hex32>","text":"<text>","comment_id":"<hex16>",
/// "actor_member_pubkey":"<hex32>","actor_device_pubkey":"<hex32>",
/// "created_at":<u64>,"signature":"<hex64>"}`. Hex is lowercase;
/// keys are 64 chars, `comment_id` 32, `signature` 128. The
/// signature is Ed25519 by the DEVICE key over
/// `Digests.photoCommentDigest`.
public struct PhotoCommentPayload: Codable, Equatable {
    public var photo: String
    public var text: String
    public var comment_id: String
    public var actor_member_pubkey: String
    public var actor_device_pubkey: String
    public var created_at: UInt64
    public var signature: String

    public init(
        photo: String, text: String, comment_id: String,
        actor_member_pubkey: String, actor_device_pubkey: String,
        created_at: UInt64, signature: String
    ) {
        self.photo = photo.lowercased()
        self.text = text
        self.comment_id = comment_id.lowercased()
        self.actor_member_pubkey = actor_member_pubkey.lowercased()
        self.actor_device_pubkey = actor_device_pubkey.lowercased()
        self.created_at = created_at
        self.signature = signature.lowercased()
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

/// One family photo on the wall, built from a type-165 blob
/// announcement fetched via `GET /content/recent` (there is no
/// `/photo-wall` route on the box).
public struct NodeWallPhoto: Codable, Equatable, Identifiable {
    public var blob_id: String
    public var created_at: UInt64
    public var member_pubkey: String
    public var kind: String
    public var filename: String
    public var size: UInt64

    public var id: String { blob_id }

    public init(
        blob_id: String, created_at: UInt64, member_pubkey: String = "",
        kind: String = "photo", filename: String = "", size: UInt64 = 0
    ) {
        self.blob_id = blob_id
        self.created_at = created_at
        self.member_pubkey = member_pubkey
        self.kind = kind
        self.filename = filename
        self.size = size
    }
}

/// One per-device wrap of a blob's fresh symmetric key
/// (`BlobKeyWrap` in content.proto fields 1–5).
public struct BlobKeyWrapRecord: Equatable {
    public var recipientMemberPubkey: Data
    public var recipientDevicePubkey: Data
    public var ephemeralPubkey: Data
    public var keyNonce: Data
    public var wrappedKey: Data

    public init(
        recipientMemberPubkey: Data = Data(), recipientDevicePubkey: Data = Data(),
        ephemeralPubkey: Data = Data(), keyNonce: Data = Data(), wrappedKey: Data = Data()
    ) {
        self.recipientMemberPubkey = recipientMemberPubkey
        self.recipientDevicePubkey = recipientDevicePubkey
        self.ephemeralPubkey = ephemeralPubkey
        self.keyNonce = keyNonce
        self.wrappedKey = wrappedKey
    }

    public func encoded() -> Data {
        var w = ProtobufWriter()
        w.writeBytesField(1, recipientMemberPubkey)
        w.writeBytesField(2, recipientDevicePubkey)
        w.writeBytesField(3, ephemeralPubkey)
        w.writeBytesField(4, keyNonce)
        w.writeBytesField(5, wrappedKey)
        return w.data
    }

    public init(decoding data: Data) throws {
        self.init()
        var r = ProtobufReader(data)
        while !r.isAtEnd {
            let tag = try r.readTag()
            switch (tag.fieldNumber, tag.wireType) {
            case (1, 2): recipientMemberPubkey = try r.readLengthDelimited()
            case (2, 2): recipientDevicePubkey = try r.readLengthDelimited()
            case (3, 2): ephemeralPubkey = try r.readLengthDelimited()
            case (4, 2): keyNonce = try r.readLengthDelimited()
            case (5, 2): wrappedKey = try r.readLengthDelimited()
            default: try r.skipField(wireType: tag.wireType)
            }
        }
    }
}

/// A blob announcement record (`BlobAnnouncement` in
/// content.proto fields 1–16), the payload of a content-type
/// 165 envelope. Signed by the actor DEVICE key over TWBLOB;
/// carried in the clear. See `blobs.rs` for the box contract.
public struct BlobAnnouncementRecord: Equatable {
    public var blobId: Data // 32 bytes: SHA-256 of the ciphertext
    public var size: UInt64 // ciphertext size in bytes
    public var kind: String // "photo" | "video" | "file"
    public var filename: String
    public var senderMemberPubkey: Data
    public var senderDevicePubkey: Data
    public var createdAt: UInt64
    public var updatedAt: UInt64
    public var deleted: Bool
    public var groupId: Data
    public var sessionId: Data
    public var keyWraps: [BlobKeyWrapRecord]
    public var signature: Data
    public var actorMemberPubkey: Data
    public var actorDevicePubkey: Data
    public var library: Bool

    public init(
        blobId: Data = Data(), size: UInt64 = 0, kind: String = "", filename: String = "",
        senderMemberPubkey: Data = Data(), senderDevicePubkey: Data = Data(),
        createdAt: UInt64 = 0, updatedAt: UInt64 = 0, deleted: Bool = false,
        groupId: Data = Data(), sessionId: Data = Data(), keyWraps: [BlobKeyWrapRecord] = [],
        signature: Data = Data(), actorMemberPubkey: Data = Data(),
        actorDevicePubkey: Data = Data(), library: Bool = false
    ) {
        self.blobId = blobId
        self.size = size
        self.kind = kind
        self.filename = filename
        self.senderMemberPubkey = senderMemberPubkey
        self.senderDevicePubkey = senderDevicePubkey
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.deleted = deleted
        self.groupId = groupId
        self.sessionId = sessionId
        self.keyWraps = keyWraps
        self.signature = signature
        self.actorMemberPubkey = actorMemberPubkey
        self.actorDevicePubkey = actorDevicePubkey
        self.library = library
    }

    public func encoded() -> Data {
        var w = ProtobufWriter()
        w.writeBytesField(1, blobId)
        w.writeUInt64Field(2, size)
        w.writeStringField(3, kind)
        w.writeStringField(4, filename)
        w.writeBytesField(5, senderMemberPubkey)
        w.writeBytesField(6, senderDevicePubkey)
        w.writeUInt64Field(7, createdAt)
        w.writeUInt64Field(8, updatedAt)
        w.writeBoolField(9, deleted)
        w.writeBytesField(10, groupId)
        w.writeBytesField(11, sessionId)
        for wrap in keyWraps { w.writeMessageField(12, wrap.encoded()) }
        w.writeBytesField(13, signature)
        w.writeBytesField(14, actorMemberPubkey)
        w.writeBytesField(15, actorDevicePubkey)
        w.writeBoolField(16, library)
        return w.data
    }

    public init(decoding data: Data) throws {
        self.init()
        var r = ProtobufReader(data)
        while !r.isAtEnd {
            let tag = try r.readTag()
            switch (tag.fieldNumber, tag.wireType) {
            case (1, 2): blobId = try r.readLengthDelimited()
            case (2, 0): size = try r.readVarint()
            case (3, 2): kind = String(decoding: try r.readLengthDelimited(), as: UTF8.self)
            case (4, 2): filename = String(decoding: try r.readLengthDelimited(), as: UTF8.self)
            case (5, 2): senderMemberPubkey = try r.readLengthDelimited()
            case (6, 2): senderDevicePubkey = try r.readLengthDelimited()
            case (7, 0): createdAt = try r.readVarint()
            case (8, 0): updatedAt = try r.readVarint()
            case (9, 0): deleted = try r.readVarint() != 0
            case (10, 2): groupId = try r.readLengthDelimited()
            case (11, 2): sessionId = try r.readLengthDelimited()
            case (12, 2): keyWraps.append(try BlobKeyWrapRecord(decoding: r.readLengthDelimited()))
            case (13, 2): signature = try r.readLengthDelimited()
            case (14, 2): actorMemberPubkey = try r.readLengthDelimited()
            case (15, 2): actorDevicePubkey = try r.readLengthDelimited()
            case (16, 0): library = try r.readVarint() != 0
            default: try r.skipField(wireType: tag.wireType)
            }
        }
    }

    /// The wall entry for a live photo announcement; nil for
    /// tombstones, non-photos and malformed blob ids.
    public var wallPhoto: NodeWallPhoto? {
        guard !deleted, kind == "photo", blobId.count == 32 else { return nil }
        return NodeWallPhoto(
            blob_id: blobId.twHex, created_at: createdAt,
            member_pubkey: senderMemberPubkey.twHex,
            kind: kind, filename: filename, size: size)
    }
}

public enum BlobAnnouncements {
    /// The record inside a type-165 envelope's bytes.
    public static func record(inEnvelopeBytes bytes: Data) throws -> BlobAnnouncementRecord {
        try BlobAnnouncementRecord(decoding: Envelope(decoding: bytes).payloadCiphertext)
    }

    /// Builds the signed type-165 envelope announcing `data` as a
    /// blob: blob id is SHA-256 of the exact bytes that will be
    /// PUT, `size` is their exact count, and a fresh blob key is
    /// wrapped for the sender's own device (the box requires a
    /// live announcement to carry wraps or a session reference;
    /// see `verify_blob_envelope` in blobs.rs). The record is
    /// signed by the DEVICE key over TWBLOB; the envelope is
    /// signed by the same key, header sender = actor device,
    /// header timestamp = the record's `updated_at`.
    public static func buildEnvelope(
        data: Data,
        kind: String = "file",
        filename: String = "",
        identity: TinyWebIdentity,
        now: UInt64 = UInt64(Date().timeIntervalSince1970)
    ) throws -> Data {
        let blobId = Digests.sha256(data)
        let blobKey = try SodiumKit.randomBytes(count: 32)
        let wrap = try SodiumKit.wrapKey(blobKey, recipientEd25519PublicKey: identity.device.publicKey)
        var record = BlobAnnouncementRecord(
            blobId: blobId,
            size: UInt64(data.count),
            kind: kind,
            filename: filename,
            senderMemberPubkey: identity.member.publicKey,
            senderDevicePubkey: identity.device.publicKey,
            createdAt: now,
            updatedAt: now,
            keyWraps: [BlobKeyWrapRecord(
                recipientMemberPubkey: identity.member.publicKey,
                recipientDevicePubkey: identity.device.publicKey,
                ephemeralPubkey: wrap.ephemeralPubkey,
                keyNonce: wrap.keyNonce,
                wrappedKey: wrap.wrappedKey)],
            actorMemberPubkey: identity.member.publicKey,
            actorDevicePubkey: identity.device.publicKey
        )
        record.signature = try SodiumKit.signDetached(
            message: Digests.blobDigest(record: record),
            secretKey: identity.device.secretKey
        )
        let payload = record.encoded()
        let header = EnvelopeHeader(
            version: 1,
            contentType: TinyWebContentType.blobAnnouncement,
            schemaVersion: 1,
            timestamp: record.updatedAt,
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

    /// Verifies a record's device signature over TWBLOB.
    public static func verify(_ record: BlobAnnouncementRecord) -> Bool {
        guard record.actorDevicePubkey.count == 32, record.signature.count == 64,
              let digest = try? Digests.blobDigest(record: record) else { return false }
        return SodiumKit.verifyDetached(
            signature: record.signature, message: digest,
            publicKey: record.actorDevicePubkey)
    }
}

/// Photo-comment record construction (content type 176), mirroring
/// the reaction envelope submit path: the JSON record is carried
/// in the clear and the envelope is signed by the DEVICE key.
public enum PhotoComments {
    /// Canonical JSON bytes for a comment payload (sorted keys):
    /// the one construction path for a payload — it computes the
    /// TWPHOTO digest and signs it with the identity's DEVICE key,
    /// so every payload carries all seven box-required fields.
    /// `createdAt` is the value `buildEnvelope` also uses for the
    /// envelope header timestamp.
    public static func encodePayload(
        photoBlobIdHex: String,
        text: String,
        commentId: Data,
        identity: TinyWebIdentity,
        createdAt: UInt64
    ) throws -> Data {
        let normalizedPhoto = photoBlobIdHex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let digest = try Digests.photoCommentDigest(
            photoBlobId: try TinyWebHex.decode(normalizedPhoto),
            commentId: commentId,
            actorMemberPubkey: identity.member.publicKey,
            actorDevicePubkey: identity.device.publicKey,
            createdAt: createdAt,
            text: text)
        let signature = try SodiumKit.signDetached(
            message: digest, secretKey: identity.device.secretKey)
        let payload = PhotoCommentPayload(
            photo: normalizedPhoto,
            text: text,
            comment_id: commentId.twHex,
            actor_member_pubkey: identity.memberPubkeyHex,
            actor_device_pubkey: identity.devicePubkeyHex,
            created_at: createdAt,
            signature: signature.twHex)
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
        let commentId = try SodiumKit.randomBytes(count: 16)
        let payload = try encodePayload(
            photoBlobIdHex: photoBlobIdHex, text: text,
            commentId: commentId, identity: identity, createdAt: now)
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
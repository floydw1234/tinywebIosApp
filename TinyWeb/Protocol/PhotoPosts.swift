import Foundation

/// JSON payload inside a photo-post envelope (content type
/// 184), exactly the seven fields the box requires:
/// `{"post_id":"<hex16>","blob_id":"<hex32>","caption":"<may be empty>",
/// "poster_member_pubkey":"<hex32>","poster_device_pubkey":"<hex32>",
/// "created_at":<u64>,"signature":"<hex64>"}`. Hex is lowercase;
/// keys are 64 chars, `post_id` 32, `signature` 128. The
/// signature is Ed25519 by the DEVICE key over
/// `Digests.photoPostDigest`. `post_id` is derived: the first
/// 16 bytes of SHA256("TWPOSTID\0" || blob_id raw).
public struct PhotoPostPayload: Codable, Equatable {
    public var post_id: String
    public var blob_id: String
    public var caption: String
    public var poster_member_pubkey: String
    public var poster_device_pubkey: String
    public var created_at: UInt64
    public var signature: String

    public init(
        post_id: String, blob_id: String, caption: String,
        poster_member_pubkey: String, poster_device_pubkey: String,
        created_at: UInt64, signature: String
    ) {
        self.post_id = post_id.lowercased()
        self.blob_id = blob_id.lowercased()
        self.caption = caption
        self.poster_member_pubkey = poster_member_pubkey.lowercased()
        self.poster_device_pubkey = poster_device_pubkey.lowercased()
        self.created_at = created_at
        self.signature = signature.lowercased()
    }
}

/// One photo post as `GET /photo-posts` returns it, newest first
/// (created_at desc, blob_id desc tie-break). Legacy photos have
/// a null `post_id` and an empty caption. Auxiliary fields decode
/// with defaults, so a missing aux key never fails the whole feed.
public struct NodePhotoPost: Codable, Equatable, Identifiable {
    public var post_id: String?
    public var blob_id: String
    public var caption: String
    public var poster_member_pubkey: String
    public var poster_device_pubkey: String
    public var created_at: UInt64
    public var blob_created_at: UInt64
    public var size: UInt64
    public var kind: String
    public var filename: String
    public var comment_count: Int

    public var id: String { blob_id }

    public init(
        blob_id: String, post_id: String? = nil, caption: String = "",
        poster_member_pubkey: String = "", poster_device_pubkey: String = "",
        created_at: UInt64 = 0, blob_created_at: UInt64 = 0, size: UInt64 = 0,
        kind: String = "photo", filename: String = "", comment_count: Int = 0
    ) {
        self.blob_id = blob_id
        self.post_id = post_id
        self.caption = caption
        self.poster_member_pubkey = poster_member_pubkey
        self.poster_device_pubkey = poster_device_pubkey
        self.created_at = created_at
        self.blob_created_at = blob_created_at
        self.size = size
        self.kind = kind
        self.filename = filename
        self.comment_count = comment_count
    }

    private enum CodingKeys: String, CodingKey {
        case post_id, blob_id, caption, poster_member_pubkey, poster_device_pubkey
        case created_at, blob_created_at, size, kind, filename, comment_count
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        post_id = try c.decodeIfPresent(String.self, forKey: .post_id) ?? nil
        blob_id = try c.decode(String.self, forKey: .blob_id)
        caption = try c.decodeIfPresent(String.self, forKey: .caption) ?? ""
        poster_member_pubkey = try c.decodeIfPresent(String.self, forKey: .poster_member_pubkey) ?? ""
        poster_device_pubkey = try c.decodeIfPresent(String.self, forKey: .poster_device_pubkey) ?? ""
        created_at = try c.decode(UInt64.self, forKey: .created_at)
        blob_created_at = try c.decodeIfPresent(UInt64.self, forKey: .blob_created_at) ?? 0
        size = try c.decodeIfPresent(UInt64.self, forKey: .size) ?? 0
        kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? "photo"
        filename = try c.decodeIfPresent(String.self, forKey: .filename) ?? ""
        comment_count = try c.decodeIfPresent(Int.self, forKey: .comment_count) ?? 0
    }
}

/// Photo-post record construction (content type 184): the JSON
/// record is carried in the clear and the envelope is signed by
/// the DEVICE key, mirroring the photo-comment path.
public enum PhotoPosts {
    /// The box's caption limit, mirrored here — the box owns the
    /// rule and this is its one mirror on the phone. On the box,
    /// `CAPTION` in `rust/src/photoposts.rs` is
    /// `Length::Bytes(2_000)`, `TextLimit::check` in
    /// `rust/src/content/mod.rs` judges the caption's UTF-8 byte
    /// count, and `parse_photo_post_payload` enforces it on the
    /// type-184 record; the box's refusal reads
    /// "That caption is too long." The wall checks this before
    /// sending anything, because the blob announcement that
    /// precedes the record already puts the photo on the wall.
    public static let captionByteLimit = 2_000
    public static let captionTooLongMessage = "That caption is too long."

    /// True when the box would accept this caption.
    public static func captionFits(_ caption: String) -> Bool {
        caption.utf8.count <= captionByteLimit
    }

    /// Canonical JSON bytes for a post payload (sorted keys):
    /// the one construction path for a payload — it derives the
    /// post id, computes the TWPOST digest and signs it with the
    /// identity's DEVICE key, so every payload carries all seven
    /// box-required fields. `createdAt` is the value
    /// `buildEnvelope` also uses for the envelope header timestamp.
    public static func encodePayload(
        photoBlobIdHex: String,
        caption: String,
        identity: TinyWebIdentity,
        createdAt: UInt64
    ) throws -> Data {
        let normalizedPhoto = photoBlobIdHex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let blobId = try TinyWebHex.decode(normalizedPhoto)
        let postId = Digests.derivedPhotoPostId(blobId: blobId)
        let digest = try Digests.photoPostDigest(
            blobId: blobId,
            postId: postId,
            posterMemberPubkey: identity.member.publicKey,
            posterDevicePubkey: identity.device.publicKey,
            createdAt: createdAt,
            caption: caption)
        let signature = try SodiumKit.signDetached(
            message: digest, secretKey: identity.device.secretKey)
        let payload = PhotoPostPayload(
            post_id: postId.twHex,
            blob_id: normalizedPhoto,
            caption: caption,
            poster_member_pubkey: identity.memberPubkeyHex,
            poster_device_pubkey: identity.devicePubkeyHex,
            created_at: createdAt,
            signature: signature.twHex)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(payload)
    }

    public static func decodePayload(_ data: Data) throws -> PhotoPostPayload {
        try JSONDecoder().decode(PhotoPostPayload.self, from: data)
    }

    public static func buildEnvelope(
        photoBlobIdHex: String,
        caption: String,
        identity: TinyWebIdentity,
        now: UInt64 = UInt64(Date().timeIntervalSince1970)
    ) throws -> Data {
        let payload = try encodePayload(
            photoBlobIdHex: photoBlobIdHex, caption: caption,
            identity: identity, createdAt: now)
        let header = EnvelopeHeader(
            version: 1,
            contentType: TinyWebContentType.photoPost,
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

    /// The JSON payload inside a photo-post envelope built locally.
    public static func payload(inEnvelopeBytes bytes: Data) throws -> PhotoPostPayload {
        try decodePayload(Envelope(decoding: bytes).payloadCiphertext)
    }

    /// Verifies a fetched post envelope's signature: the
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
}

/// Last-seen photo-wall marker for one family, kept on this
/// phone in `UserDefaults`: the (created_at, blob_id) of the
/// newest post when the user last opened the wall. Anything
/// strictly newer by another member counts as unseen.
public final class PhotoWallSeenStore {
    public let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public func key(familyId: String) -> String {
        "photos.seen.v1.\(familyId)"
    }

    public func marker(familyId: String) -> String? {
        defaults.string(forKey: key(familyId: familyId))
    }

    public func markSeen(familyId: String, marker: String) {
        defaults.set(marker, forKey: key(familyId: familyId))
    }

    public static func parseMarker(_ marker: String?) -> (createdAt: UInt64, blobId: String)? {
        guard let marker, let colon = marker.firstIndex(of: ":") else { return nil }
        guard let createdAt = UInt64(marker[..<colon]) else { return nil }
        let blobId = marker[marker.index(after: colon)...].lowercased()
        return (createdAt, blobId)
    }

    public static func markerString(for post: NodePhotoPost) -> String {
        "\(post.created_at):\(post.blob_id.lowercased())"
    }

    public static func unseenCount(
        posts: [NodePhotoPost], myMemberHex: String?, marker: String?
    ) -> Int {
        let parsed = parseMarker(marker)
        let mine = myMemberHex?.lowercased()
        return posts.filter { post in
            if let mine, post.poster_member_pubkey.lowercased() == mine {
                return false
            }
            guard let parsed else { return true }
            if post.created_at != parsed.createdAt {
                return post.created_at > parsed.createdAt
            }
            return post.blob_id.lowercased() > parsed.blobId
        }.count
    }
}

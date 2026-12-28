import Foundation
import CryptoKit

/// All TinyWeb signing digests: SHA-256 (CryptoKit) over
/// domain-separated concatenations with little-endian integers,
/// byte-identical to the TS reference in `webui/src/utils/`.
public enum DigestError: Error, Equatable {
    case invalidSenderPubkeyLength
    case invalidRecipientPubkeyLength
    case invalidMemberPubkeyLength
    case invalidDevicePubkeyLength
    case invalidBackupPubkeyLength
    case invalidCertHashLength
    case invalidNonceLength
    case invalidEnrollmentIdLength
    case invalidBlobIdLength
    case invalidGroupIdLength
    case invalidNeighborhoodIdLength
    case invalidIdLength(String)
    case invalidBrowserPubkeyLength
}

public enum Digests {
    public static func sha256(_ data: Data) -> Data {
        Data(SHA256.hash(data: data))
    }

    static func u32le(_ value: UInt32) -> Data {
        var v = value.littleEndian
        return Data(bytes: &v, count: 4)
    }

    static func u64le(_ value: UInt64) -> Data {
        var v = value.littleEndian
        return Data(bytes: &v, count: 8)
    }

    static func i64le(_ value: Int64) -> Data {
        var v = value.littleEndian
        return Data(bytes: &v, count: 8)
    }

    static func require32(_ data: Data, _ error: DigestError) throws {
        guard data.count == 32 else { throw error }
    }

    static func require16(_ data: Data, _ field: String) throws {
        guard data.count == 16 else { throw DigestError.invalidIdLength(field) }
    }

    static func requireEmptyOr16(_ data: Data, _ field: String) throws {
        guard data.isEmpty || data.count == 16 else { throw DigestError.invalidIdLength(field) }
    }

    static func concat(_ parts: [Data]) -> Data {
        var out = Data()
        out.reserveCapacity(parts.reduce(0) { $0 + $1.count })
        for part in parts { out.append(part) }
        return out
    }

    // MARK: - TWREQUEST (requestAuth.ts)

    /// SHA256("TWREQUEST\0" || method || path || query? || timestamp ||
    /// pubkey || nonce? || SHA256(body))
    /// Query is included ONLY if non-empty; timestamp is the decimal
    /// unix-seconds string; pubkey is the 32 raw member-key bytes;
    /// body is the exact request bytes (empty when there is no body).
    /// Path is the node path (no `/api` prefix). When `nonce` is
    /// non-nil (the client's 16 raw nonce bytes, sent hex-encoded as
    /// `X-Nonce`), it is inserted after the pubkey and before the
    /// body hash; when nil the digest is exactly the legacy one.
    public static func requestDigest(
        method: String,
        path: String,
        query: String,
        timestamp: String,
        memberPubkey: Data,
        body: Data = Data(),
        nonce: Data? = nil
    ) -> Data {
        var parts: [Data] = [Data("TWREQUEST\0".utf8)]
        parts.append(Data(method.utf8))
        parts.append(Data(path.utf8))
        if !query.isEmpty {
            parts.append(Data(query.utf8))
        }
        parts.append(Data(timestamp.utf8))
        parts.append(memberPubkey)
        if let nonce = nonce {
            parts.append(nonce)
        }
        parts.append(sha256(body))
        return sha256(concat(parts))
    }

    // MARK: - TWPHONE (rust devices/proof.rs)

    /// SHA256("TWPHONE\0" || request_digest || device_pubkey ||
    /// SHA256(dataset)), signed by the phone's own key: says which of
    /// a person's phones a signed request comes from. `dataset` is
    /// empty for the family's own box and `/d/<name>` for a
    /// neighborhood on it.
    public static func phoneProofDigest(
        requestDigest: Data, devicePubkey: Data, dataset: String
    ) -> Data {
        sha256(concat([
            Data("TWPHONE\0".utf8), requestDigest, devicePubkey, sha256(Data(dataset.utf8)),
        ]))
    }

    // MARK: - TWMESSAGE (message.ts)

    /// SHA256("TWMESSAGE\0" || u32le(version) || u64le(timestamp) ||
    /// sender || u32le(n_recipients) || recipients... ||
    /// u32le(group_id_len) || group_id? || SHA256(ciphertext))
    public static func messageDigest(header: MessageHeader, ciphertext: Data) throws -> Data {
        guard header.senderPubkey.count == 32 else { throw DigestError.invalidSenderPubkeyLength }
        var parts: [Data] = [Data("TWMESSAGE\0".utf8)]
        parts.append(u32le(header.version))
        parts.append(u64le(header.timestamp))
        parts.append(header.senderPubkey)
        parts.append(u32le(UInt32(header.recipientsPubkey.count)))
        for recipient in header.recipientsPubkey {
            guard recipient.count == 32 else { throw DigestError.invalidRecipientPubkeyLength }
            parts.append(recipient)
        }
        let groupId = header.groupId ?? Data()
        // The box caps group_id at MAX_GROUP_ID_BYTES = 64
        // (validation.rs) for message/client-request digests.
        guard groupId.count <= 64 else { throw DigestError.invalidGroupIdLength }
        parts.append(u32le(UInt32(groupId.count)))
        if !groupId.isEmpty { parts.append(groupId) }
        parts.append(sha256(ciphertext))
        return sha256(concat(parts))
    }

    // MARK: - TWENVELOPE (envelope.ts)

    /// Same layout as TWMESSAGE plus u32le(content_type) and
    /// u32le(schema_version) after version; domain "TWENVELOPE\0".
    public static func envelopeDigest(header: EnvelopeHeader, ciphertext: Data) throws -> Data {
        guard header.senderPubkey.count == 32 else { throw DigestError.invalidSenderPubkeyLength }
        var parts: [Data] = [Data("TWENVELOPE\0".utf8)]
        parts.append(u32le(header.version))
        parts.append(u32le(header.contentType))
        parts.append(u32le(header.schemaVersion))
        parts.append(u64le(header.timestamp))
        parts.append(header.senderPubkey)
        parts.append(u32le(UInt32(header.recipientsPubkey.count)))
        for recipient in header.recipientsPubkey {
            guard recipient.count == 32 else { throw DigestError.invalidRecipientPubkeyLength }
            parts.append(recipient)
        }
        let groupId = header.groupId ?? Data()
        parts.append(u32le(UInt32(groupId.count)))
        if !groupId.isEmpty { parts.append(groupId) }
        parts.append(sha256(ciphertext))
        return sha256(concat(parts))
    }

    // MARK: - TWDEVCERT / TWDEVREVOKE (deviceCert.ts)

    /// SHA256("TWDEVCERT\0" || member_pk || device_pk ||
    /// u64le(issued_at) || u64le(expires_at) || SHA256(utf8(label)))
    public static func deviceCertificateDigest(
        memberPubkey: Data,
        devicePubkey: Data,
        label: String,
        issuedAt: UInt64,
        expiresAt: UInt64
    ) throws -> Data {
        guard memberPubkey.count == 32 else { throw DigestError.invalidMemberPubkeyLength }
        guard devicePubkey.count == 32 else { throw DigestError.invalidDevicePubkeyLength }
        return sha256(concat([
            Data("TWDEVCERT\0".utf8),
            memberPubkey,
            devicePubkey,
            u64le(issuedAt),
            u64le(expiresAt),
            sha256(Data(label.utf8)),
        ]))
    }

    /// Convenience over a DeviceCertificate value (signature excluded).
    public static func deviceCertificateDigest(cert: DeviceCertificate) throws -> Data {
        try deviceCertificateDigest(
            memberPubkey: cert.memberPubkey,
            devicePubkey: cert.devicePubkey,
            label: cert.label,
            issuedAt: cert.issuedAt,
            expiresAt: cert.expiresAt
        )
    }

    /// SHA256("TWDEVREVOKE\0" || member_pk || device_pk ||
    /// u64le(revoked_at) || SHA256(utf8(reason))): the device being
    /// revoked and whose it is, not the founder's.
    public static func deviceRevocationDigest(
        memberPubkey: Data,
        devicePubkey: Data,
        revokedAt: UInt64,
        reason: String
    ) throws -> Data {
        guard memberPubkey.count == 32 else { throw DigestError.invalidMemberPubkeyLength }
        guard devicePubkey.count == 32 else { throw DigestError.invalidDevicePubkeyLength }
        return sha256(concat([
            Data("TWDEVREVOKE\0".utf8),
            memberPubkey,
            devicePubkey,
            u64le(revokedAt),
            sha256(Data(reason.utf8)),
        ]))
    }

    // MARK: - TWENROLLAPPROVE (enrollment approval)

    /// SHA256("TWENROLLAPPROVE\0" || member_pk || device_pk ||
    /// cert_hash || u64le(timestamp)) where member/device are the
    /// JOINING keys and cert_hash is SHA256(serialized device cert).
    public static func enrollmentApprovalDigest(
        memberPubkey: Data,
        devicePubkey: Data,
        certHash: Data,
        timestamp: UInt64
    ) throws -> Data {
        guard memberPubkey.count == 32 else { throw DigestError.invalidMemberPubkeyLength }
        guard devicePubkey.count == 32 else { throw DigestError.invalidDevicePubkeyLength }
        guard certHash.count == 32 else { throw DigestError.invalidCertHashLength }
        return sha256(concat([
            Data("TWENROLLAPPROVE\0".utf8),
            memberPubkey,
            devicePubkey,
            certHash,
            u64le(timestamp),
        ]))
    }

    /// SHA256("TWENROLLAPPROVE2\0" || member_pk || device_pk ||
    /// cert_hash || u64le(timestamp) || role_byte || sponsor_or_zero)
    /// where sponsor_or_zero is 32 zero bytes unless the role is
    /// fledgling and a sponsor member pubkey is bound.
    public static func enrollmentApprovalDigestV2(
        memberPubkey: Data,
        devicePubkey: Data,
        certHash: Data,
        timestamp: UInt64,
        roleByte: UInt8,
        sponsorOrZero: Data
    ) throws -> Data {
        guard memberPubkey.count == 32 else { throw DigestError.invalidMemberPubkeyLength }
        guard devicePubkey.count == 32 else { throw DigestError.invalidDevicePubkeyLength }
        guard certHash.count == 32 else { throw DigestError.invalidCertHashLength }
        guard sponsorOrZero.count == 32 else {
            throw DigestError.invalidIdLength("sponsor_or_zero")
        }
        return sha256(concat([
            Data("TWENROLLAPPROVE2\0".utf8),
            memberPubkey,
            devicePubkey,
            certHash,
            u64le(timestamp),
            Data([roleByte]),
            sponsorOrZero,
        ]))
    }

    // MARK: - TWBACKUPREG / TWBACKUPBLESS (backup keys, brief BK2)

    /// SHA256("TWBACKUPREG\0" || member_pk || backup_pk ||
    /// u64le(timestamp)). Signed with the MEMBER key when a
    /// backup key is registered (`POST /members/backup-key`).
    public static func backupRegistrationDigest(
        memberPubkey: Data,
        backupPubkey: Data,
        timestamp: UInt64
    ) throws -> Data {
        guard memberPubkey.count == 32 else { throw DigestError.invalidMemberPubkeyLength }
        guard backupPubkey.count == 32 else { throw DigestError.invalidBackupPubkeyLength }
        return sha256(concat([
            Data("TWBACKUPREG\0".utf8),
            memberPubkey,
            backupPubkey,
            u64le(timestamp),
        ]))
    }

    /// SHA256("TWBACKUPBLESS\0" || member_pk || device_pk ||
    /// SHA256(utf8(device_label)) || u64le(timestamp)). Signed
    /// with the BACKUP key when it blesses a new phone's device
    /// key (`POST /enroll/backup-approve`).
    public static func backupBlessingDigest(
        memberPubkey: Data,
        devicePubkey: Data,
        deviceLabel: String,
        timestamp: UInt64
    ) throws -> Data {
        guard memberPubkey.count == 32 else { throw DigestError.invalidMemberPubkeyLength }
        guard devicePubkey.count == 32 else { throw DigestError.invalidDevicePubkeyLength }
        return sha256(concat([
            Data("TWBACKUPBLESS\0".utf8),
            memberPubkey,
            devicePubkey,
            sha256(Data(deviceLabel.utf8)),
            u64le(timestamp),
        ]))
    }

    // MARK: - TWPRESENCE (Bluetooth presence proof, SETUP_API.md)

    /// SHA256("TWPRESENCE\0" || nonce_bytes || enrollment_id_bytes
    /// || parent_device_pubkey_bytes). `nonce_bytes` is the raw
    /// 32-byte challenge nonce; `enrollmentId` is the enrollment's
    /// canonical id — the 32-byte `code_hash`, SHA256 of the
    /// normalized (trimmed, lowercased) pairing-code ASCII bytes
    /// (see `Presence.enrollmentId(forPairingCode:)`); the parent
    /// key is the approving parent's 32-byte device public key.
    /// The JOINER device key signs this digest. Byte-identical to
    /// Rust `identity::presence_digest`.
    public static func presenceDigest(
        nonce: Data,
        enrollmentId: Data,
        parentDevicePubkey: Data
    ) throws -> Data {
        guard nonce.count == 32 else { throw DigestError.invalidNonceLength }
        guard enrollmentId.count == 32 else { throw DigestError.invalidEnrollmentIdLength }
        guard parentDevicePubkey.count == 32 else { throw DigestError.invalidDevicePubkeyLength }
        return sha256(concat([
            Data("TWPRESENCE\0".utf8),
            nonce,
            enrollmentId,
            parentDevicePubkey,
        ]))
    }

    // MARK: - TWEVENT (events.ts)

    /// SHA256("TWEVENT\0" || fields 1-15 in order): event_id raw,
    /// strings length-prefixed with u32le, i64le start/end, 1 byte
    /// all_day, created_by/actor_member/actor_device raw, u64le
    /// created_at/updated_at, 1 byte deleted. Signature excluded.
    public static func calendarEventDigest(event: CalendarEvent) throws -> Data {
        try require16(event.eventId, "event_id")
        try require32(event.createdBy, .invalidMemberPubkeyLength)
        try require32(event.actorMemberPubkey, .invalidMemberPubkeyLength)
        try require32(event.actorDevicePubkey, .invalidDevicePubkeyLength)
        var parts: [Data] = [Data("TWEVENT\0".utf8)]
        func lp(_ bytes: Data) {
            parts.append(u32le(UInt32(bytes.count)))
            parts.append(bytes)
        }
        parts.append(event.eventId)
        lp(Data(event.title.utf8))
        lp(Data(event.notes.utf8))
        lp(Data(event.location.utf8))
        parts.append(i64le(event.startUnix))
        parts.append(i64le(event.endUnix))
        lp(Data(event.timezone.utf8))
        parts.append(Data([event.allDay ? 1 : 0]))
        lp(Data(event.rrule.utf8))
        parts.append(event.createdBy)
        parts.append(event.actorMemberPubkey)
        parts.append(event.actorDevicePubkey)
        parts.append(u64le(event.createdAt))
        parts.append(u64le(event.updatedAt))
        parts.append(Data([event.deleted ? 1 : 0]))
        return sha256(concat(parts))
    }

    // MARK: - TWREACT (message reactions, content type 163)

    /// SHA256("TWREACT\0" || lp(target_id) || lp(context) ||
    /// lp(emoji) || removed(1 byte) || u64le(updated_at) ||
    /// actor_member_pubkey || actor_device_pubkey), where lp is a
    /// u32le length prefix + UTF-8 bytes. Signature excluded;
    /// signed with the actor DEVICE key.
    public static func reactionDigest(reaction: MessageReaction) throws -> Data {
        try reactionDigest(
            targetId: reaction.targetId, context: reaction.context,
            emoji: reaction.emoji, removed: reaction.removed,
            updatedAt: reaction.updatedAt,
            actorMemberPubkey: reaction.actorMemberPubkey,
            actorDevicePubkey: reaction.actorDevicePubkey
        )
    }

    public static func reactionDigest(
        targetId: String,
        context: String,
        emoji: String,
        removed: Bool,
        updatedAt: UInt64,
        actorMemberPubkey: Data,
        actorDevicePubkey: Data
    ) throws -> Data {
        try require32(actorMemberPubkey, .invalidMemberPubkeyLength)
        try require32(actorDevicePubkey, .invalidDevicePubkeyLength)
        var parts: [Data] = [Data("TWREACT\0".utf8)]
        func lp(_ string: String) {
            let bytes = Data(string.utf8)
            parts.append(u32le(UInt32(bytes.count)))
            parts.append(bytes)
        }
        lp(targetId)
        lp(context)
        lp(emoji)
        parts.append(Data([removed ? 1 : 0]))
        parts.append(u64le(updatedAt))
        parts.append(actorMemberPubkey)
        parts.append(actorDevicePubkey)
        return sha256(concat(parts))
    }

    // MARK: - TWMISS (missed-call notes, content type 172)

    /// SHA256("TWMISS\0" || call_id (16 raw bytes) ||
    /// caller_member_pubkey || caller_device_pubkey ||
    /// callee_member_pubkey || u64le(created_at) ||
    /// lp(voice_blob_id) || u64le(voice_duration_seconds) ||
    /// lp(voice_format utf8)), where lp is a u32le length
    /// prefix + bytes. Signature excluded; signed with the
    /// caller DEVICE key.
    public static func missedNoteDigest(note: MissedCallNote) throws -> Data {
        try require16(note.callId, "call_id")
        try require32(note.callerMemberPubkey, .invalidMemberPubkeyLength)
        try require32(note.callerDevicePubkey, .invalidDevicePubkeyLength)
        try require32(note.calleeMemberPubkey, .invalidMemberPubkeyLength)
        var parts: [Data] = [Data("TWMISS\0".utf8)]
        func lp(_ bytes: Data) {
            parts.append(u32le(UInt32(bytes.count)))
            parts.append(bytes)
        }
        parts.append(note.callId)
        parts.append(note.callerMemberPubkey)
        parts.append(note.callerDevicePubkey)
        parts.append(note.calleeMemberPubkey)
        parts.append(u64le(note.createdAt))
        lp(note.voiceBlobId)
        parts.append(u64le(note.voiceDurationSeconds))
        lp(Data(note.voiceFormat.utf8))
        return sha256(concat(parts))
    }

    // MARK: - TWBLOB (blob announcements, content type 165)

    /// SHA256("TWBLOB\0" || blob_id raw || u64le(size) ||
    /// lp(kind) || lp(filename) || sender_member || sender_device ||
    /// u64le(created_at) || u64le(updated_at) || deleted(1 byte) ||
    /// lp(group_id) || lp(session_id) || u32le(wrap count) ||
    /// per wrap (recipient_member || recipient_device ||
    /// ephemeral || key_nonce || lp(wrapped_key)) ||
    /// actor_member || actor_device || library(1 byte)),
    /// where lp is a u32le length prefix + bytes. Signature
    /// excluded; signed with the actor DEVICE key. Byte-identical
    /// to `blob_digest` in blobs.rs.
    public static func blobDigest(record: BlobAnnouncementRecord) throws -> Data {
        guard record.blobId.count == 32 else { throw DigestError.invalidBlobIdLength }
        guard record.senderMemberPubkey.count == 32 else { throw DigestError.invalidMemberPubkeyLength }
        guard record.senderDevicePubkey.count == 32 else { throw DigestError.invalidDevicePubkeyLength }
        guard record.actorMemberPubkey.count == 32 else { throw DigestError.invalidMemberPubkeyLength }
        guard record.actorDevicePubkey.count == 32 else { throw DigestError.invalidDevicePubkeyLength }
        guard record.groupId.isEmpty || record.groupId.count == 16 else { throw DigestError.invalidIdLength("group_id") }
        guard record.sessionId.isEmpty || record.sessionId.count == 16 else { throw DigestError.invalidIdLength("session_id") }
        var parts: [Data] = [Data("TWBLOB\0".utf8)]
        func lp(_ bytes: Data) {
            parts.append(u32le(UInt32(bytes.count)))
            parts.append(bytes)
        }
        parts.append(record.blobId)
        parts.append(u64le(record.size))
        lp(Data(record.kind.utf8))
        lp(Data(record.filename.utf8))
        parts.append(record.senderMemberPubkey)
        parts.append(record.senderDevicePubkey)
        parts.append(u64le(record.createdAt))
        parts.append(u64le(record.updatedAt))
        parts.append(Data([record.deleted ? 1 : 0]))
        lp(record.groupId)
        lp(record.sessionId)
        parts.append(u32le(UInt32(record.keyWraps.count)))
        for wrap in record.keyWraps {
            guard wrap.recipientMemberPubkey.count == 32 else { throw DigestError.invalidMemberPubkeyLength }
            guard wrap.recipientDevicePubkey.count == 32 else { throw DigestError.invalidDevicePubkeyLength }
            guard wrap.ephemeralPubkey.count == 32 else { throw DigestError.invalidDevicePubkeyLength }
            guard wrap.keyNonce.count == 24 else { throw DigestError.invalidNonceLength }
            parts.append(wrap.recipientMemberPubkey)
            parts.append(wrap.recipientDevicePubkey)
            parts.append(wrap.ephemeralPubkey)
            parts.append(wrap.keyNonce)
            lp(wrap.wrappedKey)
        }
        parts.append(record.actorMemberPubkey)
        parts.append(record.actorDevicePubkey)
        parts.append(Data([record.library ? 1 : 0]))
        return sha256(concat(parts))
    }

    // MARK: - TWGCALL (group-call notes, content type 173)

    /// SHA256("TWGCALL\0" || group_id || group_call_id ||
    /// lp(kind) || actor_member_pubkey ||
    /// actor_device_pubkey || u64le(created_at) ||
    /// u32le(participant_count) || u64le(duration_seconds)),
    /// where lp is a u32le length prefix + bytes. The count
    /// is a u32 in the digest (it is a u64 in the record).
    /// Signature excluded; signed with the actor DEVICE key.
    public static func groupCallDigest(note: GroupCallNoteRecord) throws -> Data {
        try require16(note.groupId, "group_id")
        try require16(note.groupCallId, "group_call_id")
        try require32(note.actorMemberPubkey, .invalidMemberPubkeyLength)
        try require32(note.actorDevicePubkey, .invalidDevicePubkeyLength)
        var parts: [Data] = [Data("TWGCALL\0".utf8)]
        func lp(_ bytes: Data) {
            parts.append(u32le(UInt32(bytes.count)))
            parts.append(bytes)
        }
        parts.append(note.groupId)
        parts.append(note.groupCallId)
        lp(Data(note.kind.utf8))
        parts.append(note.actorMemberPubkey)
        parts.append(note.actorDevicePubkey)
        parts.append(u64le(note.createdAt))
        parts.append(u32le(UInt32(note.participantCount)))
        parts.append(u64le(note.durationSeconds))
        return sha256(concat(parts))
    }

    // MARK: - TWGAME (game records, content type 174)

    /// SHA256("TWGAME\0" || game_id (16 raw bytes) ||
    /// u64le(seq) || lp(kind) || lp(game_kind) ||
    /// actor_member_pubkey || actor_device_pubkey ||
    /// u32le(player_count) || players... (raw 32 each) ||
    /// lp(payload) || u64le(created_at)), where lp is a u32le
    /// length prefix + bytes. Signature excluded; signed with
    /// the actor DEVICE key.
    public static func gameRecordDigest(record: GameRecord) throws -> Data {
        try require16(record.gameId, "game_id")
        try require32(record.actorMemberPubkey, .invalidMemberPubkeyLength)
        try require32(record.actorDevicePubkey, .invalidDevicePubkeyLength)
        for player in record.players { try require32(player, .invalidMemberPubkeyLength) }
        var parts: [Data] = [Data("TWGAME\0".utf8)]
        func lp(_ bytes: Data) {
            parts.append(u32le(UInt32(bytes.count)))
            parts.append(bytes)
        }
        parts.append(record.gameId)
        parts.append(u64le(record.seq))
        lp(Data(record.kind.utf8))
        lp(Data(record.gameKind.utf8))
        parts.append(record.actorMemberPubkey)
        parts.append(record.actorDevicePubkey)
        parts.append(u32le(UInt32(record.players.count)))
        for player in record.players { parts.append(player) }
        lp(record.payload)
        parts.append(u64le(record.createdAt))
        return sha256(concat(parts))
    }

    // MARK: - TWGCHAT (game chat, content type 175)

    /// SHA256("TWGCHAT\0" || game_id (16 raw bytes) ||
    /// chat_id (16 raw bytes) || actor_member_pubkey ||
    /// actor_device_pubkey || u64le(created_at) || lp(text
    /// utf8)). Signature excluded; signed with the actor
    /// DEVICE key.
    public static func gameChatDigest(chat: GameChat) throws -> Data {
        try require16(chat.gameId, "game_id")
        try require16(chat.chatId, "chat_id")
        try require32(chat.actorMemberPubkey, .invalidMemberPubkeyLength)
        try require32(chat.actorDevicePubkey, .invalidDevicePubkeyLength)
        var parts: [Data] = [Data("TWGCHAT\0".utf8)]
        parts.append(chat.gameId)
        parts.append(chat.chatId)
        parts.append(chat.actorMemberPubkey)
        parts.append(chat.actorDevicePubkey)
        parts.append(u64le(chat.createdAt))
        let text = Data(chat.text.utf8)
        parts.append(u32le(UInt32(text.count)))
        parts.append(text)
        return sha256(concat(parts))
    }

    // MARK: - TWLOC (member location, content type 164)

    static func f64le(_ value: Double) -> Data {
        var bits = value.bitPattern.littleEndian
        return Data(bytes: &bits, count: 8)
    }

    /// SHA256("TWLOC\0" || f64le(latitude) || f64le(longitude) ||
    /// f64le(accuracy) || u64le(updated_at) || actor_member_pubkey
    /// || actor_device_pubkey || sharing_off(1 byte)). No length
    /// prefixes anywhere. Signature excluded; signed with the
    /// actor DEVICE key.
    public static func locationDigest(location: MemberLocation) throws -> Data {
        try locationDigest(
            latitude: location.latitude, longitude: location.longitude,
            accuracy: location.accuracy, updatedAt: location.updatedAt,
            actorMemberPubkey: location.actorMemberPubkey,
            actorDevicePubkey: location.actorDevicePubkey,
            sharingOff: location.sharingOff
        )
    }

    public static func locationDigest(
        latitude: Double,
        longitude: Double,
        accuracy: Double,
        updatedAt: UInt64,
        actorMemberPubkey: Data,
        actorDevicePubkey: Data,
        sharingOff: Bool
    ) throws -> Data {
        try require32(actorMemberPubkey, .invalidMemberPubkeyLength)
        try require32(actorDevicePubkey, .invalidDevicePubkeyLength)
        return sha256(concat([
            Data("TWLOC\0".utf8),
            f64le(latitude),
            f64le(longitude),
            f64le(accuracy),
            u64le(updatedAt),
            actorMemberPubkey,
            actorDevicePubkey,
            Data([sharingOff ? 1 : 0]),
        ]))
    }

    // MARK: - TWPROG (watch progress, content type 167)

    /// SHA256("TWPROG\0" || item_id raw || u64le(position_seconds)
    /// || watched(1 byte) || u64le(updated_at) ||
    /// actor_member_pubkey || actor_device_pubkey). No length
    /// prefixes anywhere. Signature excluded; signed with the
    /// actor DEVICE key.
    public static func watchProgressDigest(progress: WatchProgress) throws -> Data {
        try watchProgressDigest(
            itemId: progress.itemId,
            positionSeconds: progress.positionSeconds,
            watched: progress.watched,
            updatedAt: progress.updatedAt,
            actorMemberPubkey: progress.actorMemberPubkey,
            actorDevicePubkey: progress.actorDevicePubkey
        )
    }

    public static func watchProgressDigest(
        itemId: Data,
        positionSeconds: UInt64,
        watched: Bool,
        updatedAt: UInt64,
        actorMemberPubkey: Data,
        actorDevicePubkey: Data
    ) throws -> Data {
        try require16(itemId, "item_id")
        try require32(actorMemberPubkey, .invalidMemberPubkeyLength)
        try require32(actorDevicePubkey, .invalidDevicePubkeyLength)
        return sha256(concat([
            Data("TWPROG\0".utf8),
            itemId,
            u64le(positionSeconds),
            Data([watched ? 1 : 0]),
            u64le(updatedAt),
            actorMemberPubkey,
            actorDevicePubkey,
        ]))
    }

    // MARK: - TWCALL (call signal, content type 168)

    /// SHA256("TWCALL\0" || call_id raw || kind lp ||
    /// from_member raw || from_device raw || to_member raw ||
    /// to_device raw || media_fingerprint lp || payload lp ||
    /// created_at u64LE), lp = u32LE length + bytes. Signature
    /// excluded; signed with the FROM device key.
    public static func callSignalDigest(signal: CallSignal) throws -> Data {
        try callSignalDigest(
            callId: signal.callId, kind: signal.kind,
            fromMemberPubkey: signal.fromMemberPubkey,
            fromDevicePubkey: signal.fromDevicePubkey,
            toMemberPubkey: signal.toMemberPubkey,
            toDevicePubkey: signal.toDevicePubkey,
            mediaFingerprint: signal.mediaFingerprint,
            payload: signal.payload, createdAt: signal.createdAt
        )
    }

    public static func callSignalDigest(
        callId: Data,
        kind: String,
        fromMemberPubkey: Data,
        fromDevicePubkey: Data,
        toMemberPubkey: Data,
        toDevicePubkey: Data,
        mediaFingerprint: String,
        payload: String,
        createdAt: UInt64
    ) throws -> Data {
        try require16(callId, "call_id")
        try require32(fromMemberPubkey, .invalidMemberPubkeyLength)
        try require32(fromDevicePubkey, .invalidDevicePubkeyLength)
        try require32(toMemberPubkey, .invalidMemberPubkeyLength)
        try require32(toDevicePubkey, .invalidDevicePubkeyLength)
        var parts: [Data] = [Data("TWCALL\0".utf8)]
        func lp(_ bytes: Data) {
            parts.append(u32le(UInt32(bytes.count)))
            parts.append(bytes)
        }
        parts.append(callId)
        lp(Data(kind.utf8))
        parts.append(fromMemberPubkey)
        parts.append(fromDevicePubkey)
        parts.append(toMemberPubkey)
        parts.append(toDevicePubkey)
        lp(Data(mediaFingerprint.utf8))
        lp(Data(payload.utf8))
        parts.append(u64le(createdAt))
        return sha256(concat(parts))
    }

    // MARK: - TWTV / TWSEAT / TWCHAT (living-room TV, types 169-171)

    /// SHA256("TWTV\0" || item_id raw || status lp ||
    /// position_seconds u64LE || stamped_at u64LE ||
    /// remote_member raw || remote_device raw || session_id raw ||
    /// updated_at u64LE || actor_member raw || actor_device raw ||
    /// playback_rate f64LE (0/absent = 1.0)).
    public static func tvStateDigest(state: TvState) throws -> Data {
        try tvStateDigest(
            itemId: state.itemId, status: state.status,
            positionSeconds: state.positionSeconds, stampedAt: state.stampedAt,
            remoteMemberPubkey: state.remoteMemberPubkey, remoteDevicePubkey: state.remoteDevicePubkey,
            sessionId: state.sessionId, updatedAt: state.updatedAt,
            actorMemberPubkey: state.actorMemberPubkey, actorDevicePubkey: state.actorDevicePubkey,
            playbackRate: state.playbackRate
        )
    }

    public static func tvStateDigest(
        itemId: Data, status: String, positionSeconds: UInt64, stampedAt: UInt64,
        remoteMemberPubkey: Data, remoteDevicePubkey: Data, sessionId: Data,
        updatedAt: UInt64, actorMemberPubkey: Data, actorDevicePubkey: Data,
        playbackRate: Double = 0
    ) throws -> Data {
        try requireEmptyOr16(itemId, "item_id")
        try requireEmptyOr16(sessionId, "session_id")
        try require32(actorMemberPubkey, .invalidMemberPubkeyLength)
        try require32(actorDevicePubkey, .invalidDevicePubkeyLength)
        var parts: [Data] = [Data("TWTV\0".utf8)]
        func lp(_ bytes: Data) {
            parts.append(u32le(UInt32(bytes.count)))
            parts.append(bytes)
        }
        parts.append(itemId)
        lp(Data(status.utf8))
        parts.append(u64le(positionSeconds))
        parts.append(u64le(stampedAt))
        parts.append(remoteMemberPubkey)
        parts.append(remoteDevicePubkey)
        parts.append(sessionId)
        parts.append(u64le(updatedAt))
        parts.append(actorMemberPubkey)
        parts.append(actorDevicePubkey)
        parts.append(f64le(TV.playbackRateEffective(playbackRate)))
        return sha256(concat(parts))
    }

    /// SHA256("TWSEAT\0" || session raw || seated 1 byte ||
    /// updated_at u64LE || member raw || device raw).
    public static func couchSeatDigest(seat: CouchSeat) throws -> Data {
        try couchSeatDigest(
            sessionId: seat.sessionId, seated: seat.seated, updatedAt: seat.updatedAt,
            actorMemberPubkey: seat.actorMemberPubkey, actorDevicePubkey: seat.actorDevicePubkey
        )
    }

    public static func couchSeatDigest(
        sessionId: Data, seated: Bool, updatedAt: UInt64,
        actorMemberPubkey: Data, actorDevicePubkey: Data
    ) throws -> Data {
        try require16(sessionId, "session_id")
        try require32(actorMemberPubkey, .invalidMemberPubkeyLength)
        try require32(actorDevicePubkey, .invalidDevicePubkeyLength)
        return sha256(concat([
            Data("TWSEAT\0".utf8),
            sessionId,
            Data([seated ? 1 : 0]),
            u64le(updatedAt),
            actorMemberPubkey,
            actorDevicePubkey,
        ]))
    }

    /// SHA256("TWCHAT\0" || session raw || message_id raw ||
    /// kind lp || text lp || created_at u64LE || member raw || device raw).
    public static func couchChatDigest(chat: CouchChat) throws -> Data {
        try couchChatDigest(
            sessionId: chat.sessionId, messageId: chat.messageId, kind: chat.kind,
            text: chat.text, createdAt: chat.createdAt,
            actorMemberPubkey: chat.actorMemberPubkey, actorDevicePubkey: chat.actorDevicePubkey
        )
    }

    public static func couchChatDigest(
        sessionId: Data, messageId: Data, kind: String, text: String, createdAt: UInt64,
        actorMemberPubkey: Data, actorDevicePubkey: Data
    ) throws -> Data {
        try require16(sessionId, "session_id")
        try require16(messageId, "message_id")
        try require32(actorMemberPubkey, .invalidMemberPubkeyLength)
        try require32(actorDevicePubkey, .invalidDevicePubkeyLength)
        var parts: [Data] = [Data("TWCHAT\0".utf8)]
        func lp(_ bytes: Data) {
            parts.append(u32le(UInt32(bytes.count)))
            parts.append(bytes)
        }
        parts.append(sessionId)
        parts.append(messageId)
        lp(Data(kind.utf8))
        lp(Data(text.utf8))
        parts.append(u64le(createdAt))
        parts.append(actorMemberPubkey)
        parts.append(actorDevicePubkey)
        return sha256(concat(parts))
    }

    // MARK: - TWLOBBYP / TWLOBBYS (game-room voice lobby, types 177/178)

    /// SHA256("TWLOBBYP\0" || lp(room) || lp(action) ||
    /// u64le(ts) || actor_member_pubkey || actor_device_pubkey),
    /// where lp is a u32le length prefix + UTF-8 bytes. Signature
    /// excluded; signed with the actor DEVICE key. Byte-identical
    /// to `lobby_presence_digest` in lobby.rs.
    public static func lobbyPresenceDigest(
        room: String,
        action: String,
        ts: UInt64,
        actorMemberPubkey: Data,
        actorDevicePubkey: Data
    ) throws -> Data {
        try require32(actorMemberPubkey, .invalidMemberPubkeyLength)
        try require32(actorDevicePubkey, .invalidDevicePubkeyLength)
        var parts: [Data] = [Data("TWLOBBYP\0".utf8)]
        func lp(_ string: String) {
            let bytes = Data(string.utf8)
            parts.append(u32le(UInt32(bytes.count)))
            parts.append(bytes)
        }
        lp(room)
        lp(action)
        parts.append(u64le(ts))
        parts.append(actorMemberPubkey)
        parts.append(actorDevicePubkey)
        return sha256(concat(parts))
    }

    /// SHA256("TWLOBBYS\0" || lp(room) || to_device_pubkey ||
    /// to_member_pubkey || lp(kind) || lp(data) || u64le(ts) ||
    /// from_member_pubkey || from_device_pubkey), where lp is a
    /// u32le length prefix + UTF-8 bytes. Signature excluded;
    /// signed with the FROM device key. Byte-identical to
    /// `lobby_signal_digest` in lobby.rs.
    public static func lobbySignalDigest(
        room: String,
        toDevicePubkey: Data,
        toMemberPubkey: Data,
        kind: String,
        data: String,
        ts: UInt64,
        fromMemberPubkey: Data,
        fromDevicePubkey: Data
    ) throws -> Data {
        try require32(toDevicePubkey, .invalidDevicePubkeyLength)
        try require32(toMemberPubkey, .invalidMemberPubkeyLength)
        try require32(fromMemberPubkey, .invalidMemberPubkeyLength)
        try require32(fromDevicePubkey, .invalidDevicePubkeyLength)
        var parts: [Data] = [Data("TWLOBBYS\0".utf8)]
        func lp(_ string: String) {
            let bytes = Data(string.utf8)
            parts.append(u32le(UInt32(bytes.count)))
            parts.append(bytes)
        }
        lp(room)
        parts.append(toDevicePubkey)
        parts.append(toMemberPubkey)
        lp(kind)
        lp(data)
        parts.append(u64le(ts))
        parts.append(fromMemberPubkey)
        parts.append(fromDevicePubkey)
        return sha256(concat(parts))
    }

    // MARK: - TWPHOTO (photo comments, content type 176)

    /// SHA256("TWPHOTO\0" || photo_blob_id (32 raw) ||
    /// comment_id (16 raw) || actor_member_pubkey (32 raw) ||
    /// actor_device_pubkey (32 raw) || u64le(created_at) ||
    /// lp(text)), where lp is a u32le length prefix + the string's
    /// UTF-8 bytes. Signature excluded; signed with the actor
    /// DEVICE key. Byte-identical to `photo_comment_digest` in
    /// photocomments.rs.
    public static func photoCommentDigest(
        photoBlobId: Data,
        commentId: Data,
        actorMemberPubkey: Data,
        actorDevicePubkey: Data,
        createdAt: UInt64,
        text: String
    ) throws -> Data {
        guard photoBlobId.count == 32 else { throw DigestError.invalidBlobIdLength }
        try require16(commentId, "comment_id")
        try require32(actorMemberPubkey, .invalidMemberPubkeyLength)
        try require32(actorDevicePubkey, .invalidDevicePubkeyLength)
        var parts: [Data] = [Data("TWPHOTO\0".utf8)]
        parts.append(photoBlobId)
        parts.append(commentId)
        parts.append(actorMemberPubkey)
        parts.append(actorDevicePubkey)
        parts.append(u64le(createdAt))
        let textBytes = Data(text.utf8)
        parts.append(u32le(UInt32(textBytes.count)))
        parts.append(textBytes)
        return sha256(concat(parts))
    }

    // MARK: - TWPOST (photo posts, content type 184)

    /// SHA256("TWPOST\0" || blob_id raw || post_id raw ||
    /// poster_member raw || poster_device raw || created_at u64 LE
    /// || caption lp (u32 LE len + UTF-8)), signed by poster's DEVICE key.
    public static func photoPostDigest(blobId: Data, postId: Data,
                                       posterMemberPubkey: Data, posterDevicePubkey: Data,
                                       createdAt: UInt64, caption: String) throws -> Data {
        guard blobId.count == 32 else { throw DigestError.invalidBlobIdLength }
        try require16(postId, "post_id")
        try require32(posterMemberPubkey, .invalidMemberPubkeyLength)
        try require32(posterDevicePubkey, .invalidDevicePubkeyLength)
        var parts: [Data] = [Data("TWPOST\0".utf8)]
        parts.append(blobId)
        parts.append(postId)
        parts.append(posterMemberPubkey)
        parts.append(posterDevicePubkey)
        parts.append(u64le(createdAt))
        let captionBytes = Data(caption.utf8)
        parts.append(u32le(UInt32(captionBytes.count)))
        parts.append(captionBytes)
        return sha256(concat(parts))
    }

    /// First 16 bytes of SHA256("TWPOSTID\0" || blob_id raw); blobId is the 32-byte blob id.
    public static func derivedPhotoPostId(blobId: Data) -> Data {
        sha256(concat([Data("TWPOSTID\0".utf8), blobId])).prefix(16)
    }

    // MARK: - TWGROUPSHARE (groupSession.ts groupShareDigest)

    /// SHA256("TWGROUPSHARE\0" || group_id || session_id ||
    /// sender_member || sender_device || recipient_member ||
    /// recipient_device || u64le(created_at) || wrapped_key_hash)
    /// No length prefixes — fixed-size fields raw, in this order.
    public static func groupShareDigest(
        groupId: Data,
        sessionId: Data,
        senderMemberPubkey: Data,
        senderDevicePubkey: Data,
        recipientMemberPubkey: Data,
        recipientDevicePubkey: Data,
        createdAt: UInt64,
        wrappedKeyHash: Data
    ) throws -> Data {
        try require16(groupId, "group_id")
        try require16(sessionId, "session_id")
        try require32(senderMemberPubkey, .invalidMemberPubkeyLength)
        try require32(senderDevicePubkey, .invalidDevicePubkeyLength)
        try require32(recipientMemberPubkey, .invalidMemberPubkeyLength)
        try require32(recipientDevicePubkey, .invalidDevicePubkeyLength)
        try require32(wrappedKeyHash, .invalidCertHashLength)
        return sha256(concat([
            Data("TWGROUPSHARE\0".utf8),
            groupId,
            sessionId,
            senderMemberPubkey,
            senderDevicePubkey,
            recipientMemberPubkey,
            recipientDevicePubkey,
            u64le(createdAt),
            wrappedKeyHash,
        ]))
    }

    /// Convenience over a GroupKeyShare value (signature excluded).
    public static func groupShareDigest(share: GroupKeyShare) throws -> Data {
        try groupShareDigest(
            groupId: share.groupId,
            sessionId: share.sessionId,
            senderMemberPubkey: share.senderMemberPubkey,
            senderDevicePubkey: share.senderDevicePubkey,
            recipientMemberPubkey: share.recipientMemberPubkey,
            recipientDevicePubkey: share.recipientDevicePubkey,
            createdAt: share.createdAt,
            wrappedKeyHash: share.wrappedKeyHash
        )
    }

    // MARK: - Neighborhood founding (identity.rs)
    //
    // `id` is the neighborhood's own: 32 random bytes picked by the phone
    // that founds it; `family_id` the family's, picked once by its
    // founder's phone. Approvals name both by id, never by name: names
    // may change. The household founder key says who speaks for the
    // family.

    /// `SHA256("TWFAMILYID\0" || household_founder (32) ||
    /// family_id (32) || created_at (u64 LE))`: the family's founder
    /// vouches for the family's own id, 32 random bytes its phone picks
    /// once.
    public static func familyIdDigest(
        householdFounderPubkey: Data,
        familyId: Data,
        createdAt: UInt64
    ) throws -> Data {
        try require32(householdFounderPubkey, .invalidMemberPubkeyLength)
        try require32(familyId, .invalidNeighborhoodIdLength)
        return sha256(concat([
            Data("TWFAMILYID\0".utf8),
            householdFounderPubkey,
            familyId,
            u64le(createdAt),
        ]))
    }

    /// `SHA256("TWCLANFOUND\0" || neighborhood_founder (32) ||
    /// id (32) || founded_at (u64 LE))`. The name is not signed: it may
    /// change, and the id says which neighborhood this is.
    public static func clanFoundingDigest(
        neighborhoodFounderPubkey: Data,
        neighborhoodId: Data,
        foundedAt: UInt64
    ) throws -> Data {
        try require32(neighborhoodFounderPubkey, .invalidMemberPubkeyLength)
        try require32(neighborhoodId, .invalidNeighborhoodIdLength)
        return sha256(concat([
            Data("TWCLANFOUND\0".utf8),
            neighborhoodFounderPubkey,
            neighborhoodId,
            u64le(foundedAt),
        ]))
    }

    /// `SHA256("TWNBHADMIT\0" || nf (32) || id (32) || hf (32) ||
    /// family_id (32) || admitted_at (u64 LE))`
    public static func neighborhoodAdmitDigest(
        neighborhoodFounderPubkey: Data,
        neighborhoodId: Data,
        householdFounderPubkey: Data,
        familyId: Data,
        admittedAt: UInt64
    ) throws -> Data {
        try require32(neighborhoodFounderPubkey, .invalidMemberPubkeyLength)
        try require32(neighborhoodId, .invalidNeighborhoodIdLength)
        try require32(householdFounderPubkey, .invalidMemberPubkeyLength)
        try require32(familyId, .invalidNeighborhoodIdLength)
        return sha256(concat([
            Data("TWNBHADMIT\0".utf8),
            neighborhoodFounderPubkey,
            neighborhoodId,
            householdFounderPubkey,
            familyId,
            u64le(admittedAt),
        ]))
    }

    /// `SHA256("TWNBHACCEPT\0" || nf (32) || id (32) || hf (32) ||
    /// family_id (32) || box_node (32) || accepted_at (u64 LE))`. It
    /// names the box the family lives on, so every other box of the
    /// neighborhood can check which one speaks for this family.
    public static func neighborhoodAcceptDigest(
        neighborhoodFounderPubkey: Data,
        neighborhoodId: Data,
        householdFounderPubkey: Data,
        familyId: Data,
        boxNodePubkey: Data,
        acceptedAt: UInt64
    ) throws -> Data {
        try require32(neighborhoodFounderPubkey, .invalidMemberPubkeyLength)
        try require32(neighborhoodId, .invalidNeighborhoodIdLength)
        try require32(householdFounderPubkey, .invalidMemberPubkeyLength)
        try require32(familyId, .invalidNeighborhoodIdLength)
        try require32(boxNodePubkey, .invalidMemberPubkeyLength)
        return sha256(concat([
            Data("TWNBHACCEPT\0".utf8),
            neighborhoodFounderPubkey,
            neighborhoodId,
            householdFounderPubkey,
            familyId,
            boxNodePubkey,
            u64le(acceptedAt),
        ]))
    }

    /// `SHA256("TWNBHREMOVE\0" || nf (32) || id (32) || hf (32) ||
    /// removed_at (u64 LE))`
    public static func neighborhoodRemoveDigest(
        neighborhoodFounderPubkey: Data,
        neighborhoodId: Data,
        householdFounderPubkey: Data,
        removedAt: UInt64
    ) throws -> Data {
        try require32(neighborhoodFounderPubkey, .invalidMemberPubkeyLength)
        try require32(neighborhoodId, .invalidNeighborhoodIdLength)
        try require32(householdFounderPubkey, .invalidMemberPubkeyLength)
        return sha256(concat([
            Data("TWNBHREMOVE\0".utf8),
            neighborhoodFounderPubkey,
            neighborhoodId,
            householdFounderPubkey,
            u64le(removedAt),
        ]))
    }

    /// `SHA256("TWNBHWITHDR\0" || nf (32) || id (32) || hf (32) ||
    /// removed_at (u64 LE))`
    public static func neighborhoodWithdrawDigest(
        neighborhoodFounderPubkey: Data,
        neighborhoodId: Data,
        householdFounderPubkey: Data,
        removedAt: UInt64
    ) throws -> Data {
        try require32(neighborhoodFounderPubkey, .invalidMemberPubkeyLength)
        try require32(neighborhoodId, .invalidNeighborhoodIdLength)
        try require32(householdFounderPubkey, .invalidMemberPubkeyLength)
        return sha256(concat([
            Data("TWNBHWITHDR\0".utf8),
            neighborhoodFounderPubkey,
            neighborhoodId,
            householdFounderPubkey,
            u64le(removedAt),
        ]))
    }

    /// `SHA256("TWNBHINVITE\0" || nf (32) || neighborhood_id (32) ||
    /// invite_id (16) || expires_at (u64 LE))`: the founder's own
    /// invitation, delivered box to box.
    public static func neighborhoodInviteDigest(
        neighborhoodFounderPubkey: Data,
        neighborhoodId: Data,
        inviteId: Data,
        expiresAt: UInt64
    ) throws -> Data {
        try require32(neighborhoodFounderPubkey, .invalidMemberPubkeyLength)
        try require32(neighborhoodId, .invalidNeighborhoodIdLength)
        guard inviteId.count == 16 else { throw DigestError.invalidIdLength("invite_id") }
        return sha256(concat([
            Data("TWNBHINVITE\0".utf8),
            neighborhoodFounderPubkey,
            neighborhoodId,
            inviteId,
            u64le(expiresAt),
        ]))
    }

    /// `SHA256("TWNBHDECLIN\0" || nf (32) || hf (32) ||
    /// SHA256(invite_id) || declined_at (u64 LE))`
    public static func neighborhoodDeclineDigest(
        neighborhoodFounderPubkey: Data,
        householdFounderPubkey: Data,
        inviteId: String,
        declinedAt: UInt64
    ) throws -> Data {
        try require32(neighborhoodFounderPubkey, .invalidMemberPubkeyLength)
        try require32(householdFounderPubkey, .invalidMemberPubkeyLength)
        return sha256(concat([
            Data("TWNBHDECLIN\0".utf8),
            neighborhoodFounderPubkey,
            householdFounderPubkey,
            sha256(Data(inviteId.utf8)),
            u64le(declinedAt),
        ]))
    }

    /// `SHA256("TWVISITKNOCK\0" || visitor (32) || visitor_household_founder (32) ||
    /// host_household_founder (32) || knocked_at (u64 LE))`
    public static func neighborhoodVisitKnockDigest(
        visitor: Data,
        visitorHouseholdFounder: Data,
        hostHouseholdFounder: Data,
        knockedAt: UInt64
    ) throws -> Data {
        try require32(visitor, .invalidMemberPubkeyLength)
        try require32(visitorHouseholdFounder, .invalidMemberPubkeyLength)
        try require32(hostHouseholdFounder, .invalidMemberPubkeyLength)
        return sha256(concat([
            Data("TWVISITKNOCK\0".utf8),
            visitor,
            visitorHouseholdFounder,
            hostHouseholdFounder,
            u64le(knockedAt),
        ]))
    }

    /// `SHA256("TWVISITADMIT\0" || SHA256(visit_id) || visitor (32) ||
    /// host_household_founder (32) || admitted_at (u64 LE) ||
    /// expires_at (u64 LE, 0 when none))`
    public static func neighborhoodVisitAdmitDigest(
        visitId: String,
        visitor: Data,
        hostHouseholdFounder: Data,
        admittedAt: UInt64,
        expiresAt: UInt64?
    ) throws -> Data {
        try require32(visitor, .invalidMemberPubkeyLength)
        try require32(hostHouseholdFounder, .invalidMemberPubkeyLength)
        return sha256(concat([
            Data("TWVISITADMIT\0".utf8),
            sha256(Data(visitId.utf8)),
            visitor,
            hostHouseholdFounder,
            u64le(admittedAt),
            u64le(expiresAt ?? 0),
        ]))
    }
}

/// Group sender-session ratchet primitives, byte mirrors of
/// `groupSession.ts` / Rust `sessions.rs`. The full session state
/// machine is SWP2; these pure functions are what the KAT pins.
public enum Ratchet {
    /// message_key(i) = SHA256("TWMESSAGEKEY\0" || chain(i))
    public static func messageKey(chainKey: Data) -> Data {
        Digests.sha256(Digests.concat([Data("TWMESSAGEKEY\0".utf8), chainKey]))
    }

    /// chain(i+1) = SHA256("TWCHAINKEY\0" || chain(i)); chain(0) is the root.
    public static func nextChainKey(chainKey: Data) -> Data {
        Digests.sha256(Digests.concat([Data("TWCHAINKEY\0".utf8), chainKey]))
    }

    /// nonce(i) = SHA256("TWMSGNONCE\0" || message_key(i))[0..<24]
    public static func messageNonce(messageKey: Data) -> Data {
        Digests.sha256(Digests.concat([Data("TWMSGNONCE\0".utf8), messageKey])).prefix(24)
    }

    /// aad = "TWGROUPMSG\0" || group_id(16) || session_id(16) ||
    /// u64le(index) || sender_member_pubkey(32)
    public static func groupMessageAAD(
        groupId: Data,
        sessionId: Data,
        index: UInt64,
        senderMemberPubkey: Data
    ) -> Data {
        Digests.concat([
            Data("TWGROUPMSG\0".utf8),
            groupId,
            sessionId,
            Digests.u64le(index),
            senderMemberPubkey,
        ])
    }
}

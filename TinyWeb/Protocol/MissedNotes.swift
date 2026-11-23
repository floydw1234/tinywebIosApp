import Foundation

/// One missed-call note as `GET /missed-notes` returns it
/// (only notes addressed to me ever come back, newest first).
public struct NodeMissedNote: Codable, Equatable {
    public var call_id: String // hex, 16 bytes
    public var caller_member_pubkey: String // hex
    public var caller_device_pubkey: String // hex
    public var callee_member_pubkey: String // hex
    public var created_at: UInt64
    public var voice_blob_id: String // hex; "" for a plain note
    public var voice_duration_seconds: UInt64
    public var voice_format: String // "m4a"; "" for a plain note

    public init(
        call_id: String, caller_member_pubkey: String, caller_device_pubkey: String,
        callee_member_pubkey: String, created_at: UInt64, voice_blob_id: String,
        voice_duration_seconds: UInt64, voice_format: String
    ) {
        self.call_id = call_id
        self.caller_member_pubkey = caller_member_pubkey
        self.caller_device_pubkey = caller_device_pubkey
        self.callee_member_pubkey = callee_member_pubkey
        self.created_at = created_at
        self.voice_blob_id = voice_blob_id
        self.voice_duration_seconds = voice_duration_seconds
        self.voice_format = voice_format
    }

    public var hasVoice: Bool { !voice_blob_id.isEmpty }
}

/// Missed-call note construction (content type 172), mirroring
/// the reaction envelope: the record is signed by the DEVICE
/// key over TWMISS and carried in the clear.
public enum MissedNotes {
    public static func buildEnvelope(
        callId: Data,
        calleeMemberPubkey: Data,
        voiceBlobId: Data = Data(),
        voiceDurationSeconds: UInt64 = 0,
        voiceFormat: String = "",
        identity: TinyWebIdentity,
        now: UInt64 = UInt64(Date().timeIntervalSince1970)
    ) throws -> Data {
        var record = MissedCallNote(
            callId: callId,
            callerMemberPubkey: identity.member.publicKey,
            callerDevicePubkey: identity.device.publicKey,
            calleeMemberPubkey: calleeMemberPubkey,
            createdAt: now,
            voiceBlobId: voiceBlobId,
            voiceDurationSeconds: voiceBlobId.isEmpty ? 0 : voiceDurationSeconds,
            voiceFormat: voiceBlobId.isEmpty ? "" : voiceFormat
        )
        record.signature = try SodiumKit.signDetached(
            message: try Digests.missedNoteDigest(note: record),
            secretKey: identity.device.secretKey
        )
        let payload = record.encoded()
        let header = EnvelopeHeader(
            version: 1,
            contentType: TinyWebContentType.missedCallNote,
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

    /// The record inside a missed-note envelope built locally.
    public static func note(inEnvelopeBytes bytes: Data) throws -> MissedCallNote {
        try MissedCallNote(decoding: Envelope(decoding: bytes).payloadCiphertext)
    }
}

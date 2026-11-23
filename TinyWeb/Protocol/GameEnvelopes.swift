import Foundation

/// One game record as `GET /games` returns it.
public struct NodeGameRecord: Codable, Equatable {
    public var game_id: String // hex, 16 bytes
    public var seq: UInt64
    public var kind: String // "setout" | "move" | "resign" | "finish"
    public var game_kind: String // setout only
    public var actor_member_pubkey: String // hex
    public var actor_device_pubkey: String // hex
    public var players: [String] // hex, seat order; setout only
    public var payload: String // hex; "" when empty
    public var created_at: UInt64

    public init(
        game_id: String, seq: UInt64, kind: String, game_kind: String,
        actor_member_pubkey: String, actor_device_pubkey: String,
        players: [String], payload: String, created_at: UInt64
    ) {
        self.game_id = game_id
        self.seq = seq
        self.kind = kind
        self.game_kind = game_kind
        self.actor_member_pubkey = actor_member_pubkey
        self.actor_device_pubkey = actor_device_pubkey
        self.players = players
        self.payload = payload
        self.created_at = created_at
    }
}

/// One in-match chat line as `GET /game-chat` returns it,
/// oldest first.
public struct NodeGameChatLine: Codable, Equatable {
    public var chat_id: String // hex, 16 bytes
    public var member_pubkey: String // hex
    public var text: String
    public var created_at: UInt64

    public init(chat_id: String, member_pubkey: String, text: String, created_at: UInt64) {
        self.chat_id = chat_id
        self.member_pubkey = member_pubkey
        self.text = text
        self.created_at = created_at
    }
}

/// Game record + chat construction and verification (content
/// types 174/175), mirroring the missed-note envelope: the
/// record is signed by the DEVICE key over its digest and
/// carried in the clear.
public enum Games {
    /// Build one signed game-record envelope. The record's
    /// actor fields are filled in from the identity and the
    /// signature is computed here. Non-setout records are
    /// canonicalized: players and game kind live on the
    /// setout only.
    public static func buildRecordEnvelope(
        record input: GameRecord,
        identity: TinyWebIdentity,
        now: UInt64 = UInt64(Date().timeIntervalSince1970)
    ) throws -> Data {
        var record = input
        record.actorMemberPubkey = identity.member.publicKey
        record.actorDevicePubkey = identity.device.publicKey
        if record.kind != "setout" {
            record.players = []
            record.gameKind = ""
        }
        if record.createdAt == 0 { record.createdAt = now }
        record.signature = try SodiumKit.signDetached(
            message: try Digests.gameRecordDigest(record: record),
            secretKey: identity.device.secretKey
        )
        return try envelope(
            payload: record.encoded(), contentType: TinyWebContentType.gameRecord,
            timestamp: record.createdAt, identity: identity
        )
    }

    /// Build one signed game-chat envelope.
    public static func buildChatEnvelope(
        chat input: GameChat,
        identity: TinyWebIdentity,
        now: UInt64 = UInt64(Date().timeIntervalSince1970)
    ) throws -> Data {
        var chat = input
        chat.actorMemberPubkey = identity.member.publicKey
        chat.actorDevicePubkey = identity.device.publicKey
        if chat.createdAt == 0 { chat.createdAt = now }
        chat.signature = try SodiumKit.signDetached(
            message: try Digests.gameChatDigest(chat: chat),
            secretKey: identity.device.secretKey
        )
        return try envelope(
            payload: chat.encoded(), contentType: TinyWebContentType.gameChat,
            timestamp: chat.createdAt, identity: identity
        )
    }

    private static func envelope(
        payload: Data, contentType: UInt32, timestamp: UInt64, identity: TinyWebIdentity
    ) throws -> Data {
        let header = EnvelopeHeader(
            version: 1,
            contentType: contentType,
            schemaVersion: 1,
            timestamp: timestamp,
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

    /// Structure + signature check for a game record (the
    /// node's enrollment checks stay on the node).
    public static func verifyRecord(_ record: GameRecord) -> Bool {
        guard record.gameId.count == 16 else { return false }
        guard GameRecord.kinds.contains(record.kind) else { return false }
        guard record.actorMemberPubkey.count == 32,
              record.actorDevicePubkey.count == 32,
              record.signature.count == 64 else { return false }
        if record.kind == "setout" {
            guard record.seq == 0, !record.gameKind.isEmpty else { return false }
            guard (2...6).contains(record.players.count),
                  record.players.allSatisfy({ $0.count == 32 }) else { return false }
        } else {
            guard record.seq != 0, record.players.isEmpty, record.gameKind.isEmpty else { return false }
        }
        guard let digest = try? Digests.gameRecordDigest(record: record) else { return false }
        return SodiumKit.verifyDetached(
            signature: record.signature,
            message: digest,
            publicKey: record.actorDevicePubkey
        )
    }

    /// Structure + signature check for a game-chat line.
    public static func verifyChat(_ chat: GameChat) -> Bool {
        guard chat.gameId.count == 16, chat.chatId.count == 16 else { return false }
        guard chat.actorMemberPubkey.count == 32,
              chat.actorDevicePubkey.count == 32,
              chat.signature.count == 64,
              !chat.text.isEmpty else { return false }
        guard let digest = try? Digests.gameChatDigest(chat: chat) else { return false }
        return SodiumKit.verifyDetached(
            signature: chat.signature,
            message: digest,
            publicKey: chat.actorDevicePubkey
        )
    }

    /// The record inside a game-record envelope built locally.
    public static func record(inEnvelopeBytes bytes: Data) throws -> GameRecord {
        try GameRecord(decoding: Envelope(decoding: bytes).payloadCiphertext)
    }

    /// The chat line inside a game-chat envelope built locally.
    public static func chat(inEnvelopeBytes bytes: Data) throws -> GameChat {
        try GameChat(decoding: Envelope(decoding: bytes).payloadCiphertext)
    }
}

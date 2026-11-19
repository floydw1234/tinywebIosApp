import Foundation

/// A game record (content type 174, `GameRecord`): one entry
/// in a game's signed chain — the setout that names the game
/// and its players in seat order, then moves, a resign, or the
/// finish. Signed by the acting member's DEVICE key over
/// TWGAME and carried in the clear (the events/reactions
/// precedent). The node enforces the chain at submit time:
/// one setout per game, each later record takes exactly the
/// next seq, only a named player may act.
public struct GameRecord: Equatable {
    public var gameId: Data // 16 bytes, stable per game
    public var seq: UInt64 // 0 = setout, then 1, 2, 3…
    public var kind: String // "setout" | "move" | "resign" | "finish"
    public var gameKind: String // setout only ("checkers"); "" otherwise
    public var actorMemberPubkey: Data
    public var actorDevicePubkey: Data
    public var players: [Data] // seat order; setout only
    public var payload: Data // move: the path bytes; finish: winner key or empty (draw)
    public var createdAt: UInt64
    public var signature: Data

    public init(
        gameId: Data = Data(),
        seq: UInt64 = 0,
        kind: String = "",
        gameKind: String = "",
        actorMemberPubkey: Data = Data(),
        actorDevicePubkey: Data = Data(),
        players: [Data] = [],
        payload: Data = Data(),
        createdAt: UInt64 = 0,
        signature: Data = Data()
    ) {
        self.gameId = gameId
        self.seq = seq
        self.kind = kind
        self.gameKind = gameKind
        self.actorMemberPubkey = actorMemberPubkey
        self.actorDevicePubkey = actorDevicePubkey
        self.players = players
        self.payload = payload
        self.createdAt = createdAt
        self.signature = signature
    }

    public static let kinds: Set<String> = ["setout", "move", "resign", "finish"]

    public func encoded() -> Data {
        var w = ProtobufWriter()
        w.writeBytesField(1, gameId)
        w.writeUInt64Field(2, seq)
        w.writeStringField(3, kind)
        w.writeStringField(4, gameKind)
        w.writeBytesField(5, actorMemberPubkey)
        w.writeBytesField(6, actorDevicePubkey)
        for player in players { w.writeBytesField(7, player) }
        w.writeBytesField(8, payload)
        w.writeUInt64Field(9, createdAt)
        w.writeBytesField(10, signature)
        return w.data
    }

    public init(decoding data: Data) throws {
        self.init()
        var r = ProtobufReader(data)
        while !r.isAtEnd {
            let tag = try r.readTag()
            switch (tag.fieldNumber, tag.wireType) {
            case (1, 2): gameId = try r.readLengthDelimited()
            case (2, 0): seq = try r.readVarint()
            case (3, 2): kind = String(decoding: try r.readLengthDelimited(), as: UTF8.self)
            case (4, 2): gameKind = String(decoding: try r.readLengthDelimited(), as: UTF8.self)
            case (5, 2): actorMemberPubkey = try r.readLengthDelimited()
            case (6, 2): actorDevicePubkey = try r.readLengthDelimited()
            case (7, 2): players.append(try r.readLengthDelimited())
            case (8, 2): payload = try r.readLengthDelimited()
            case (9, 0): createdAt = try r.readVarint()
            case (10, 2): signature = try r.readLengthDelimited()
            default: try r.skipField(wireType: tag.wireType)
            }
        }
    }
}

/// One line of in-match chat (content type 175, `GameChat`):
/// a signed short text scoped to one game — the couch-chat
/// pattern. Signed by the author's DEVICE key over TWGCHAT
/// and carried in the clear.
public struct GameChat: Equatable {
    public var gameId: Data // 16 bytes
    public var chatId: Data // 16 bytes, random per line
    public var actorMemberPubkey: Data
    public var actorDevicePubkey: Data
    public var createdAt: UInt64
    public var text: String
    public var signature: Data

    public init(
        gameId: Data = Data(),
        chatId: Data = Data(),
        actorMemberPubkey: Data = Data(),
        actorDevicePubkey: Data = Data(),
        createdAt: UInt64 = 0,
        text: String = "",
        signature: Data = Data()
    ) {
        self.gameId = gameId
        self.chatId = chatId
        self.actorMemberPubkey = actorMemberPubkey
        self.actorDevicePubkey = actorDevicePubkey
        self.createdAt = createdAt
        self.text = text
        self.signature = signature
    }

    public func encoded() -> Data {
        var w = ProtobufWriter()
        w.writeBytesField(1, gameId)
        w.writeBytesField(2, chatId)
        w.writeBytesField(3, actorMemberPubkey)
        w.writeBytesField(4, actorDevicePubkey)
        w.writeUInt64Field(5, createdAt)
        w.writeStringField(6, text)
        w.writeBytesField(7, signature)
        return w.data
    }

    public init(decoding data: Data) throws {
        self.init()
        var r = ProtobufReader(data)
        while !r.isAtEnd {
            let tag = try r.readTag()
            switch (tag.fieldNumber, tag.wireType) {
            case (1, 2): gameId = try r.readLengthDelimited()
            case (2, 2): chatId = try r.readLengthDelimited()
            case (3, 2): actorMemberPubkey = try r.readLengthDelimited()
            case (4, 2): actorDevicePubkey = try r.readLengthDelimited()
            case (5, 0): createdAt = try r.readVarint()
            case (6, 2): text = String(decoding: try r.readLengthDelimited(), as: UTF8.self)
            case (7, 2): signature = try r.readLengthDelimited()
            default: try r.skipField(wireType: tag.wireType)
            }
        }
    }
}

import Foundation

/// The game room's standing voice lobby — not a call.
public enum GameRoomLobby {
    public static let roomName = "game-room"
    public static let maxOccupants = 6
    public static let heartbeatIntervalSeconds: UInt64 = 20
    public static let pollIntervalSeconds: UInt64 = 3
}

/// JSON payload for lobby presence records (content type 177).
public struct LobbyPresencePayload: Codable, Equatable {
    public var room: String
    public var action: String // "join" | "leave" | "heartbeat"
    public var ts: UInt64

    public init(room: String, action: String, ts: UInt64) {
        self.room = room
        self.action = action
        self.ts = ts
    }
}

/// JSON payload for lobby WebRTC signals (content type 178).
public struct LobbySignalPayload: Codable, Equatable {
    public var room: String
    public var to: String
    public var kind: String // "offer" | "answer" | "ice"
    public var data: String
    public var ts: UInt64

    public init(room: String, to: String, kind: String, data: String, ts: UInt64) {
        self.room = room
        self.to = to.lowercased()
        self.kind = kind
        self.data = data
        self.ts = ts
    }
}

/// One occupant as `GET /lobby/presence` returns them. The box's
/// `handle_lobby_presence` sends `{"member_pubkey","device_pubkey",
/// "action","ts"}` per member; `ts` is the last-seen clock (the
/// same fallback `NodeLobbySignal` already uses).
public struct NodeLobbyOccupant: Codable, Equatable, Identifiable {
    public var member_pubkey: String
    public var device_pubkey: String
    public var action: String
    public var joined_at: UInt64
    public var last_seen: UInt64

    public var id: String { device_pubkey.lowercased() }

    public init(
        member_pubkey: String, device_pubkey: String,
        action: String = "", joined_at: UInt64 = 0, last_seen: UInt64 = 0
    ) {
        self.member_pubkey = member_pubkey
        self.device_pubkey = device_pubkey
        self.action = action
        self.joined_at = joined_at
        self.last_seen = last_seen
    }

    private enum CodingKeys: String, CodingKey {
        case member_pubkey, device_pubkey, action, joined_at, last_seen
        case last_heartbeat_at, updated_at, ts
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        member_pubkey = try c.decode(String.self, forKey: .member_pubkey)
        device_pubkey = try c.decode(String.self, forKey: .device_pubkey)
        action = try c.decodeIfPresent(String.self, forKey: .action) ?? ""
        joined_at = try c.decodeIfPresent(UInt64.self, forKey: .joined_at) ?? 0
        let seen = try c.decodeIfPresent(UInt64.self, forKey: .last_seen)
            ?? c.decodeIfPresent(UInt64.self, forKey: .ts)
            ?? c.decodeIfPresent(UInt64.self, forKey: .last_heartbeat_at)
            ?? c.decodeIfPresent(UInt64.self, forKey: .updated_at)
        last_seen = seen ?? 0
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(member_pubkey, forKey: .member_pubkey)
        try c.encode(device_pubkey, forKey: .device_pubkey)
        try c.encode(action, forKey: .action)
        try c.encode(joined_at, forKey: .joined_at)
        try c.encode(last_seen, forKey: .last_seen)
    }
}

/// One pending lobby signal as `GET /lobby/signals` returns it.
public struct NodeLobbySignal: Codable, Equatable {
    public var signal_id: String
    public var from_device_pubkey: String
    public var from_member_pubkey: String
    public var kind: String
    public var data: String
    public var created_at: UInt64

    public init(
        signal_id: String = "", from_device_pubkey: String,
        from_member_pubkey: String = "", kind: String,
        data: String, created_at: UInt64
    ) {
        self.signal_id = signal_id
        self.from_device_pubkey = from_device_pubkey
        self.from_member_pubkey = from_member_pubkey
        self.kind = kind
        self.data = data
        self.created_at = created_at
    }

    private enum CodingKeys: String, CodingKey {
        case signal_id, from_device_pubkey, from_member_pubkey
        case kind, data, created_at, ts
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        signal_id = try c.decodeIfPresent(String.self, forKey: .signal_id) ?? ""
        from_device_pubkey = try c.decode(String.self, forKey: .from_device_pubkey)
        from_member_pubkey = try c.decodeIfPresent(String.self, forKey: .from_member_pubkey) ?? ""
        kind = try c.decode(String.self, forKey: .kind)
        data = try c.decode(String.self, forKey: .data)
        let at = try c.decodeIfPresent(UInt64.self, forKey: .created_at)
            ?? c.decodeIfPresent(UInt64.self, forKey: .ts)
        created_at = at ?? 0
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(signal_id, forKey: .signal_id)
        try c.encode(from_device_pubkey, forKey: .from_device_pubkey)
        try c.encode(from_member_pubkey, forKey: .from_member_pubkey)
        try c.encode(kind, forKey: .kind)
        try c.encode(data, forKey: .data)
        try c.encode(created_at, forKey: .created_at)
    }

    /// Stable dedupe key when the node omits signal_id.
    public var dedupeKey: String {
        if !signal_id.isEmpty { return signal_id.lowercased() }
        let prefix = data.prefix(48)
        return "\(from_device_pubkey.lowercased())|\(kind)|\(created_at)|\(prefix)"
    }
}

/// Signed lobby envelopes (177/178): JSON payload in the clear,
/// envelope signed by the DEVICE key — same pattern as photo comments.
public enum LobbyRecords {
    public static func encodePayload<T: Encodable>(_ payload: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(payload)
    }

    public static func buildPresenceEnvelope(
        action: String,
        identity: TinyWebIdentity,
        room: String = GameRoomLobby.roomName,
        now: UInt64 = UInt64(Date().timeIntervalSince1970)
    ) throws -> Data {
        let payload = try encodePayload(
            LobbyPresencePayload(room: room, action: action, ts: now))
        return try buildEnvelope(
            payload: payload, contentType: TinyWebContentType.lobbyPresence,
            timestamp: now, identity: identity)
    }

    public static func buildSignalEnvelope(
        toDeviceHex: String, kind: String, data: String,
        identity: TinyWebIdentity,
        room: String = GameRoomLobby.roomName,
        now: UInt64 = UInt64(Date().timeIntervalSince1970)
    ) throws -> Data {
        let payload = try encodePayload(
            LobbySignalPayload(
                room: room, to: toDeviceHex, kind: kind, data: data, ts: now))
        return try buildEnvelope(
            payload: payload, contentType: TinyWebContentType.lobbySignal,
            timestamp: now, identity: identity)
    }

    private static func buildEnvelope(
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

    public static func presencePayload(inEnvelopeBytes bytes: Data) throws -> LobbyPresencePayload {
        try JSONDecoder().decode(
            LobbyPresencePayload.self,
            from: Envelope(decoding: bytes).payloadCiphertext)
    }

    public static func signalPayload(inEnvelopeBytes bytes: Data) throws -> LobbySignalPayload {
        try JSONDecoder().decode(
            LobbySignalPayload.self,
            from: Envelope(decoding: bytes).payloadCiphertext)
    }
}

/// Who makes the WebRTC offer in a lobby pair.
public enum LobbyPairing {
    public static func isOfferer(myDeviceHex: String, peerDeviceHex: String) -> Bool {
        myDeviceHex.lowercased() < peerDeviceHex.lowercased()
    }
}
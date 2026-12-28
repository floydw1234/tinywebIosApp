import Foundation

/// Parent monitoring (brief A2): read-only view of a kid's
/// conversations from `GET /monitoring/*`. All shapes below are
/// exactly as the brief lists them (field-checked Dec 3, 2026
/// against the box parser); no fallback keys are accepted except
/// the flag id fields, which the brief requires to decode as a
/// flexible int-or-string.

/// Level in force on a monitoring reply: the brief's wire values
/// are `recipients_and_times` and `full`, the same raw values as
/// `FamilyVisibilityLevel`.
public typealias MonitoringLevel = FamilyVisibilityLevel

/// Flexible int-or-string value (flag `flag_id` / `message_id`
/// may arrive as a JSON number, a hex string, or a plain string).
public enum FlexibleID: Codable, Equatable {
    case number(Int64)
    case string(String)

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let value = try? container.decode(Int64.self) {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container, debugDescription: "Expected int or string id")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .number(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        }
    }

    /// The string form used for matching: numbers render decimal,
    /// strings pass through verbatim.
    public var stringValue: String {
        switch self {
        case .number(let value): return String(value)
        case .string(let value): return value
        }
    }

    /// True when the value is a 64-hex-char digest string — the
    /// only form that can be jump-matched to a record.
    public var isHexDigest: Bool {
        guard case .string(let value) = self else { return false }
        return value.count == 64 && value.allSatisfy { $0.isHexDigit }
    }
}

/// One conversation row from `GET /monitoring/conversations`.
public struct MonitoringConversation: Codable, Equatable, Identifiable {
    public var groupId: String
    public var kind: Kind
    public var counterparties: [String]
    public var lastActivity: UInt64
    public var messageCount: Int

    public var id: String { groupId }

    public enum Kind: String, Codable, Equatable {
        case dm
        case group
    }

    private enum CodingKeys: String, CodingKey {
        case group_id, kind, counterparties, last_activity, message_count
    }

    public init(groupId: String, kind: Kind, counterparties: [String], lastActivity: UInt64, messageCount: Int) {
        self.groupId = groupId; self.kind = kind
        self.counterparties = counterparties
        self.lastActivity = lastActivity; self.messageCount = messageCount
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        groupId = try c.decode(String.self, forKey: .group_id)
        kind = try c.decode(Kind.self, forKey: .kind)
        counterparties = try c.decodeIfPresent([String].self, forKey: .counterparties) ?? []
        lastActivity = try c.decodeIfPresent(UInt64.self, forKey: .last_activity) ?? 0
        messageCount = try c.decodeIfPresent(Int.self, forKey: .message_count) ?? 0
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(groupId, forKey: .group_id)
        try c.encode(kind, forKey: .kind)
        try c.encode(counterparties, forKey: .counterparties)
        try c.encode(lastActivity, forKey: .last_activity)
        try c.encode(messageCount, forKey: .message_count)
    }
}

/// Which of the kid's chats: a group's, or the one with one person.
public enum MonitoringChat: Hashable {
    case group(String)
    case direct(String)
}

/// One person the kid writes with, from the same reply.
public struct MonitoringDirectChat: Codable, Equatable {
    public var with: String
    public var last_activity: UInt64
    public var message_count: Int
}

/// Reply of `GET /monitoring/conversations`.
public struct MonitoringConversationsResponse: Codable, Equatable {
    public var memberPubkey: String
    public var level: MonitoringLevel
    public var conversations: [MonitoringConversation]
    /// Empty from a box too old to show these.
    public var direct: [MonitoringDirectChat]

    private enum CodingKeys: String, CodingKey {
        case member_pubkey, level, conversations, direct
    }

    public init(
        memberPubkey: String, level: MonitoringLevel, conversations: [MonitoringConversation],
        direct: [MonitoringDirectChat] = []
    ) {
        self.memberPubkey = memberPubkey; self.level = level
        self.conversations = conversations
        self.direct = direct
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        memberPubkey = try c.decode(String.self, forKey: .member_pubkey)
        level = try c.decode(MonitoringLevel.self, forKey: .level)
        conversations = try c.decodeIfPresent([MonitoringConversation].self, forKey: .conversations) ?? []
        direct = try c.decodeIfPresent([MonitoringDirectChat].self, forKey: .direct) ?? []
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(memberPubkey, forKey: .member_pubkey)
        try c.encode(level, forKey: .level)
        try c.encode(conversations, forKey: .conversations)
        try c.encode(direct, forKey: .direct)
    }

    /// Every chat, the one with the newest message first (the server does
    /// not guarantee order).
    public var chats: [MonitoringChatRow] {
        let groups = conversations.map {
            MonitoringChatRow(chat: .group($0.groupId), people: $0.counterparties, lastActivity: $0.lastActivity)
        }
        let people = direct.map {
            MonitoringChatRow(chat: .direct($0.with), people: [$0.with], lastActivity: $0.last_activity)
        }
        return (groups + people).sorted { $0.lastActivity > $1.lastActivity }
    }
}

/// One of the kid's chats as the list shows it.
public struct MonitoringChatRow: Equatable, Identifiable {
    public var chat: MonitoringChat
    /// Everyone in it but the kid.
    public var people: [String]
    public var lastActivity: UInt64

    public var id: MonitoringChat { chat }
}

/// The stored envelope inside a monitoring record: the same
/// envelope shape the normal chat path decodes, as JSON hex
/// fields. Converts to the existing `Message` wire type so the
/// existing decryption path is reused unchanged.
public struct MonitoringEnvelope: Codable, Equatable {
    public var version: UInt32
    public var timestamp: UInt64
    public var senderPubkey: String
    public var recipientsPubkey: [String]
    public var groupId: String?
    public var payloadNonce: String
    public var ephemeralPubkey: String
    public var payloadCiphertext: String
    public var keywraps: [Keywrap]
    public var signature: String
    public var sessionId: String?
    public var messageIndex: UInt64

    public struct Keywrap: Codable, Equatable {
        public var recipientPubkey: String
        public var keyNonce: String
        public var wrappedKey: String
        private enum CodingKeys: String, CodingKey {
            case recipient_pubkey, key_nonce, wrapped_key
        }
        public init(recipientPubkey: String, keyNonce: String, wrappedKey: String) {
            self.recipientPubkey = recipientPubkey
            self.keyNonce = keyNonce; self.wrappedKey = wrappedKey
        }
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            recipientPubkey = try c.decode(String.self, forKey: .recipient_pubkey)
            keyNonce = try c.decode(String.self, forKey: .key_nonce)
            wrappedKey = try c.decode(String.self, forKey: .wrapped_key)
        }
        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(recipientPubkey, forKey: .recipient_pubkey)
            try c.encode(keyNonce, forKey: .key_nonce)
            try c.encode(wrappedKey, forKey: .wrapped_key)
        }
    }

    private enum CodingKeys: String, CodingKey {
        case version, timestamp, sender_pubkey, recipients_pubkey, group_id
        case payload_nonce, ephemeral_pubkey, payload_ciphertext, keywraps
        case signature, session_id, message_index
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(UInt32.self, forKey: .version) ?? 1
        timestamp = try c.decodeIfPresent(UInt64.self, forKey: .timestamp) ?? 0
        senderPubkey = try c.decode(String.self, forKey: .sender_pubkey)
        recipientsPubkey = try c.decodeIfPresent([String].self, forKey: .recipients_pubkey) ?? []
        groupId = try c.decodeIfPresent(String.self, forKey: .group_id)
        payloadNonce = try c.decode(String.self, forKey: .payload_nonce)
        ephemeralPubkey = try c.decode(String.self, forKey: .ephemeral_pubkey)
        payloadCiphertext = try c.decode(String.self, forKey: .payload_ciphertext)
        keywraps = try c.decodeIfPresent([Keywrap].self, forKey: .keywraps) ?? []
        signature = try c.decode(String.self, forKey: .signature)
        sessionId = try c.decodeIfPresent(String.self, forKey: .session_id)
        messageIndex = try c.decodeIfPresent(UInt64.self, forKey: .message_index) ?? 0
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(version, forKey: .version)
        try c.encode(timestamp, forKey: .timestamp)
        try c.encode(senderPubkey, forKey: .sender_pubkey)
        try c.encode(recipientsPubkey, forKey: .recipients_pubkey)
        try c.encodeIfPresent(groupId, forKey: .group_id)
        try c.encode(payloadNonce, forKey: .payload_nonce)
        try c.encode(ephemeralPubkey, forKey: .ephemeral_pubkey)
        try c.encode(payloadCiphertext, forKey: .payload_ciphertext)
        try c.encode(keywraps, forKey: .keywraps)
        try c.encode(signature, forKey: .signature)
        try c.encodeIfPresent(sessionId, forKey: .session_id)
        try c.encode(messageIndex, forKey: .message_index)
    }

    /// Rebuilds the existing `Message` wire type so decryption
    /// reuses `Messaging.decryptText` (keywrap) and
    /// `GroupSessionManager.decryptGroupMessage` (sender session).
    public func makeMessage() throws -> Message {
        let header = MessageHeader(
            version: version,
            timestamp: timestamp,
            senderPubkey: try TinyWebHex.decode(senderPubkey),
            recipientsPubkey: try recipientsPubkey.map { try TinyWebHex.decode($0) },
            groupId: try groupId.map { try TinyWebHex.decode($0) }
        )
        return Message(
            header: header,
            payloadNonce: try TinyWebHex.decode(payloadNonce),
            ephemeralPubkey: try TinyWebHex.decode(ephemeralPubkey),
            payloadCiphertext: try TinyWebHex.decode(payloadCiphertext),
            keywraps: try keywraps.map {
                KeyWrap(
                    recipientPubkey: try TinyWebHex.decode($0.recipientPubkey),
                    keyNonce: try TinyWebHex.decode($0.keyNonce),
                    wrappedKey: try TinyWebHex.decode($0.wrappedKey))
            },
            signature: try TinyWebHex.decode(signature),
            sessionId: try sessionId.map { try TinyWebHex.decode($0) } ?? Data(),
            messageIndex: messageIndex
        )
    }
}

/// One stored record from `GET /monitoring/thread` or
/// `GET /monitoring/messages`.
public struct MonitoringRecord: Codable, Equatable, Identifiable {
    /// Box integer row id (paging + stable identity on the box).
    public var id: Int64
    /// 32-byte record id (SHA-256 of the serialized message, hex);
    /// the same id a flag carries.
    public var messageId: String
    public var groupId: String?
    public var senderMemberPubkey: String
    public var senderDevicePubkey: String?
    public var timestamp: UInt64
    public var envelope: MonitoringEnvelope
    /// The other person, when it is one on one.
    public var with: String?
    /// The message's key, locked for the parent asking. Nil when none was
    /// made for them.
    public var readerCopy: ReaderCopy?

    public struct ReaderCopy: Codable, Equatable {
        public var key_nonce: String
        public var wrapped_key: String

        public init(key_nonce: String, wrapped_key: String) {
            self.key_nonce = key_nonce; self.wrapped_key = wrapped_key
        }
    }

    /// Which chat it is in; nil when the box does not say.
    public var chat: MonitoringChat? { groupId.map(MonitoringChat.group) ?? with.map(MonitoringChat.direct) }

    private enum CodingKeys: String, CodingKey {
        case id, message_id, group_id, sender_member_pubkey
        case sender_device_pubkey, timestamp, envelope, with, reader_copy
    }

    public init(id: Int64, messageId: String, groupId: String?, senderMemberPubkey: String, senderDevicePubkey: String?, timestamp: UInt64, envelope: MonitoringEnvelope, with: String? = nil, readerCopy: ReaderCopy? = nil) {
        self.with = with; self.readerCopy = readerCopy
        self.id = id; self.messageId = messageId; self.groupId = groupId
        self.senderMemberPubkey = senderMemberPubkey
        self.senderDevicePubkey = senderDevicePubkey
        self.timestamp = timestamp; self.envelope = envelope
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(Int64.self, forKey: .id)
        messageId = try c.decode(String.self, forKey: .message_id)
        groupId = try c.decodeIfPresent(String.self, forKey: .group_id)
        senderMemberPubkey = try c.decode(String.self, forKey: .sender_member_pubkey)
        senderDevicePubkey = try c.decodeIfPresent(String.self, forKey: .sender_device_pubkey)
        timestamp = try c.decodeIfPresent(UInt64.self, forKey: .timestamp) ?? 0
        envelope = try c.decode(MonitoringEnvelope.self, forKey: .envelope)
        with = try c.decodeIfPresent(String.self, forKey: .with)
        readerCopy = try c.decodeIfPresent(ReaderCopy.self, forKey: .reader_copy)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(messageId, forKey: .message_id)
        try c.encodeIfPresent(groupId, forKey: .group_id)
        try c.encode(senderMemberPubkey, forKey: .sender_member_pubkey)
        try c.encodeIfPresent(senderDevicePubkey, forKey: .sender_device_pubkey)
        try c.encode(timestamp, forKey: .timestamp)
        try c.encode(envelope, forKey: .envelope)
        try c.encodeIfPresent(with, forKey: .with)
        try c.encodeIfPresent(readerCopy, forKey: .reader_copy)
    }
}

/// Reply of `GET /monitoring/thread`.
public struct MonitoringThreadResponse: Codable, Equatable {
    public var memberPubkey: String
    /// Nil for a one-on-one chat.
    public var groupId: String?
    public var level: MonitoringLevel
    public var messages: [MonitoringRecord]

    private enum CodingKeys: String, CodingKey {
        case member_pubkey, group_id, level, messages
    }

    public init(memberPubkey: String, groupId: String?, level: MonitoringLevel, messages: [MonitoringRecord]) {
        self.memberPubkey = memberPubkey; self.groupId = groupId
        self.level = level; self.messages = messages
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        memberPubkey = try c.decode(String.self, forKey: .member_pubkey)
        groupId = try c.decodeIfPresent(String.self, forKey: .group_id)
        level = try c.decode(MonitoringLevel.self, forKey: .level)
        messages = try c.decodeIfPresent([MonitoringRecord].self, forKey: .messages) ?? []
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(memberPubkey, forKey: .member_pubkey)
        try c.encodeIfPresent(groupId, forKey: .group_id)
        try c.encode(level, forKey: .level)
        try c.encode(messages, forKey: .messages)
    }
}

/// Reply of `GET /monitoring/messages` (newest first). The brief
/// lists the record feed without a wrapper example beyond the
/// thread shape; it is decoded with the same member/level fields
/// plus `messages`.
public struct MonitoringMessagesResponse: Codable, Equatable {
    public var memberPubkey: String
    public var level: MonitoringLevel
    public var messages: [MonitoringRecord]

    private enum CodingKeys: String, CodingKey {
        case member_pubkey, level, messages
    }

    public init(memberPubkey: String, level: MonitoringLevel, messages: [MonitoringRecord]) {
        self.memberPubkey = memberPubkey; self.level = level
        self.messages = messages
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        memberPubkey = try c.decode(String.self, forKey: .member_pubkey)
        level = try c.decode(MonitoringLevel.self, forKey: .level)
        messages = try c.decode([MonitoringRecord].self, forKey: .messages)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(memberPubkey, forKey: .member_pubkey)
        try c.encode(level, forKey: .level)
        try c.encode(messages, forKey: .messages)
    }
}

/// One flag from `GET /monitoring/flags`.
public struct MonitoringFlag: Codable, Equatable, Identifiable {
    public var flagId: FlexibleID
    public var childMember: String
    public var groupId: String?
    public var messageId: FlexibleID
    public var senderMember: String?
    public var category: String
    public var score: Double
    public var createdAt: UInt64

    public var id: String { flagId.stringValue }

    private enum CodingKeys: String, CodingKey {
        case flag_id, child_member, group_id, message_id
        case sender_member, category, score, created_at
    }

    public init(flagId: FlexibleID, childMember: String, groupId: String?, messageId: FlexibleID, senderMember: String?, category: String, score: Double, createdAt: UInt64) {
        self.flagId = flagId; self.childMember = childMember
        self.groupId = groupId; self.messageId = messageId
        self.senderMember = senderMember; self.category = category
        self.score = score; self.createdAt = createdAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        flagId = try c.decode(FlexibleID.self, forKey: .flag_id)
        childMember = try c.decode(String.self, forKey: .child_member)
        groupId = try c.decodeIfPresent(String.self, forKey: .group_id)
        messageId = try c.decode(FlexibleID.self, forKey: .message_id)
        senderMember = try c.decodeIfPresent(String.self, forKey: .sender_member)
        category = try c.decode(String.self, forKey: .category)
        score = try c.decodeIfPresent(Double.self, forKey: .score) ?? 0
        createdAt = try c.decodeIfPresent(UInt64.self, forKey: .created_at) ?? 0
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(flagId, forKey: .flag_id)
        try c.encode(childMember, forKey: .child_member)
        try c.encodeIfPresent(groupId, forKey: .group_id)
        try c.encode(messageId, forKey: .message_id)
        try c.encodeIfPresent(senderMember, forKey: .sender_member)
        try c.encode(category, forKey: .category)
        try c.encode(score, forKey: .score)
        try c.encode(createdAt, forKey: .created_at)
    }

    /// Readable category label (display only; nothing keys off
    /// the raw string beyond display).
    public var categoryDisplayName: String {
        switch category {
        case "profanity": return "Profanity"
        case "self_harm": return "Self-harm"
        case "drugs": return "Drugs"
        case "alcohol": return "Alcohol"
        case "smoking": return "Smoking"
        case "sexual_content": return "Sexual content"
        case "violence": return "Violence"
        case "bullying": return "Bullying"
        case "secrecy": return "Secrecy"
        case "meet_up": return "Meeting up"
        default:
            return category.replacingOccurrences(of: "_", with: " ")
                .capitalized
        }
    }

    /// True when this flag can be jump-matched to a record: its
    /// `message_id` is a 64-hex digest string.
    public var canJumpToMessage: Bool { messageId.isHexDigest }
}

/// Reply of `GET /monitoring/flags` (newest first).
public struct MonitoringFlagsResponse: Codable, Equatable {
    public var memberPubkey: String
    public var level: MonitoringLevel
    public var flags: [MonitoringFlag]

    private enum CodingKeys: String, CodingKey {
        case member_pubkey, level, flags
    }

    public init(memberPubkey: String, level: MonitoringLevel, flags: [MonitoringFlag]) {
        self.memberPubkey = memberPubkey; self.level = level; self.flags = flags
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        memberPubkey = try c.decode(String.self, forKey: .member_pubkey)
        level = try c.decode(MonitoringLevel.self, forKey: .level)
        flags = try c.decodeIfPresent([MonitoringFlag].self, forKey: .flags) ?? []
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(memberPubkey, forKey: .member_pubkey)
        try c.encode(level, forKey: .level)
        try c.encode(flags, forKey: .flags)
    }
}

// MARK: - Pure helpers (unit-tested)

public enum MonitoringLogic {
    /// Index-fetch limit for `GET /monitoring/messages`.
    public static let searchIndexLimit = 500
    /// Page size for `GET /monitoring/thread`.
    public static let threadPageLimit = 100

    /// Newest record per chat from the messages feed (the feed is
    /// newest-first, so the first record seen for a chat is its newest).
    /// Records the box puts in no chat are skipped.
    public static func newestRecordByChat(
        in feed: [MonitoringRecord]
    ) -> [MonitoringChat: MonitoringRecord] {
        var result: [MonitoringChat: MonitoringRecord] = [:]
        for record in feed {
            guard let chat = record.chat else { continue }
            if result[chat] == nil { result[chat] = record }
        }
        return result
    }

    /// The chat a flag is about. One on a one-on-one message names no
    /// group; its record says whose chat it is, or its sender does when
    /// that is not the kid.
    public static func chat(for flag: MonitoringFlag, in feed: [MonitoringRecord]) -> MonitoringChat? {
        if let groupId = flag.groupId, !groupId.isEmpty { return .group(groupId) }
        if let chat = targetRecord(for: flag, in: feed)?.chat { return chat }
        return flag.senderMember.flatMap { $0 == flag.childMember ? nil : .direct($0) }
    }

    /// Why a message shows without its words.
    public static let unopenedNote =
        "This message can't be opened. It was sent before monitoring was on, or from an app that needs an update."
    /// The same, for a chat with someone from another family.
    public static let unopenedNeighborNote =
        "Chats with people from other families can't be opened here."

    /// Finds a flag's target record by `message_id` equality.
    /// Returns nil when the flag cannot be jump-matched (its
    /// `message_id` is not a 64-hex string) or no record matches.
    public static func targetRecord(
        for flag: MonitoringFlag, in records: [MonitoringRecord]
    ) -> MonitoringRecord? {
        guard flag.canJumpToMessage else { return nil }
        return records.first { $0.messageId == flag.messageId.stringValue }
    }

    /// Case-insensitive substring search over decrypted texts.
    /// `texts` maps record row id -> decrypted text.
    public static func search(
        query: String, in feed: [MonitoringRecord],
        texts: [Int64: String]
    ) -> [MonitoringRecord] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return [] }
        return feed.filter { record in
            guard let text = texts[record.id] else { return false }
            return text.lowercased().contains(needle)
        }
    }

    /// Whether previews/snippets may be shown at a level.
    public static func showsContents(at level: MonitoringLevel) -> Bool {
        level == .full
    }
}

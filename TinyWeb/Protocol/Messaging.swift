import Foundation

/// One conversation-list row (`ConversationSummary` in
/// protobuf.ts): partner, last activity, unread count, preview.
public struct ConversationSummary: Equatable {
    public var partnerPubkey: Data
    public var lastMessageTimestamp: UInt64
    public var unreadCount: UInt32
    public var lastMessagePreview: Data?

    public init(
        partnerPubkey: Data = Data(),
        lastMessageTimestamp: UInt64 = 0,
        unreadCount: UInt32 = 0,
        lastMessagePreview: Data? = nil
    ) {
        self.partnerPubkey = partnerPubkey
        self.lastMessageTimestamp = lastMessageTimestamp
        self.unreadCount = unreadCount
        self.lastMessagePreview = lastMessagePreview
    }

    public var partnerPubkeyHex: String { partnerPubkey.twHex }

    public func encoded() -> Data {
        var w = ProtobufWriter()
        w.writeBytesField(1, partnerPubkey)
        w.writeUInt64Field(2, lastMessageTimestamp)
        w.writeUInt32Field(3, unreadCount)
        w.writeBytesField(4, lastMessagePreview ?? Data())
        return w.data
    }

    public init(decoding data: Data) throws {
        self.init()
        var r = ProtobufReader(data)
        while !r.isAtEnd {
            let tag = try r.readTag()
            switch (tag.fieldNumber, tag.wireType) {
            case (1, 2): partnerPubkey = try r.readLengthDelimited()
            case (2, 0): lastMessageTimestamp = try r.readVarint()
            case (3, 0): unreadCount = UInt32(truncatingIfNeeded: try r.readVarint())
            case (4, 2):
                let value = try r.readLengthDelimited()
                lastMessagePreview = value.isEmpty ? nil : value
            default: try r.skipField(wireType: tag.wireType)
            }
        }
    }
}

/// `ConversationList` wire form (protobuf.ts): summaries + count.
public struct ConversationList: Equatable {
    public var conversations: [ConversationSummary]
    public var totalCount: UInt32

    public init(conversations: [ConversationSummary] = [], totalCount: UInt32 = 0) {
        self.conversations = conversations
        self.totalCount = totalCount
    }

    public func encoded() -> Data {
        var w = ProtobufWriter()
        for summary in conversations {
            w.writeMessageField(1, summary.encoded())
        }
        w.writeUInt32Field(2, totalCount)
        return w.data
    }

    public init(decoding data: Data) throws {
        self.init()
        var r = ProtobufReader(data)
        while !r.isAtEnd {
            let tag = try r.readTag()
            switch (tag.fieldNumber, tag.wireType) {
            case (1, 2): conversations.append(try ConversationSummary(decoding: r.readLengthDelimited()))
            case (2, 0): totalCount = UInt32(truncatingIfNeeded: try r.readVarint())
            default: try r.skipField(wireType: tag.wireType)
            }
        }
    }
}

/// A 1:1 message plus its decrypted text, mirroring the page's
/// `DecodedMessage` (Messages.tsx `decodeAll`). `text` is nil when
/// the payload does not decrypt for us — never an error string.
public struct DecodedDirectMessage: Equatable, Identifiable {
    public var message: Message
    /// Display text (payload v2 already decoded); nil when the
    /// payload does not decrypt for us.
    public var text: String?
    /// Thread-item id of the message this one replies to, if any.
    public var replyTo: String?
    public var senderHex: String
    public var isMine: Bool
    public var partnerHex: String

    public init(message: Message, text: String?, senderHex: String, isMine: Bool, partnerHex: String, replyTo: String? = nil) {
        self.message = message
        self.text = text
        self.senderHex = senderHex
        self.isMine = isMine
        self.partnerHex = partnerHex
        self.replyTo = replyTo
    }

    /// Set while this phone, not the box, is what the row comes from.
    public var localId: String? = nil

    public var id: String { localId ?? message.threadItemId }
}

/// 1:1 messaging + calendar-event client logic, mirroring
/// `utils/message.ts`, `api.ts decryptMessageText`, `utils/events.ts`
/// and the Messages/Events pages. All functions take the identity
/// explicitly so they are unit-testable without the Keychain.
public enum Messaging {
    // MARK: 1:1 messages (message.ts createSignedMessage)

    /// Builds a signed 1:1 Message: payload wraps via SodiumKit,
    /// sender appended to recipients when absent, TWMESSAGE digest
    /// signed with the sender MEMBER key. `readers` are who else reads
    /// it: each gets a copy of its key beside the recipients', not among
    /// them.
    public static func makeSignedMessage(
        header: MessageHeader,
        plaintext: Data,
        memberKeyPair: TWSignKeyPair,
        readers: ChatReaders = ChatReaders()
    ) throws -> Message {
        var header = header
        if header.senderPubkey.isEmpty {
            header.senderPubkey = memberKeyPair.publicKey
        }
        if !header.recipientsPubkey.contains(header.senderPubkey) {
            header.recipientsPubkey.append(header.senderPubkey)
        }
        let payload = try SodiumKit.encryptPayload(
            plaintext: plaintext,
            recipientEd25519Pubkeys: header.recipientsPubkey + readers.readers.map(\.pubkey)
        )
        let digest = try Digests.messageDigest(header: header, ciphertext: payload.ciphertext)
        let signature = try SodiumKit.signDetached(message: digest, secretKey: memberKeyPair.secretKey)
        var message = Message(header: header, encryptedPayload: payload, signature: signature)
        // The payload's keys are in the order asked for: the recipients'
        // first, which the message above took, then the readers'.
        message.oversight = readers.readers.enumerated().map { index, reader in
            KeyWrap(
                recipientPubkey: reader.pubkey,
                keyNonce: payload.keyNonces[header.recipientsPubkey.count + index],
                wrappedKey: payload.encryptedKeys[header.recipientsPubkey.count + index])
        }
        return message
    }

    /// `createDirectMessage`: one recipient. Plain sends stay
    /// v1 plain text; a reply sends the payload v2 JSON.
    public static func makeDirectMessage(
        recipientPubkey: Data,
        text: String,
        identity: TinyWebIdentity,
        timestamp: UInt64 = UInt64(Date().timeIntervalSince1970),
        replyTo: String? = nil,
        readers: ChatReaders = ChatReaders()
    ) throws -> Message {
        let header = MessageHeader(
            version: 1,
            timestamp: timestamp,
            senderPubkey: identity.member.publicKey,
            recipientsPubkey: [recipientPubkey],
            groupId: nil
        )
        return try makeSignedMessage(
            header: header,
            plaintext: Data(MessagePayload.encode(text: text, replyTo: replyTo).utf8),
            memberKeyPair: identity.member,
            readers: readers
        )
    }

    /// True when the member a message names as its sender signed it. The
    /// box checks this when a message is sent; only this check keeps the
    /// box itself from putting words in someone's mouth, since anyone can
    /// encrypt to a member.
    public static func isSignedBySender(_ message: Message) -> Bool {
        guard message.header.senderPubkey.count == 32, message.signature.count == 64,
              let digest = try? Digests.messageDigest(
                header: message.header, ciphertext: message.payloadCiphertext)
        else { return false }
        return SodiumKit.verifyDetached(
            signature: message.signature, message: digest, publicKey: message.header.senderPubkey)
    }

    /// Decrypts a 1:1 message's text, mirroring `decryptMessageText`:
    /// finds our wrap by converted pubkey in header order; returns
    /// nil (never throws) when the payload is not for us or fails, or
    /// its sender did not sign it.
    /// Session (group) messages return nil here — use GroupSession.
    /// `copy` is the message's key locked for us when we are not in the
    /// chat; it stands in for a wrap among the recipients'.
    public static func decryptText(of message: Message, copy: KeyWrap? = nil, ourKeyPair: TWSignKeyPair) -> String? {
        guard message.sessionId.isEmpty, isSignedBySender(message) else { return nil }
        var payload = message.encryptedPayload
        var recipients = message.header.recipientsPubkey
        if let copy {
            payload.encryptedKeys = [copy.wrappedKey]
            payload.keyNonces = [copy.keyNonce]
            payload.numRecipients = 1
            recipients = [ourKeyPair.publicKey]
        }
        guard let plaintext = try? SodiumKit.decryptPayload(
            payload,
            recipientEd25519Pubkeys: recipients,
            ourKeyPair: ourKeyPair
        ) else { return nil }
        return String(decoding: plaintext, as: UTF8.self)
    }

    /// Mirrors Messages.tsx `decodeAll`: decrypts each message and
    /// resolves the conversation partner (the other recipient when
    /// we are the sender).
    public static func decodeDirect(
        messages: [Message],
        ourKeyPair: TWSignKeyPair
    ) -> [DecodedDirectMessage] {
        let myHex = ourKeyPair.publicKey.twHex
        // Threads read oldest first, newest at the bottom (the
        // node returns newest first) — iMessage order.
        return messages
            .sorted { $0.header.timestamp < $1.header.timestamp }
            .map { message in
            let senderHex = message.header.senderPubkey.twHex
            var partnerHex = senderHex
            if senderHex == myHex {
                partnerHex = message.header.recipientsPubkey
                    .map { $0.twHex }
                    .first { $0 != myHex } ?? senderHex
            }
            let raw = decryptText(of: message, ourKeyPair: ourKeyPair)
            let payload = raw.map { MessagePayload.decode($0) }
            return DecodedDirectMessage(
                message: message,
                text: payload?.text,
                senderHex: senderHex,
                isMine: senderHex == myHex,
                partnerHex: partnerHex,
                replyTo: payload?.replyTo
            )
        }
    }

    // MARK: Calendar events (events.ts buildEventEnvelope)

    /// The user-editable event fields (`EventFields` in events.ts).
    public struct EventFields: Equatable {
        public var title: String
        public var notes: String
        public var location: String
        public var startUnix: Int64
        public var endUnix: Int64
        public var timezone: String
        public var allDay: Bool
        public var rrule: String

        public init(
            title: String,
            notes: String = "",
            location: String = "",
            startUnix: Int64,
            endUnix: Int64,
            timezone: String = "America/Denver",
            allDay: Bool = false,
            rrule: String = ""
        ) {
            self.title = title
            self.notes = notes
            self.location = location
            self.startUnix = startUnix
            self.endUnix = endUnix
            self.timezone = timezone
            self.allDay = allDay
            self.rrule = rrule
        }
    }

    /// Builds the signed event envelope bytes for POST/PUT/DELETE
    /// /events, mirroring `buildEventEnvelope` in events.ts:
    /// the CalendarEvent record is signed by the actor DEVICE key
    /// over TWEVENT, carried in the clear in an envelope (content
    /// type 162) signed by the same device key over TWENVELOPE.
    /// With `existing`, this is a new version (update/tombstone):
    /// same id/createdBy/createdAt, updatedAt strictly later.
    public static func buildEventEnvelope(
        fields: EventFields,
        existing: CalendarEvent? = nil,
        deleted: Bool = false,
        identity: TinyWebIdentity,
        now: UInt64 = UInt64(Date().timeIntervalSince1970),
        eventId: Data? = nil
    ) throws -> Data {
        var record = CalendarEvent()
        record.eventId = try existing?.eventId ?? eventId ?? SodiumKit.randomBytes(count: 16)
        record.title = fields.title
        record.notes = fields.notes
        record.location = fields.location
        record.startUnix = fields.startUnix
        record.endUnix = fields.endUnix
        record.timezone = fields.timezone
        record.allDay = fields.allDay
        record.rrule = fields.rrule
        record.createdBy = existing?.createdBy ?? identity.member.publicKey
        record.actorMemberPubkey = identity.member.publicKey
        record.actorDevicePubkey = identity.device.publicKey
        record.createdAt = existing?.createdAt ?? now
        record.updatedAt = existing.map { max(now, $0.updatedAt + 1) } ?? now
        record.deleted = deleted
        record.signature = try SodiumKit.signDetached(
            message: try Digests.calendarEventDigest(event: record),
            secretKey: identity.device.secretKey
        )
        let payload = record.encoded()
        let header = EnvelopeHeader(
            version: 1,
            contentType: TinyWebContentType.calendarEvent,
            schemaVersion: 1,
            timestamp: record.updatedAt,
            senderPubkey: identity.device.publicKey,
            recipientsPubkey: [],
            groupId: nil
        )
        let envelopeDigest = try Digests.envelopeDigest(header: header, ciphertext: payload)
        let envelopeSignature = try SodiumKit.signDetached(
            message: envelopeDigest,
            secretKey: identity.device.secretKey
        )
        let envelope = Envelope(
            header: header,
            payloadNonce: Data(repeating: 0, count: 24),
            ephemeralPubkey: identity.device.publicKey,
            payloadCiphertext: payload,
            keywraps: [],
            signature: envelopeSignature
        )
        return envelope.encoded()
    }

    /// Decodes the CalendarEvent record inside an event envelope
    /// (the GET path carries JSON `NodeEvent`s; this is for
    /// envelopes fetched via the content path or built locally).
    public static func calendarEvent(inEnvelopeBytes bytes: Data) throws -> CalendarEvent {
        try CalendarEvent(decoding: Envelope(decoding: bytes).payloadCiphertext)
    }
}

// MARK: NodeEvent -> record helpers (Events.tsx existingFrom)

public extension NodeEvent {
    /// The stored record an update/tombstone builds on, mirroring
    /// `existingFrom` in Events.tsx (actor/signature filled in at
    /// build time by `Messaging.buildEventEnvelope`).
    /// Throws when the stored hex ids do not decode: substituting
    /// empty keys would produce a confidently wrong digest the
    /// box then rejects with an opaque verification error.
    var existingRecord: CalendarEvent {
        get throws {
            try CalendarEvent(
                eventId: TinyWebHex.decode(event_id),
                title: title,
                notes: notes,
                location: location,
                startUnix: start_unix,
                endUnix: end_unix,
                timezone: timezone,
                allDay: all_day,
                rrule: rrule,
                createdBy: TinyWebHex.decode(created_by),
                actorMemberPubkey: Data(),
                actorDevicePubkey: Data(),
                createdAt: created_at,
                updatedAt: updated_at,
                deleted: deleted,
                signature: Data()
            )
        }
    }

    var eventFields: Messaging.EventFields {
        Messaging.EventFields(
            title: title,
            notes: notes,
            location: location,
            startUnix: start_unix,
            endUnix: end_unix,
            timezone: timezone,
            allDay: all_day,
            rrule: rrule
        )
    }
}

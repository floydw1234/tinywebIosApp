import Foundation

/// Protobuf message types mirroring `webui/src/utils/protobuf.ts`
/// and `tinywebrust-assembly/proto/*.proto`. Decoding is tolerant:
/// unknown fields are skipped and missing fields take proto3
/// defaults. Encoding applies proto3 elision via ProtobufWriter.

public struct MessageHeader: Equatable {
    public var version: UInt32
    public var timestamp: UInt64
    public var senderPubkey: Data
    public var recipientsPubkey: [Data]
    public var groupId: Data?

    public init(
        version: UInt32 = 1,
        timestamp: UInt64 = 0,
        senderPubkey: Data = Data(),
        recipientsPubkey: [Data] = [],
        groupId: Data? = nil
    ) {
        self.version = version
        self.timestamp = timestamp
        self.senderPubkey = senderPubkey
        self.recipientsPubkey = recipientsPubkey
        self.groupId = groupId
    }

    public func encoded() -> Data {
        var w = ProtobufWriter()
        w.writeUInt32Field(1, version)
        w.writeUInt64Field(2, timestamp)
        w.writeBytesField(3, senderPubkey)
        w.writeRepeatedBytesField(4, recipientsPubkey)
        w.writeBytesField(5, groupId ?? Data())
        return w.data
    }

    public init(decoding data: Data) throws {
        self.init()
        var r = ProtobufReader(data)
        while !r.isAtEnd {
            let tag = try r.readTag()
            switch (tag.fieldNumber, tag.wireType) {
            case (1, 0): version = UInt32(truncatingIfNeeded: try r.readVarint())
            case (2, 0): timestamp = try r.readVarint()
            case (3, 2): senderPubkey = try r.readLengthDelimited()
            case (4, 2): recipientsPubkey.append(try r.readLengthDelimited())
            case (5, 2):
                let value = try r.readLengthDelimited()
                groupId = value.isEmpty ? nil : value
            default: try r.skipField(wireType: tag.wireType)
            }
        }
    }
}

public struct EnvelopeHeader: Equatable {
    public var version: UInt32
    public var contentType: UInt32
    public var schemaVersion: UInt32
    public var timestamp: UInt64
    public var senderPubkey: Data
    public var recipientsPubkey: [Data]
    public var groupId: Data?

    public init(
        version: UInt32 = 1,
        contentType: UInt32 = 0,
        schemaVersion: UInt32 = 1,
        timestamp: UInt64 = 0,
        senderPubkey: Data = Data(),
        recipientsPubkey: [Data] = [],
        groupId: Data? = nil
    ) {
        self.version = version
        self.contentType = contentType
        self.schemaVersion = schemaVersion
        self.timestamp = timestamp
        self.senderPubkey = senderPubkey
        self.recipientsPubkey = recipientsPubkey
        self.groupId = groupId
    }

    public func encoded() -> Data {
        var w = ProtobufWriter()
        w.writeUInt32Field(1, version)
        w.writeUInt32Field(2, contentType)
        w.writeUInt32Field(3, schemaVersion)
        w.writeUInt64Field(4, timestamp)
        w.writeBytesField(5, senderPubkey)
        w.writeRepeatedBytesField(6, recipientsPubkey)
        w.writeBytesField(7, groupId ?? Data())
        return w.data
    }

    public init(decoding data: Data) throws {
        self.init()
        var r = ProtobufReader(data)
        while !r.isAtEnd {
            let tag = try r.readTag()
            switch (tag.fieldNumber, tag.wireType) {
            case (1, 0): version = UInt32(truncatingIfNeeded: try r.readVarint())
            case (2, 0): contentType = UInt32(truncatingIfNeeded: try r.readVarint())
            case (3, 0): schemaVersion = UInt32(truncatingIfNeeded: try r.readVarint())
            case (4, 0): timestamp = try r.readVarint()
            case (5, 2): senderPubkey = try r.readLengthDelimited()
            case (6, 2): recipientsPubkey.append(try r.readLengthDelimited())
            case (7, 2):
                let value = try r.readLengthDelimited()
                groupId = value.isEmpty ? nil : value
            default: try r.skipField(wireType: tag.wireType)
            }
        }
    }
}

/// One per-recipient key wrap (MessageRecipientKeyWrap /
/// RecipientKeyWrap / ClientRequestKeyWrap share this layout).
public struct KeyWrap: Equatable {
    public var recipientPubkey: Data
    public var keyNonce: Data
    public var wrappedKey: Data

    public init(recipientPubkey: Data = Data(), keyNonce: Data = Data(), wrappedKey: Data = Data()) {
        self.recipientPubkey = recipientPubkey
        self.keyNonce = keyNonce
        self.wrappedKey = wrappedKey
    }

    public func encoded() -> Data {
        var w = ProtobufWriter()
        w.writeBytesField(1, recipientPubkey)
        w.writeBytesField(2, keyNonce)
        w.writeBytesField(3, wrappedKey)
        return w.data
    }

    public init(decoding data: Data) throws {
        self.init()
        var r = ProtobufReader(data)
        while !r.isAtEnd {
            let tag = try r.readTag()
            switch (tag.fieldNumber, tag.wireType) {
            case (1, 2): recipientPubkey = try r.readLengthDelimited()
            case (2, 2): keyNonce = try r.readLengthDelimited()
            case (3, 2): wrappedKey = try r.readLengthDelimited()
            default: try r.skipField(wireType: tag.wireType)
            }
        }
    }
}

/// The raw Message wire form (message.proto fields 1-8).
public struct Message: Equatable {
    public var header: MessageHeader
    public var payloadNonce: Data
    public var ephemeralPubkey: Data
    public var payloadCiphertext: Data
    public var keywraps: [KeyWrap]
    public var signature: Data
    public var sessionId: Data
    public var messageIndex: UInt64
    /// A one-on-one message's key, locked once more for each person who
    /// reads the chat without being in it (`ChatReaders`). Set, even when
    /// empty, on everything this app sends to one person; never on what
    /// the box sends back. No part of the signature.
    public var oversight: [KeyWrap]?

    public init(
        header: MessageHeader = MessageHeader(),
        payloadNonce: Data = Data(),
        ephemeralPubkey: Data = Data(),
        payloadCiphertext: Data = Data(),
        keywraps: [KeyWrap] = [],
        signature: Data = Data(),
        sessionId: Data = Data(),
        messageIndex: UInt64 = 0,
        oversight: [KeyWrap]? = nil
    ) {
        self.header = header
        self.payloadNonce = payloadNonce
        self.ephemeralPubkey = ephemeralPubkey
        self.payloadCiphertext = payloadCiphertext
        self.keywraps = keywraps
        self.signature = signature
        self.sessionId = sessionId
        self.messageIndex = messageIndex
        self.oversight = oversight
    }

    /// Builds a Message from an EncryptedPayload, mirroring
    /// `serializeMessage` in protobuf.ts: keywraps are aligned to
    /// header recipient order, and omitted entirely for session
    /// messages (non-empty sessionId).
    public init(
        header: MessageHeader,
        encryptedPayload: EncryptedPayload,
        signature: Data,
        sessionId: Data = Data(),
        messageIndex: UInt64 = 0
    ) {
        self.header = header
        self.payloadNonce = encryptedPayload.nonce
        self.ephemeralPubkey = encryptedPayload.ephemeralPubkey
        self.payloadCiphertext = encryptedPayload.ciphertext
        if sessionId.isEmpty {
            self.keywraps = header.recipientsPubkey.enumerated().map { index, recipient in
                KeyWrap(
                    recipientPubkey: recipient,
                    keyNonce: index < encryptedPayload.keyNonces.count ? encryptedPayload.keyNonces[index] : Data(),
                    wrappedKey: index < encryptedPayload.encryptedKeys.count ? encryptedPayload.encryptedKeys[index] : Data()
                )
            }
        } else {
            self.keywraps = []
        }
        self.signature = signature
        self.sessionId = sessionId
        self.messageIndex = messageIndex
    }

    /// Rebuilds the EncryptedPayload, aligning wrapped keys to the
    /// header recipient order as `payloadFromParts` does.
    public var encryptedPayload: EncryptedPayload {
        var payload = EncryptedPayload.empty
        payload.ciphertext = payloadCiphertext
        payload.nonce = payloadNonce
        payload.ephemeralPubkey = ephemeralPubkey
        payload.numRecipients = header.recipientsPubkey.count
        for recipient in header.recipientsPubkey {
            if let wrap = keywraps.first(where: { $0.recipientPubkey == recipient }) {
                payload.encryptedKeys.append(wrap.wrappedKey)
                payload.keyNonces.append(wrap.keyNonce)
            } else {
                payload.encryptedKeys.append(Data())
                payload.keyNonces.append(Data())
            }
        }
        return payload
    }

    public func encoded() -> Data {
        var w = ProtobufWriter()
        w.writeMessageField(1, header.encoded())
        w.writeBytesField(2, payloadNonce)
        w.writeBytesField(3, ephemeralPubkey)
        w.writeBytesField(4, payloadCiphertext)
        for wrap in keywraps {
            w.writeMessageField(5, wrap.encoded())
        }
        w.writeBytesField(6, signature)
        w.writeBytesField(7, sessionId)
        w.writeUInt64Field(8, messageIndex)
        if let oversight {
            var copies = ProtobufWriter()
            for wrap in oversight { copies.writeMessageField(1, wrap.encoded()) }
            w.writeMessageField(9, copies.data)
        }
        return w.data
    }

    public init(decoding data: Data) throws {
        self.init()
        var r = ProtobufReader(data)
        while !r.isAtEnd {
            let tag = try r.readTag()
            switch (tag.fieldNumber, tag.wireType) {
            case (1, 2): header = try MessageHeader(decoding: r.readLengthDelimited())
            case (2, 2): payloadNonce = try r.readLengthDelimited()
            case (3, 2): ephemeralPubkey = try r.readLengthDelimited()
            case (4, 2): payloadCiphertext = try r.readLengthDelimited()
            case (5, 2): keywraps.append(try KeyWrap(decoding: r.readLengthDelimited()))
            case (6, 2): signature = try r.readLengthDelimited()
            case (7, 2): sessionId = try r.readLengthDelimited()
            case (8, 0): messageIndex = try r.readVarint()
            case (9, 2):
                var wraps: [KeyWrap] = []
                var copies = ProtobufReader(try r.readLengthDelimited())
                while !copies.isAtEnd {
                    let tag = try copies.readTag()
                    if tag.fieldNumber == 1, tag.wireType == 2 {
                        wraps.append(try KeyWrap(decoding: copies.readLengthDelimited()))
                    } else {
                        try copies.skipField(wireType: tag.wireType)
                    }
                }
                oversight = wraps
            default: try r.skipField(wireType: tag.wireType)
            }
        }
    }
}

/// Who reads a one-on-one chat without being in it, as the box says with
/// the chat's messages (`ChatReaders` in message.proto): the parents of a
/// kid in it who is monitored at full access, and the family's box itself
/// if it checks messages for safety. An older box says nothing, and lets
/// nobody else read.
public struct ChatReaders: Equatable {
    public struct Reader: Equatable {
        public var pubkey: Data
        public var isBox: Bool

        public init(pubkey: Data, isBox: Bool = false) {
            self.pubkey = pubkey
            self.isBox = isBox
        }
    }

    public var readers: [Reader]
    /// Who of the two in the chat is monitored.
    public var monitored: [Data]

    public init(readers: [Reader] = [], monitored: [Data] = []) {
        self.readers = readers
        self.monitored = monitored
    }

    public func encoded() -> Data {
        var w = ProtobufWriter()
        for reader in readers {
            var one = ProtobufWriter()
            one.writeBytesField(1, reader.pubkey)
            one.writeUInt32Field(2, reader.isBox ? 1 : 0)
            w.writeMessageField(1, one.data)
        }
        for key in monitored { w.writeBytesField(2, key) }
        return w.data
    }

    public init(decoding data: Data) throws {
        self.init()
        var r = ProtobufReader(data)
        while !r.isAtEnd {
            let tag = try r.readTag()
            switch (tag.fieldNumber, tag.wireType) {
            case (1, 2):
                var reader = Reader(pubkey: Data())
                var one = ProtobufReader(try r.readLengthDelimited())
                while !one.isAtEnd {
                    let field = try one.readTag()
                    switch (field.fieldNumber, field.wireType) {
                    case (1, 2): reader.pubkey = try one.readLengthDelimited()
                    case (2, 0): reader.isBox = try one.readVarint() != 0
                    default: try one.skipField(wireType: field.wireType)
                    }
                }
                readers.append(reader)
            case (2, 2): monitored.append(try r.readLengthDelimited())
            default: try r.skipField(wireType: tag.wireType)
            }
        }
    }
}

public struct MessageList: Equatable {
    public var messages: [Message]
    public var totalCount: UInt32
    /// Sent with the messages between two people.
    public var readers: ChatReaders?
    /// Where the page before this one ends, to ask for it with. Empty
    /// when this one reaches the chat's beginning, and from a box that
    /// knows no pages.
    public var older = ""

    public init(messages: [Message] = [], totalCount: UInt32 = 0, readers: ChatReaders? = nil, older: String = "") {
        self.messages = messages
        self.totalCount = totalCount
        self.readers = readers
        self.older = older
    }

    public func encoded() -> Data {
        var w = ProtobufWriter()
        for message in messages {
            w.writeMessageField(1, message.encoded())
        }
        w.writeUInt32Field(2, totalCount)
        if let readers { w.writeMessageField(3, readers.encoded()) }
        w.writeStringField(4, older)
        return w.data
    }

    public init(decoding data: Data) throws {
        self.init()
        var r = ProtobufReader(data)
        while !r.isAtEnd {
            let tag = try r.readTag()
            switch (tag.fieldNumber, tag.wireType) {
            case (1, 2): messages.append(try Message(decoding: r.readLengthDelimited()))
            case (2, 0): totalCount = UInt32(truncatingIfNeeded: try r.readVarint())
            case (3, 2): readers = try ChatReaders(decoding: r.readLengthDelimited())
            case (4, 2): older = String(decoding: try r.readLengthDelimited(), as: UTF8.self)
            default: try r.skipField(wireType: tag.wireType)
            }
        }
    }
}

/// The raw Envelope wire form (envelope.proto). Group key shares
/// and calendar events ride this layout with the payload in the
/// clear, so the fields are carried verbatim.
public struct Envelope: Equatable {
    public var header: EnvelopeHeader
    public var payloadNonce: Data
    public var ephemeralPubkey: Data
    public var payloadCiphertext: Data
    public var keywraps: [KeyWrap]
    public var signature: Data

    public init(
        header: EnvelopeHeader = EnvelopeHeader(),
        payloadNonce: Data = Data(),
        ephemeralPubkey: Data = Data(),
        payloadCiphertext: Data = Data(),
        keywraps: [KeyWrap] = [],
        signature: Data = Data()
    ) {
        self.header = header
        self.payloadNonce = payloadNonce
        self.ephemeralPubkey = ephemeralPubkey
        self.payloadCiphertext = payloadCiphertext
        self.keywraps = keywraps
        self.signature = signature
    }

    /// Builds an Envelope from an EncryptedPayload, mirroring
    /// `serializeEnvelope` in protobuf.ts.
    public init(header: EnvelopeHeader, encryptedPayload: EncryptedPayload, signature: Data) {
        self.header = header
        self.payloadNonce = encryptedPayload.nonce
        self.ephemeralPubkey = encryptedPayload.ephemeralPubkey
        self.payloadCiphertext = encryptedPayload.ciphertext
        self.keywraps = header.recipientsPubkey.enumerated().map { index, recipient in
            KeyWrap(
                recipientPubkey: recipient,
                keyNonce: index < encryptedPayload.keyNonces.count ? encryptedPayload.keyNonces[index] : Data(),
                wrappedKey: index < encryptedPayload.encryptedKeys.count ? encryptedPayload.encryptedKeys[index] : Data()
            )
        }
        self.signature = signature
    }

    /// Rebuilds the EncryptedPayload aligned to header recipient order.
    public var encryptedPayload: EncryptedPayload {
        var payload = EncryptedPayload.empty
        payload.ciphertext = payloadCiphertext
        payload.nonce = payloadNonce
        payload.ephemeralPubkey = ephemeralPubkey
        payload.numRecipients = header.recipientsPubkey.count
        for recipient in header.recipientsPubkey {
            if let wrap = keywraps.first(where: { $0.recipientPubkey == recipient }) {
                payload.encryptedKeys.append(wrap.wrappedKey)
                payload.keyNonces.append(wrap.keyNonce)
            } else {
                payload.encryptedKeys.append(Data())
                payload.keyNonces.append(Data())
            }
        }
        return payload
    }

    public func encoded() -> Data {
        var w = ProtobufWriter()
        w.writeMessageField(1, header.encoded())
        w.writeBytesField(2, payloadNonce)
        w.writeBytesField(3, ephemeralPubkey)
        w.writeBytesField(4, payloadCiphertext)
        for wrap in keywraps {
            w.writeMessageField(5, wrap.encoded())
        }
        w.writeBytesField(6, signature)
        return w.data
    }

    public init(decoding data: Data) throws {
        self.init()
        var r = ProtobufReader(data)
        while !r.isAtEnd {
            let tag = try r.readTag()
            switch (tag.fieldNumber, tag.wireType) {
            case (1, 2): header = try EnvelopeHeader(decoding: r.readLengthDelimited())
            case (2, 2): payloadNonce = try r.readLengthDelimited()
            case (3, 2): ephemeralPubkey = try r.readLengthDelimited()
            case (4, 2): payloadCiphertext = try r.readLengthDelimited()
            case (5, 2): keywraps.append(try KeyWrap(decoding: r.readLengthDelimited()))
            case (6, 2): signature = try r.readLengthDelimited()
            default: try r.skipField(wireType: tag.wireType)
            }
        }
    }
}

public struct DeviceCertificate: Equatable {
    public var memberPubkey: Data
    public var devicePubkey: Data
    public var label: String
    public var issuedAt: UInt64
    public var expiresAt: UInt64
    public var signature: Data

    public init(
        memberPubkey: Data = Data(),
        devicePubkey: Data = Data(),
        label: String = "",
        issuedAt: UInt64 = 0,
        expiresAt: UInt64 = 0,
        signature: Data = Data()
    ) {
        self.memberPubkey = memberPubkey
        self.devicePubkey = devicePubkey
        self.label = label
        self.issuedAt = issuedAt
        self.expiresAt = expiresAt
        self.signature = signature
    }

    public func encoded() -> Data {
        var w = ProtobufWriter()
        w.writeBytesField(1, memberPubkey)
        w.writeBytesField(2, devicePubkey)
        w.writeStringField(3, label)
        w.writeUInt64Field(4, issuedAt)
        w.writeUInt64Field(5, expiresAt)
        w.writeBytesField(6, signature)
        return w.data
    }

    public init(decoding data: Data) throws {
        self.init()
        var r = ProtobufReader(data)
        while !r.isAtEnd {
            let tag = try r.readTag()
            switch (tag.fieldNumber, tag.wireType) {
            case (1, 2): memberPubkey = try r.readLengthDelimited()
            case (2, 2): devicePubkey = try r.readLengthDelimited()
            case (3, 2): label = String(decoding: try r.readLengthDelimited(), as: UTF8.self)
            case (4, 0): issuedAt = try r.readVarint()
            case (5, 0): expiresAt = try r.readVarint()
            case (6, 2): signature = try r.readLengthDelimited()
            default: try r.skipField(wireType: tag.wireType)
            }
        }
    }
}

public struct GroupKeyShare: Equatable {
    public var groupId: Data
    public var sessionId: Data
    public var senderMemberPubkey: Data
    public var senderDevicePubkey: Data
    public var recipientMemberPubkey: Data
    public var recipientDevicePubkey: Data
    public var createdAt: UInt64
    public var wrappedKeyHash: Data
    public var signature: Data

    public init(
        groupId: Data = Data(),
        sessionId: Data = Data(),
        senderMemberPubkey: Data = Data(),
        senderDevicePubkey: Data = Data(),
        recipientMemberPubkey: Data = Data(),
        recipientDevicePubkey: Data = Data(),
        createdAt: UInt64 = 0,
        wrappedKeyHash: Data = Data(),
        signature: Data = Data()
    ) {
        self.groupId = groupId
        self.sessionId = sessionId
        self.senderMemberPubkey = senderMemberPubkey
        self.senderDevicePubkey = senderDevicePubkey
        self.recipientMemberPubkey = recipientMemberPubkey
        self.recipientDevicePubkey = recipientDevicePubkey
        self.createdAt = createdAt
        self.wrappedKeyHash = wrappedKeyHash
        self.signature = signature
    }

    public func encoded() -> Data {
        var w = ProtobufWriter()
        w.writeBytesField(1, groupId)
        w.writeBytesField(2, sessionId)
        w.writeBytesField(3, senderMemberPubkey)
        w.writeBytesField(4, senderDevicePubkey)
        w.writeBytesField(5, recipientMemberPubkey)
        w.writeBytesField(6, recipientDevicePubkey)
        w.writeUInt64Field(7, createdAt)
        w.writeBytesField(8, wrappedKeyHash)
        w.writeBytesField(9, signature)
        return w.data
    }

    public init(decoding data: Data) throws {
        self.init()
        var r = ProtobufReader(data)
        while !r.isAtEnd {
            let tag = try r.readTag()
            switch (tag.fieldNumber, tag.wireType) {
            case (1, 2): groupId = try r.readLengthDelimited()
            case (2, 2): sessionId = try r.readLengthDelimited()
            case (3, 2): senderMemberPubkey = try r.readLengthDelimited()
            case (4, 2): senderDevicePubkey = try r.readLengthDelimited()
            case (5, 2): recipientMemberPubkey = try r.readLengthDelimited()
            case (6, 2): recipientDevicePubkey = try r.readLengthDelimited()
            case (7, 0): createdAt = try r.readVarint()
            case (8, 2): wrappedKeyHash = try r.readLengthDelimited()
            case (9, 2): signature = try r.readLengthDelimited()
            default: try r.skipField(wireType: tag.wireType)
            }
        }
    }
}

/// A group key as a person saves it for their next phone
/// (content.proto SavedGroupKey). The key itself is the envelope's one
/// key wrap, sealed to the person's own key.
public struct SavedGroupKey: Equatable {
    public var groupId = Data()
    public var sessionId = Data()
    public var senderMemberPubkey = Data()
    public var senderDevicePubkey = Data()
    /// The wrapped key opens this message and every later one.
    public var startIndex: UInt64 = 0
    /// The keys of the messages before it, sealed. Empty when there are none.
    public var earlier = Data()
    public var wrappedKeyHash = Data()

    public init() {}

    public func encoded() -> Data {
        var w = ProtobufWriter()
        w.writeBytesField(1, groupId)
        w.writeBytesField(2, sessionId)
        w.writeBytesField(3, senderMemberPubkey)
        w.writeBytesField(4, senderDevicePubkey)
        w.writeUInt64Field(5, startIndex)
        w.writeBytesField(6, earlier)
        w.writeBytesField(7, wrappedKeyHash)
        return w.data
    }

    public init(decoding data: Data) throws {
        self.init()
        var r = ProtobufReader(data)
        while !r.isAtEnd {
            let tag = try r.readTag()
            switch (tag.fieldNumber, tag.wireType) {
            case (1, 2): groupId = try r.readLengthDelimited()
            case (2, 2): sessionId = try r.readLengthDelimited()
            case (3, 2): senderMemberPubkey = try r.readLengthDelimited()
            case (4, 2): senderDevicePubkey = try r.readLengthDelimited()
            case (5, 0): startIndex = try r.readVarint()
            case (6, 2): earlier = try r.readLengthDelimited()
            case (7, 2): wrappedKeyHash = try r.readLengthDelimited()
            default: try r.skipField(wireType: tag.wireType)
            }
        }
    }
}

/// Group chat plaintext (content.proto GroupMessage).
public struct GroupMessage: Equatable {
    public var text: String
    public var groupId: Data
    public var mediaRef: Data
    public var replyToTimestamp: UInt64

    public init(text: String = "", groupId: Data = Data(), mediaRef: Data = Data(), replyToTimestamp: UInt64 = 0) {
        self.text = text
        self.groupId = groupId
        self.mediaRef = mediaRef
        self.replyToTimestamp = replyToTimestamp
    }

    public func encoded() -> Data {
        var w = ProtobufWriter()
        w.writeStringField(1, text)
        w.writeBytesField(2, groupId)
        w.writeBytesField(3, mediaRef)
        w.writeUInt64Field(4, replyToTimestamp)
        return w.data
    }

    public init(decoding data: Data) throws {
        self.init()
        var r = ProtobufReader(data)
        while !r.isAtEnd {
            let tag = try r.readTag()
            switch (tag.fieldNumber, tag.wireType) {
            case (1, 2): text = String(decoding: try r.readLengthDelimited(), as: UTF8.self)
            case (2, 2): groupId = try r.readLengthDelimited()
            case (3, 2): mediaRef = try r.readLengthDelimited()
            case (4, 0): replyToTimestamp = try r.readVarint()
            default: try r.skipField(wireType: tag.wireType)
            }
        }
    }
}

public struct CalendarEvent: Equatable {
    public var eventId: Data
    public var title: String
    public var notes: String
    public var location: String
    public var startUnix: Int64
    public var endUnix: Int64
    public var timezone: String
    public var allDay: Bool
    public var rrule: String
    public var createdBy: Data
    public var actorMemberPubkey: Data
    public var actorDevicePubkey: Data
    public var createdAt: UInt64
    public var updatedAt: UInt64
    public var deleted: Bool
    public var signature: Data

    public init(
        eventId: Data = Data(),
        title: String = "",
        notes: String = "",
        location: String = "",
        startUnix: Int64 = 0,
        endUnix: Int64 = 0,
        timezone: String = "",
        allDay: Bool = false,
        rrule: String = "",
        createdBy: Data = Data(),
        actorMemberPubkey: Data = Data(),
        actorDevicePubkey: Data = Data(),
        createdAt: UInt64 = 0,
        updatedAt: UInt64 = 0,
        deleted: Bool = false,
        signature: Data = Data()
    ) {
        self.eventId = eventId
        self.title = title
        self.notes = notes
        self.location = location
        self.startUnix = startUnix
        self.endUnix = endUnix
        self.timezone = timezone
        self.allDay = allDay
        self.rrule = rrule
        self.createdBy = createdBy
        self.actorMemberPubkey = actorMemberPubkey
        self.actorDevicePubkey = actorDevicePubkey
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.deleted = deleted
        self.signature = signature
    }

    public func encoded() -> Data {
        var w = ProtobufWriter()
        w.writeBytesField(1, eventId)
        w.writeStringField(2, title)
        w.writeStringField(3, notes)
        w.writeStringField(4, location)
        w.writeInt64Field(5, startUnix)
        w.writeInt64Field(6, endUnix)
        w.writeStringField(7, timezone)
        w.writeBoolField(8, allDay)
        w.writeStringField(9, rrule)
        w.writeBytesField(10, createdBy)
        w.writeBytesField(11, actorMemberPubkey)
        w.writeBytesField(12, actorDevicePubkey)
        w.writeUInt64Field(13, createdAt)
        w.writeUInt64Field(14, updatedAt)
        w.writeBoolField(15, deleted)
        w.writeBytesField(16, signature)
        return w.data
    }

    public init(decoding data: Data) throws {
        self.init()
        var r = ProtobufReader(data)
        while !r.isAtEnd {
            let tag = try r.readTag()
            switch (tag.fieldNumber, tag.wireType) {
            case (1, 2): eventId = try r.readLengthDelimited()
            case (2, 2): title = String(decoding: try r.readLengthDelimited(), as: UTF8.self)
            case (3, 2): notes = String(decoding: try r.readLengthDelimited(), as: UTF8.self)
            case (4, 2): location = String(decoding: try r.readLengthDelimited(), as: UTF8.self)
            case (5, 0): startUnix = Int64(bitPattern: try r.readVarint())
            case (6, 0): endUnix = Int64(bitPattern: try r.readVarint())
            case (7, 2): timezone = String(decoding: try r.readLengthDelimited(), as: UTF8.self)
            case (8, 0): allDay = try r.readVarint() != 0
            case (9, 2): rrule = String(decoding: try r.readLengthDelimited(), as: UTF8.self)
            case (10, 2): createdBy = try r.readLengthDelimited()
            case (11, 2): actorMemberPubkey = try r.readLengthDelimited()
            case (12, 2): actorDevicePubkey = try r.readLengthDelimited()
            case (13, 0): createdAt = try r.readVarint()
            case (14, 0): updatedAt = try r.readVarint()
            case (15, 0): deleted = try r.readVarint() != 0
            case (16, 2): signature = try r.readLengthDelimited()
            default: try r.skipField(wireType: tag.wireType)
            }
        }
    }
}

/// A tapback-style reaction to one thread item (content type
/// 163, `MessageReaction`): the newest record per
/// (target_id, actor_member_pubkey) wins on the node.
public struct MessageReaction: Equatable {
    public var targetId: String
    public var context: String
    public var emoji: String // "" when removed
    public var removed: Bool
    public var updatedAt: UInt64
    public var actorMemberPubkey: Data
    public var actorDevicePubkey: Data
    public var signature: Data

    public init(
        targetId: String = "",
        context: String = "",
        emoji: String = "",
        removed: Bool = false,
        updatedAt: UInt64 = 0,
        actorMemberPubkey: Data = Data(),
        actorDevicePubkey: Data = Data(),
        signature: Data = Data()
    ) {
        self.targetId = targetId
        self.context = context
        self.emoji = emoji
        self.removed = removed
        self.updatedAt = updatedAt
        self.actorMemberPubkey = actorMemberPubkey
        self.actorDevicePubkey = actorDevicePubkey
        self.signature = signature
    }

    public func encoded() -> Data {
        var w = ProtobufWriter()
        w.writeStringField(1, targetId)
        w.writeStringField(2, context)
        w.writeStringField(3, emoji)
        w.writeBoolField(4, removed)
        w.writeUInt64Field(5, updatedAt)
        w.writeBytesField(6, actorMemberPubkey)
        w.writeBytesField(7, actorDevicePubkey)
        w.writeBytesField(8, signature)
        return w.data
    }

    public init(decoding data: Data) throws {
        self.init()
        var r = ProtobufReader(data)
        while !r.isAtEnd {
            let tag = try r.readTag()
            switch (tag.fieldNumber, tag.wireType) {
            case (1, 2): targetId = String(decoding: try r.readLengthDelimited(), as: UTF8.self)
            case (2, 2): context = String(decoding: try r.readLengthDelimited(), as: UTF8.self)
            case (3, 2): emoji = String(decoding: try r.readLengthDelimited(), as: UTF8.self)
            case (4, 0): removed = try r.readVarint() != 0
            case (5, 0): updatedAt = try r.readVarint()
            case (6, 2): actorMemberPubkey = try r.readLengthDelimited()
            case (7, 2): actorDevicePubkey = try r.readLengthDelimited()
            case (8, 2): signature = try r.readLengthDelimited()
            default: try r.skipField(wireType: tag.wireType)
            }
        }
    }
}

/// One member's current location (content type 164,
/// `MemberLocation`): the newest record per member wins on the
/// node; `sharingOff` is the tombstone that clears it.
public struct MemberLocation: Equatable {
    public var latitude: Double
    public var longitude: Double
    public var accuracy: Double // meters
    public var updatedAt: UInt64 // seconds
    public var actorMemberPubkey: Data
    public var actorDevicePubkey: Data
    public var signature: Data
    public var sharingOff: Bool

    public init(
        latitude: Double = 0,
        longitude: Double = 0,
        accuracy: Double = 0,
        updatedAt: UInt64 = 0,
        actorMemberPubkey: Data = Data(),
        actorDevicePubkey: Data = Data(),
        signature: Data = Data(),
        sharingOff: Bool = false
    ) {
        self.latitude = latitude
        self.longitude = longitude
        self.accuracy = accuracy
        self.updatedAt = updatedAt
        self.actorMemberPubkey = actorMemberPubkey
        self.actorDevicePubkey = actorDevicePubkey
        self.signature = signature
        self.sharingOff = sharingOff
    }

    public func encoded() -> Data {
        var w = ProtobufWriter()
        w.writeDoubleField(1, latitude)
        w.writeDoubleField(2, longitude)
        w.writeDoubleField(3, accuracy)
        w.writeUInt64Field(4, updatedAt)
        w.writeBytesField(5, actorMemberPubkey)
        w.writeBytesField(6, actorDevicePubkey)
        w.writeBytesField(7, signature)
        w.writeBoolField(8, sharingOff)
        return w.data
    }

    public init(decoding data: Data) throws {
        self.init()
        var r = ProtobufReader(data)
        while !r.isAtEnd {
            let tag = try r.readTag()
            switch (tag.fieldNumber, tag.wireType) {
            case (1, 1): latitude = try r.readDouble()
            case (2, 1): longitude = try r.readDouble()
            case (3, 1): accuracy = try r.readDouble()
            case (4, 0): updatedAt = try r.readVarint()
            case (5, 2): actorMemberPubkey = try r.readLengthDelimited()
            case (6, 2): actorDevicePubkey = try r.readLengthDelimited()
            case (7, 2): signature = try r.readLengthDelimited()
            case (8, 0): sharingOff = try r.readVarint() != 0
            default: try r.skipField(wireType: tag.wireType)
            }
        }
    }
}

/// One member's playback progress for one watch item
/// (content type 167, `WatchProgress`): fields item_id=1
/// (16 bytes), position_seconds=2, watched=3, updated_at=4,
/// actor_member_pubkey=5, actor_device_pubkey=6, signature=7.
public struct WatchProgress: Equatable {
    public var itemId: Data
    public var positionSeconds: UInt64
    public var watched: Bool
    public var updatedAt: UInt64
    public var actorMemberPubkey: Data
    public var actorDevicePubkey: Data
    public var signature: Data

    public init(
        itemId: Data = Data(),
        positionSeconds: UInt64 = 0,
        watched: Bool = false,
        updatedAt: UInt64 = 0,
        actorMemberPubkey: Data = Data(),
        actorDevicePubkey: Data = Data(),
        signature: Data = Data()
    ) {
        self.itemId = itemId
        self.positionSeconds = positionSeconds
        self.watched = watched
        self.updatedAt = updatedAt
        self.actorMemberPubkey = actorMemberPubkey
        self.actorDevicePubkey = actorDevicePubkey
        self.signature = signature
    }

    public func encoded() -> Data {
        var w = ProtobufWriter()
        w.writeBytesField(1, itemId)
        w.writeUInt64Field(2, positionSeconds)
        w.writeBoolField(3, watched)
        w.writeUInt64Field(4, updatedAt)
        w.writeBytesField(5, actorMemberPubkey)
        w.writeBytesField(6, actorDevicePubkey)
        w.writeBytesField(7, signature)
        return w.data
    }

    public init(decoding data: Data) throws {
        self.init()
        var r = ProtobufReader(data)
        while !r.isAtEnd {
            let tag = try r.readTag()
            switch (tag.fieldNumber, tag.wireType) {
            case (1, 2): itemId = try r.readLengthDelimited()
            case (2, 0): positionSeconds = try r.readVarint()
            case (3, 0): watched = try r.readVarint() != 0
            case (4, 0): updatedAt = try r.readVarint()
            case (5, 2): actorMemberPubkey = try r.readLengthDelimited()
            case (6, 2): actorDevicePubkey = try r.readLengthDelimited()
            case (7, 2): signature = try r.readLengthDelimited()
            default: try r.skipField(wireType: tag.wireType)
            }
        }
    }
}

public extension Message {
    /// The thread-item id reactions and replies point at. One
    /// construction for every thread: group rows already use it
    /// (`GroupThreadItem.id` in AppModel.loadGroupThread), and a
    /// direct message uses the same fields (its sessionId is
    /// empty and its messageIndex is 0 on the wire).
    var threadItemId: String {
        "\(sessionId.twHex):\(header.senderPubkey.twHex):\(messageIndex):\(header.timestamp)"
    }
}

/// One call signal (content type 168, `CallSignal`): fields
/// call_id=1 (16 bytes), kind=2, from_member_pubkey=3,
/// from_device_pubkey=4, to_member_pubkey=5, to_device_pubkey=6,
/// media_fingerprint=7, payload=8, created_at=9, signature=10.
/// This mirrors `content.proto` (`CallSignal` in the box's
/// proto, and the Android client's `CallSignalData`) exactly:
/// there are no actor fields on this record — the sender is
/// named by from_member/from_device — and the 64-byte signature
/// sits in field 10, signed by the FROM device key over TWCALL.
/// Carrying the signature in any other field makes the box read
/// a short non-signature value in field 10 and reject every
/// signal as malformed.
public struct CallSignal: Equatable {
    public var callId: Data
    public var kind: String // invite | accept | decline | end | candidate
    public var fromMemberPubkey: Data
    public var fromDevicePubkey: Data
    public var toMemberPubkey: Data
    public var toDevicePubkey: Data
    public var mediaFingerprint: String
    public var payload: String // SDP, ICE candidate JSON, or ""
    public var createdAt: UInt64
    public var signature: Data

    public init(
        callId: Data = Data(),
        kind: String = "",
        fromMemberPubkey: Data = Data(),
        fromDevicePubkey: Data = Data(),
        toMemberPubkey: Data = Data(),
        toDevicePubkey: Data = Data(),
        mediaFingerprint: String = "",
        payload: String = "",
        createdAt: UInt64 = 0,
        signature: Data = Data()
    ) {
        self.callId = callId
        self.kind = kind
        self.fromMemberPubkey = fromMemberPubkey
        self.fromDevicePubkey = fromDevicePubkey
        self.toMemberPubkey = toMemberPubkey
        self.toDevicePubkey = toDevicePubkey
        self.mediaFingerprint = mediaFingerprint
        self.payload = payload
        self.createdAt = createdAt
        self.signature = signature
    }

    public func encoded() -> Data {
        var w = ProtobufWriter()
        w.writeBytesField(1, callId)
        w.writeStringField(2, kind)
        w.writeBytesField(3, fromMemberPubkey)
        w.writeBytesField(4, fromDevicePubkey)
        w.writeBytesField(5, toMemberPubkey)
        w.writeBytesField(6, toDevicePubkey)
        w.writeStringField(7, mediaFingerprint)
        w.writeStringField(8, payload)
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
            case (1, 2): callId = try r.readLengthDelimited()
            case (2, 2): kind = String(decoding: try r.readLengthDelimited(), as: UTF8.self)
            case (3, 2): fromMemberPubkey = try r.readLengthDelimited()
            case (4, 2): fromDevicePubkey = try r.readLengthDelimited()
            case (5, 2): toMemberPubkey = try r.readLengthDelimited()
            case (6, 2): toDevicePubkey = try r.readLengthDelimited()
            case (7, 2): mediaFingerprint = String(decoding: try r.readLengthDelimited(), as: UTF8.self)
            case (8, 2): payload = String(decoding: try r.readLengthDelimited(), as: UTF8.self)
            case (9, 0): createdAt = try r.readVarint()
            case (10, 2): signature = try r.readLengthDelimited()
            default: try r.skipField(wireType: tag.wireType)
            }
        }
    }
}

/// Shared TV state (content type 169, `TvState`): item_id=1
/// (16 bytes, empty = off), status=2, position_seconds=3,
/// stamped_at=4, remote_member_pubkey=5, remote_device_pubkey=6,
/// session_id=7 (16 bytes), updated_at=8, actor_member_pubkey=9,
/// actor_device_pubkey=10, signature=11, playback_rate=12.
public struct TvState: Equatable {
    public var itemId: Data
    public var status: String // "playing" | "paused" | "off"
    public var positionSeconds: UInt64
    public var stampedAt: UInt64
    public var remoteMemberPubkey: Data
    public var remoteDevicePubkey: Data
    public var sessionId: Data
    public var updatedAt: UInt64
    public var actorMemberPubkey: Data
    public var actorDevicePubkey: Data
    public var signature: Data
    /// Proto double field 12; 0 on the wire = effective 1.0×.
    public var playbackRate: Double

    public init(
        itemId: Data = Data(), status: String = "off", positionSeconds: UInt64 = 0,
        stampedAt: UInt64 = 0, remoteMemberPubkey: Data = Data(), remoteDevicePubkey: Data = Data(),
        sessionId: Data = Data(), updatedAt: UInt64 = 0,
        actorMemberPubkey: Data = Data(), actorDevicePubkey: Data = Data(), signature: Data = Data(),
        playbackRate: Double = 0
    ) {
        self.itemId = itemId; self.status = status; self.positionSeconds = positionSeconds
        self.stampedAt = stampedAt; self.remoteMemberPubkey = remoteMemberPubkey
        self.remoteDevicePubkey = remoteDevicePubkey; self.sessionId = sessionId
        self.updatedAt = updatedAt; self.actorMemberPubkey = actorMemberPubkey
        self.actorDevicePubkey = actorDevicePubkey; self.signature = signature
        self.playbackRate = playbackRate
    }

    public func encoded() -> Data {
        var w = ProtobufWriter()
        w.writeBytesField(1, itemId)
        w.writeStringField(2, status)
        w.writeUInt64Field(3, positionSeconds)
        w.writeUInt64Field(4, stampedAt)
        w.writeBytesField(5, remoteMemberPubkey)
        w.writeBytesField(6, remoteDevicePubkey)
        w.writeBytesField(7, sessionId)
        w.writeUInt64Field(8, updatedAt)
        w.writeBytesField(9, actorMemberPubkey)
        w.writeBytesField(10, actorDevicePubkey)
        w.writeBytesField(11, signature)
        w.writeDoubleField(12, playbackRate)
        return w.data
    }

    public init(decoding data: Data) throws {
        self.init()
        var r = ProtobufReader(data)
        while !r.isAtEnd {
            let tag = try r.readTag()
            switch (tag.fieldNumber, tag.wireType) {
            case (1, 2): itemId = try r.readLengthDelimited()
            case (2, 2): status = String(decoding: try r.readLengthDelimited(), as: UTF8.self)
            case (3, 0): positionSeconds = try r.readVarint()
            case (4, 0): stampedAt = try r.readVarint()
            case (5, 2): remoteMemberPubkey = try r.readLengthDelimited()
            case (6, 2): remoteDevicePubkey = try r.readLengthDelimited()
            case (7, 2): sessionId = try r.readLengthDelimited()
            case (8, 0): updatedAt = try r.readVarint()
            case (9, 2): actorMemberPubkey = try r.readLengthDelimited()
            case (10, 2): actorDevicePubkey = try r.readLengthDelimited()
            case (11, 2): signature = try r.readLengthDelimited()
            case (12, 1): playbackRate = try r.readDouble()
            default: try r.skipField(wireType: tag.wireType)
            }
        }
    }
}

/// One couch seat heartbeat (content type 170, `CouchSeat`):
/// session_id=1, seated=2, updated_at=3, actor_member=4,
/// actor_device=5, signature=6.
public struct CouchSeat: Equatable {
    public var sessionId: Data
    public var seated: Bool
    public var updatedAt: UInt64
    public var actorMemberPubkey: Data
    public var actorDevicePubkey: Data
    public var signature: Data

    public init(
        sessionId: Data = Data(), seated: Bool = false, updatedAt: UInt64 = 0,
        actorMemberPubkey: Data = Data(), actorDevicePubkey: Data = Data(), signature: Data = Data()
    ) {
        self.sessionId = sessionId; self.seated = seated; self.updatedAt = updatedAt
        self.actorMemberPubkey = actorMemberPubkey; self.actorDevicePubkey = actorDevicePubkey
        self.signature = signature
    }

    public func encoded() -> Data {
        var w = ProtobufWriter()
        w.writeBytesField(1, sessionId)
        w.writeBoolField(2, seated)
        w.writeUInt64Field(3, updatedAt)
        w.writeBytesField(4, actorMemberPubkey)
        w.writeBytesField(5, actorDevicePubkey)
        w.writeBytesField(6, signature)
        return w.data
    }

    public init(decoding data: Data) throws {
        self.init()
        var r = ProtobufReader(data)
        while !r.isAtEnd {
            let tag = try r.readTag()
            switch (tag.fieldNumber, tag.wireType) {
            case (1, 2): sessionId = try r.readLengthDelimited()
            case (2, 0): seated = try r.readVarint() != 0
            case (3, 0): updatedAt = try r.readVarint()
            case (4, 2): actorMemberPubkey = try r.readLengthDelimited()
            case (5, 2): actorDevicePubkey = try r.readLengthDelimited()
            case (6, 2): signature = try r.readLengthDelimited()
            default: try r.skipField(wireType: tag.wireType)
            }
        }
    }
}

/// One couch chat line (content type 171, `CouchChat`):
/// session_id=1, message_id=2, kind=3, text=4, created_at=5,
/// actor_member=6, actor_device=7, signature=8.
public struct CouchChat: Equatable {
    public var sessionId: Data
    public var messageId: Data
    public var kind: String // "text" | "remote_request"
    public var text: String
    public var createdAt: UInt64
    public var actorMemberPubkey: Data
    public var actorDevicePubkey: Data
    public var signature: Data

    public init(
        sessionId: Data = Data(), messageId: Data = Data(), kind: String = "text",
        text: String = "", createdAt: UInt64 = 0,
        actorMemberPubkey: Data = Data(), actorDevicePubkey: Data = Data(), signature: Data = Data()
    ) {
        self.sessionId = sessionId; self.messageId = messageId; self.kind = kind
        self.text = text; self.createdAt = createdAt
        self.actorMemberPubkey = actorMemberPubkey; self.actorDevicePubkey = actorDevicePubkey
        self.signature = signature
    }

    public func encoded() -> Data {
        var w = ProtobufWriter()
        w.writeBytesField(1, sessionId)
        w.writeBytesField(2, messageId)
        w.writeStringField(3, kind)
        w.writeStringField(4, text)
        w.writeUInt64Field(5, createdAt)
        w.writeBytesField(6, actorMemberPubkey)
        w.writeBytesField(7, actorDevicePubkey)
        w.writeBytesField(8, signature)
        return w.data
    }

    public init(decoding data: Data) throws {
        self.init()
        var r = ProtobufReader(data)
        while !r.isAtEnd {
            let tag = try r.readTag()
            switch (tag.fieldNumber, tag.wireType) {
            case (1, 2): sessionId = try r.readLengthDelimited()
            case (2, 2): messageId = try r.readLengthDelimited()
            case (3, 2): kind = String(decoding: try r.readLengthDelimited(), as: UTF8.self)
            case (4, 2): text = String(decoding: try r.readLengthDelimited(), as: UTF8.self)
            case (5, 0): createdAt = try r.readVarint()
            case (6, 2): actorMemberPubkey = try r.readLengthDelimited()
            case (7, 2): actorDevicePubkey = try r.readLengthDelimited()
            case (8, 2): signature = try r.readLengthDelimited()
            default: try r.skipField(wireType: tag.wireType)
            }
        }
    }
}

public struct ConversationMetadata: Equatable {
    public var groupId: Data
    public var senderMemberPubkey: Data
    public var recipientMemberPubkeys: [Data]
    public var messageTimestamp: UInt64
    public var sessionId: Data
    public var messageIndex: UInt64

    public init(
        groupId: Data = Data(),
        senderMemberPubkey: Data = Data(),
        recipientMemberPubkeys: [Data] = [],
        messageTimestamp: UInt64 = 0,
        sessionId: Data = Data(),
        messageIndex: UInt64 = 0
    ) {
        self.groupId = groupId
        self.senderMemberPubkey = senderMemberPubkey
        self.recipientMemberPubkeys = recipientMemberPubkeys
        self.messageTimestamp = messageTimestamp
        self.sessionId = sessionId
        self.messageIndex = messageIndex
    }

    public func encoded() -> Data {
        var w = ProtobufWriter()
        w.writeBytesField(1, groupId)
        w.writeBytesField(2, senderMemberPubkey)
        w.writeRepeatedBytesField(3, recipientMemberPubkeys)
        w.writeUInt64Field(4, messageTimestamp)
        w.writeBytesField(5, sessionId)
        w.writeUInt64Field(6, messageIndex)
        return w.data
    }

    public init(decoding data: Data) throws {
        self.init()
        var r = ProtobufReader(data)
        while !r.isAtEnd {
            let tag = try r.readTag()
            switch (tag.fieldNumber, tag.wireType) {
            case (1, 2): groupId = try r.readLengthDelimited()
            case (2, 2): senderMemberPubkey = try r.readLengthDelimited()
            case (3, 2): recipientMemberPubkeys.append(try r.readLengthDelimited())
            case (4, 0): messageTimestamp = try r.readVarint()
            case (5, 2): sessionId = try r.readLengthDelimited()
            case (6, 0): messageIndex = try r.readVarint()
            default: try r.skipField(wireType: tag.wireType)
            }
        }
    }
}

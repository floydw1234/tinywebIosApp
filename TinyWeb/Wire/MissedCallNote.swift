import Foundation

/// A missed-call note (content type 172, `MissedCallNote`): the
/// caller leaves it in the callee's room when a call does not
/// connect; it may carry a voice note as a blob. Signed by the
/// caller DEVICE key over TWMISS and carried in the clear (the
/// events/reactions precedent). Every note is a distinct record
/// (one per missed call); there is no version rule, and notes
/// are sticky — the node keeps them.
public struct MissedCallNote: Equatable {
    public var callId: Data // 16 bytes, the per-call id
    public var callerMemberPubkey: Data
    public var callerDevicePubkey: Data
    public var calleeMemberPubkey: Data
    public var createdAt: UInt64
    public var voiceBlobId: Data // empty = a plain missed-call note
    public var voiceDurationSeconds: UInt64 // 0 when no voice note
    public var voiceFormat: String // "m4a"; "" when no voice note
    public var signature: Data

    public init(
        callId: Data = Data(),
        callerMemberPubkey: Data = Data(),
        callerDevicePubkey: Data = Data(),
        calleeMemberPubkey: Data = Data(),
        createdAt: UInt64 = 0,
        voiceBlobId: Data = Data(),
        voiceDurationSeconds: UInt64 = 0,
        voiceFormat: String = "",
        signature: Data = Data()
    ) {
        self.callId = callId
        self.callerMemberPubkey = callerMemberPubkey
        self.callerDevicePubkey = callerDevicePubkey
        self.calleeMemberPubkey = calleeMemberPubkey
        self.createdAt = createdAt
        self.voiceBlobId = voiceBlobId
        self.voiceDurationSeconds = voiceDurationSeconds
        self.voiceFormat = voiceFormat
        self.signature = signature
    }

    public var hasVoice: Bool { !voiceBlobId.isEmpty }

    public func encoded() -> Data {
        var w = ProtobufWriter()
        w.writeBytesField(1, callId)
        w.writeBytesField(2, callerMemberPubkey)
        w.writeBytesField(3, callerDevicePubkey)
        w.writeBytesField(4, calleeMemberPubkey)
        w.writeUInt64Field(5, createdAt)
        w.writeBytesField(6, voiceBlobId)
        w.writeUInt64Field(7, voiceDurationSeconds)
        w.writeStringField(8, voiceFormat)
        w.writeBytesField(9, signature)
        return w.data
    }

    public init(decoding data: Data) throws {
        self.init()
        var r = ProtobufReader(data)
        while !r.isAtEnd {
            let tag = try r.readTag()
            switch (tag.fieldNumber, tag.wireType) {
            case (1, 2): callId = try r.readLengthDelimited()
            case (2, 2): callerMemberPubkey = try r.readLengthDelimited()
            case (3, 2): callerDevicePubkey = try r.readLengthDelimited()
            case (4, 2): calleeMemberPubkey = try r.readLengthDelimited()
            case (5, 0): createdAt = try r.readVarint()
            case (6, 2): voiceBlobId = try r.readLengthDelimited()
            case (7, 0): voiceDurationSeconds = try r.readVarint()
            case (8, 2): voiceFormat = String(decoding: try r.readLengthDelimited(), as: UTF8.self)
            case (9, 2): signature = try r.readLengthDelimited()
            default: try r.skipField(wireType: tag.wireType)
            }
        }
    }
}

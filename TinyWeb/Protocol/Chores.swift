import Foundation

/// How a chore repeats, as the box spells it in the definition
/// payload and the `GET /chores` reply ("none" | "daily" |
/// "weekly"). Plain-words labels live with the enum so the chart
/// and the composer can never drift apart.
public enum ChoreRepeat: String, Codable, Equatable, CaseIterable {
    case none
    case daily
    case weekly

    /// Chart wording ("every day"); nil hides the repeat line.
    public var chartLabel: String? {
        switch self {
        case .none: return nil
        case .daily: return "every day"
        case .weekly: return "every week"
        }
    }

    /// Composer wording for the repeat picker.
    public var pickerLabel: String {
        switch self {
        case .none: return "Just once"
        case .daily: return "Every day"
        case .weekly: return "Every week"
        }
    }
}

/// One chore-chart update action, spelled exactly as the box
/// expects it in the type-182 payload.
public enum ChoreUpdateAction: String, Codable, Equatable {
    case markDone = "mark_done"
    case confirm
    case reopen
    case delete
}

/// JSON payload inside a chore-definition envelope (content
/// type 181): `{"title":"…","kid":"<member pubkey hex>","repeat":"none"|"daily"|"weekly"}`.
public struct ChoreDefinitionPayload: Codable, Equatable {
    public var title: String
    public var kid: String
    /// Wire key is "repeat" (a Swift keyword, so the property
    /// is named `repeatValue` and mapped in `CodingKeys`).
    public var repeatValue: String

    public init(title: String, kid: String, repeatValue: String) {
        self.title = title
        self.kid = kid
        self.repeatValue = repeatValue
    }

    private enum CodingKeys: String, CodingKey {
        case title, kid
        case repeatValue = "repeat"
    }
}

/// JSON payload inside a chore-update envelope (content type
/// 182): `{"chore":"<id as a decimal STRING>","action":"…"}`.
/// The chore id is a string on the wire, never a number — the
/// box rejects a numeric id, so the field stays a `String` here.
public struct ChoreUpdatePayload: Codable, Equatable {
    public var chore: String
    public var action: String

    public init(chore: String, action: String) {
        self.chore = chore
        self.action = action
    }
}

/// One chore as `GET /chores` returns it, with the folded state
/// from the box: "open" | "awaiting_confirmation" | "done".
/// `chore_id` is a string in the reply too.
public struct NodeChore: Codable, Equatable, Identifiable, CarriesCapabilities {
    public var chore_id: String
    public var title: String
    public var kid_pubkey: String
    /// Wire key is "repeat" (a Swift keyword, so the property
    /// is named `repeatValue` and mapped in `CodingKeys`).
    public var repeatValue: String
    public var state: String
    public var created_at: UInt64
    public var creator_pubkey: String
    public var capabilities: Capabilities?

    public var id: String { chore_id }

    public init(
        chore_id: String, title: String, kid_pubkey: String,
        repeatValue: String, state: String, created_at: UInt64 = 0,
        creator_pubkey: String = "", capabilities: Capabilities? = nil
    ) {
        self.chore_id = chore_id
        self.title = title
        self.kid_pubkey = kid_pubkey
        self.repeatValue = repeatValue
        self.state = state
        self.created_at = created_at
        self.creator_pubkey = creator_pubkey
        self.capabilities = capabilities
    }

    /// The repeat the box sent, typed; an unrecognized value
    /// reads as "none" so the chart never invents a schedule.
    public var repeatKind: ChoreRepeat { ChoreRepeat(rawValue: repeatValue) ?? .none }

    private enum CodingKeys: String, CodingKey {
        case chore_id, title, kid_pubkey, state, created_at, creator_pubkey, capabilities
        case repeatValue = "repeat"
    }

    /// State in plain words for the chart.
    public var stateLabel: String {
        switch state {
        case "awaiting_confirmation": return "waiting for a parent to check"
        case "done": return "done"
        default: return "to do"
        }
    }
}

/// Chore chart record construction (content types 181/182),
/// mirroring the photo-comment envelope path: the JSON record
/// is carried in the clear and the envelope is signed by the
/// DEVICE key, with no recipients, no group and no key wraps.
/// The box works out who acted from the signing device.
public enum Chores {
    /// Canonical JSON bytes for a definition payload (sorted keys).
    public static func encodeDefinitionPayload(
        title: String, kidPubkeyHex: String, repeatKind: ChoreRepeat
    ) throws -> Data {
        let normalizedKid = kidPubkeyHex
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let payload = ChoreDefinitionPayload(
            title: title, kid: normalizedKid, repeatValue: repeatKind.rawValue)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(payload)
    }

    public static func decodeDefinitionPayload(_ data: Data) throws -> ChoreDefinitionPayload {
        try JSONDecoder().decode(ChoreDefinitionPayload.self, from: data)
    }

    /// Canonical JSON bytes for an update payload (sorted keys).
    /// `choreId` stays a string: the wire shape is
    /// `{"chore":"<decimal string>","action":"…"}`.
    public static func encodeUpdatePayload(
        choreId: String, action: ChoreUpdateAction
    ) throws -> Data {
        let payload = ChoreUpdatePayload(chore: choreId, action: action.rawValue)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(payload)
    }

    public static func decodeUpdatePayload(_ data: Data) throws -> ChoreUpdatePayload {
        try JSONDecoder().decode(ChoreUpdatePayload.self, from: data)
    }

    public static func buildDefinitionEnvelope(
        title: String,
        kidPubkeyHex: String,
        repeatKind: ChoreRepeat,
        identity: TinyWebIdentity,
        now: UInt64 = UInt64(Date().timeIntervalSince1970)
    ) throws -> Data {
        let payload = try encodeDefinitionPayload(
            title: title, kidPubkeyHex: kidPubkeyHex, repeatKind: repeatKind)
        return try signedEnvelope(
            payload: payload, contentType: TinyWebContentType.choreDefinition,
            identity: identity, now: now)
    }

    public static func buildUpdateEnvelope(
        choreId: String,
        action: ChoreUpdateAction,
        identity: TinyWebIdentity,
        now: UInt64 = UInt64(Date().timeIntervalSince1970)
    ) throws -> Data {
        let payload = try encodeUpdatePayload(choreId: choreId, action: action)
        return try signedEnvelope(
            payload: payload, contentType: TinyWebContentType.choreUpdate,
            identity: identity, now: now)
    }

    private static func signedEnvelope(
        payload: Data, contentType: UInt32,
        identity: TinyWebIdentity, now: UInt64
    ) throws -> Data {
        let header = EnvelopeHeader(
            version: 1,
            contentType: contentType,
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

    /// The JSON payload inside a chore envelope built locally.
    public static func definitionPayload(inEnvelopeBytes bytes: Data) throws -> ChoreDefinitionPayload {
        try decodeDefinitionPayload(Envelope(decoding: bytes).payloadCiphertext)
    }

    /// The JSON payload inside a chore-update envelope built locally.
    public static func updatePayload(inEnvelopeBytes bytes: Data) throws -> ChoreUpdatePayload {
        try decodeUpdatePayload(Envelope(decoding: bytes).payloadCiphertext)
    }

    /// Verifies a fetched chore envelope's signature: the
    /// header's sender (a DEVICE key) signed the envelope digest.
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

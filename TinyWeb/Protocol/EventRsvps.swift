import Foundation

/// JSON payload inside an event-RSVP envelope (content type
/// 180): `{"event":"<event id hex>","status":"yes"|"no"}`.
/// Exactly those two fields — the box refuses any others.
public struct EventRsvpPayload: Codable, Equatable {
    public var event: String
    public var status: String // "yes" | "no"

    public init(event: String, status: String) {
        self.event = event
        self.status = status
    }
}

/// One RSVP as `GET /events/rsvps` returns it: the latest answer
/// per member for one event. Members with no RSVP are omitted
/// by the box, so absence here means no response, never "no".
public struct NodeEventRsvp: Codable, Equatable, Identifiable {
    public var event: String // hex, 16 bytes
    public var status: String // "yes" | "no"
    public var member_pubkey: String // hex
    public var device_pubkey: String // hex
    public var updated_at: UInt64

    public var id: String { "\(event)-\(member_pubkey)" }

    public init(event: String, status: String, member_pubkey: String, device_pubkey: String, updated_at: UInt64) {
        self.event = event
        self.status = status
        self.member_pubkey = member_pubkey
        self.device_pubkey = device_pubkey
        self.updated_at = updated_at
    }
}

/// Event-RSVP record construction and folding (content type
/// 180), mirroring the photo-comment envelope submit path: the
/// JSON record is carried in the clear and the envelope is
/// signed by the DEVICE key.
public enum EventRsvps {
    public static let goingStatus = "yes"
    public static let notGoingStatus = "no"

    /// Canonical JSON bytes for an RSVP payload (sorted keys).
    public static func encodePayload(eventIdHex: String, status: String) throws -> Data {
        let normalizedEvent = eventIdHex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let payload = EventRsvpPayload(event: normalizedEvent, status: status)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(payload)
    }

    public static func decodePayload(_ data: Data) throws -> EventRsvpPayload {
        try JSONDecoder().decode(EventRsvpPayload.self, from: data)
    }

    public static func buildEnvelope(
        eventIdHex: String,
        status: String,
        identity: TinyWebIdentity,
        now: UInt64 = UInt64(Date().timeIntervalSince1970)
    ) throws -> Data {
        let payload = try encodePayload(eventIdHex: eventIdHex, status: status)
        let header = EnvelopeHeader(
            version: 1,
            contentType: TinyWebContentType.eventRsvp,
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

    /// The JSON payload inside an RSVP envelope built locally.
    public static func payload(inEnvelopeBytes bytes: Data) throws -> EventRsvpPayload {
        try decodePayload(Envelope(decoding: bytes).payloadCiphertext)
    }

    /// Latest answer per member: the row with the greatest
    /// `updated_at` for each `member_pubkey` wins, whatever
    /// order the rows arrive in. Sorted by member for a stable
    /// result.
    public static func resolve(_ rsvps: [NodeEventRsvp]) -> [NodeEventRsvp] {
        var newest: [String: NodeEventRsvp] = [:]
        for rsvp in rsvps {
            if let existing = newest[rsvp.member_pubkey], existing.updated_at > rsvp.updated_at { continue }
            newest[rsvp.member_pubkey] = rsvp
        }
        return newest.values.sorted { $0.member_pubkey < $1.member_pubkey }
    }

    /// Members whose latest answer is "yes", from resolved rows.
    public static func going(in rsvps: [NodeEventRsvp]) -> [NodeEventRsvp] {
        rsvps.filter { $0.status == goingStatus }
    }

    /// Members whose latest answer is "no", from resolved rows.
    public static func notGoing(in rsvps: [NodeEventRsvp]) -> [NodeEventRsvp] {
        rsvps.filter { $0.status == notGoingStatus }
    }

    /// `memberHex`'s current answer, if they have answered at all.
    public static func myStatus(in rsvps: [NodeEventRsvp], myMemberHex: String?) -> String? {
        guard let myMemberHex else { return nil }
        return rsvps.first { $0.member_pubkey == myMemberHex }?.status
    }
}

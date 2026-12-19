import Foundation

/// Guest visit row from `neighborhood_guest_visit_json` on the hood dataset.
public struct NeighborhoodGuestVisit: Codable, Equatable, Identifiable, CarriesCapabilities {
    public var visit_id: String
    public var visitor_member_pubkey: String
    public var visitor_household_founder_pubkey: String
    public var host_household_founder_pubkey: String
    public var status: String
    public var knocked_at: UInt64
    public var admitted_at: UInt64?
    public var expires_at: UInt64?
    public var closed_at: UInt64?
    public var knock_signature: String
    public var admit_signature: String?
    public var closed_by: String?
    public var close_reason: String?
    public var capabilities: Capabilities?

    public var id: String { visit_id }
}

public struct NeighborhoodVisitsResponse: Codable, Equatable {
    public var visits: [NeighborhoodGuestVisit]
    public var count: Int?
}

/// Knock/admit signing and JSON bodies mirroring
/// `Neighborhood.kt` / `identity.rs` visit digests.
public enum NeighborhoodVisitWire {

    public static func knockBody(
        visitorMemberHex: String,
        visitorHouseholdFounderHex: String,
        hostHouseholdFounderHex: String,
        knockedAt: UInt64,
        knockSignatureHex: String
    ) -> [String: Any] {
        [
            "visitor_member_pubkey": visitorMemberHex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            "visitor_household_founder_pubkey": visitorHouseholdFounderHex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            "host_household_founder_pubkey": hostHouseholdFounderHex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            "knocked_at": knockedAt,
            "knock_signature": knockSignatureHex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
        ]
    }

    public static func visitIdBody(visitId: String) -> [String: Any] {
        ["visit_id": visitId]
    }

    public static func admitBody(
        visitId: String, admittedAt: UInt64, admitSignatureHex: String, expiresAt: UInt64? = nil
    ) -> [String: Any] {
        var fields: [String: Any] = [
            "visit_id": visitId,
            "admitted_at": admittedAt,
            "admit_signature": admitSignatureHex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
        ]
        if let expiresAt { fields["expires_at"] = expiresAt }
        return fields
    }

    public static func signKnock(
        identity: TinyWebIdentity,
        visitorMemberHex: String,
        visitorHouseholdFounderHex: String,
        hostHouseholdFounderHex: String,
        knockedAt: UInt64
    ) throws -> String {
        let visitor = try TinyWebHex.decode(visitorMemberHex)
        let visitorFounder = try TinyWebHex.decode(visitorHouseholdFounderHex)
        let hostFounder = try TinyWebHex.decode(hostHouseholdFounderHex)
        let digest = try Digests.neighborhoodVisitKnockDigest(
            visitor: visitor,
            visitorHouseholdFounder: visitorFounder,
            hostHouseholdFounder: hostFounder,
            knockedAt: knockedAt)
        let sig = try SodiumKit.signDetached(message: digest, secretKey: identity.member.secretKey)
        return TinyWebHex.encode(sig)
    }

    public static func signAdmit(
        identity: TinyWebIdentity,
        visit: NeighborhoodGuestVisit,
        admittedAt: UInt64,
        expiresAt: UInt64? = nil
    ) throws -> String {
        let visitor = try TinyWebHex.decode(visit.visitor_member_pubkey)
        let hostFounder = try TinyWebHex.decode(visit.host_household_founder_pubkey)
        let digest = try Digests.neighborhoodVisitAdmitDigest(
            visitId: visit.visit_id,
            visitor: visitor,
            hostHouseholdFounder: hostFounder,
            admittedAt: admittedAt,
            expiresAt: expiresAt)
        let sig = try SodiumKit.signDetached(message: digest, secretKey: identity.member.secretKey)
        return TinyWebHex.encode(sig)
    }
}
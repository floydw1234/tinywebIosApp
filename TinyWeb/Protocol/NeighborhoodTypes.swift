import Foundation

/// Neighborhood roster + clan config types used by the Street
/// visit slice (`neighborhood_member_json` / `clan_config_json`).

public struct ClanConfig: Codable, Equatable {
    public var neighborhood_name: String
    public var neighborhood_founder_pubkey: String
    public var household_id: String
    public var founding_household_name: String
    public var founded_at: UInt64
    public var signature: String

    public init(
        neighborhood_name: String,
        neighborhood_founder_pubkey: String,
        household_id: String,
        founding_household_name: String,
        founded_at: UInt64,
        signature: String
    ) {
        self.neighborhood_name = neighborhood_name
        self.neighborhood_founder_pubkey = neighborhood_founder_pubkey
        self.household_id = household_id
        self.founding_household_name = founding_household_name
        self.founded_at = founded_at
        self.signature = signature
    }
}

public struct NeighborhoodMemberRow: Codable, Equatable, Identifiable {
    public var household_founder_pubkey: String
    public var household_name: String
    public var neighborhood_founder_pubkey: String
    public var status: String
    public var admitted_at: UInt64
    public var admit_signature: String
    public var accepted_at: UInt64?
    public var accept_signature: String?
    public var removed_at: UInt64?
    public var removed_signature: String?

    public var id: String { household_founder_pubkey }
}

public struct NeighborhoodClanResponse: Codable, Equatable {
    public var clan_config: ClanConfig?
    public var members: [NeighborhoodMemberRow]?
}

public struct NeighborhoodMembersResponse: Codable, Equatable {
    public var members: [NeighborhoodMemberRow]
}
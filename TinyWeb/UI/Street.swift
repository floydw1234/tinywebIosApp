import Foundation

/// One house on the Street: one member family of the neighborhood.
/// Pure data, derived from the clan roster (`NeighborhoodMemberRow`)
/// plus the clan config. Kept free of views so it is unit-testable,
/// mirroring `HouseViewModel` in House.swift.
public struct StreetHouse: Identifiable, Equatable {
    public var householdFounderPubkey: String
    public var householdName: String
    public var isFounding: Bool
    public var isYours: Bool

    public var id: String { householdFounderPubkey }

    public init(
        householdFounderPubkey: String, householdName: String,
        isFounding: Bool, isYours: Bool
    ) {
        self.householdFounderPubkey = householdFounderPubkey
        self.householdName = householdName
        self.isFounding = isFounding
        self.isYours = isYours
    }
}

/// A shared-space entry point inside one family's home in the
/// neighborhood. These wire to the existing neighborhood spaces —
/// the Street rebuilds none of them.
public enum StreetEntryPoint: CaseIterable, Equatable {
    case porch
    case communityBoard
    case blockParty

    public var title: String {
        switch self {
        case .porch: return "Porch"
        case .communityBoard: return "Community board"
        case .blockParty: return "Block-party board"
        }
    }

    public var subtitle: String {
        switch self {
        case .porch: return "Neighborhood bulletin and chat"
        case .communityBoard: return "Photo wall shared by the street"
        case .blockParty: return "Neighborhood events and RSVPs"
        }
    }

    public var systemImage: String {
        switch self {
        case .porch: return "bubble.left.and.bubble.right"
        case .communityBoard: return "photo.on.rectangle.angled"
        case .blockParty: return "calendar"
        }
    }

    /// The existing House destination this entry point opens.
    public var destination: HouseDestination {
        switch self {
        case .porch: return .livingRoom
        case .communityBoard: return .photoWall
        case .blockParty: return .kitchen
        }
    }
}

/// Pure mapping from the clan roster to the houses on the Street.
public enum StreetViewModel {
    /// The neighborhood founder pubkey that marks the founding
    /// family: from the clan config when loaded, else from a roster
    /// row that founds itself (`household == neighborhood` founder).
    public static func foundingFounderPubkey(
        members: [NeighborhoodMemberRow], clanConfig: ClanConfig?
    ) -> String? {
        if let clanConfig, !clanConfig.neighborhood_founder_pubkey.isEmpty {
            return clanConfig.neighborhood_founder_pubkey
        }
        return members.first {
            $0.household_founder_pubkey == $0.neighborhood_founder_pubkey
        }?.household_founder_pubkey
    }

    /// Houses on the street: active member families only. Pending
    /// families are not on the street yet; removed and withdrawn
    /// families are gone. Founding family first, then your house,
    /// then the rest by household name. A duplicated founder pubkey
    /// keeps its first row. Your house is marked only when this
    /// phone's member key is that household's founder — the roster
    /// alone cannot identify a non-founder member's house, so no
    /// house is marked in that case.
    public static func houses(
        members: [NeighborhoodMemberRow],
        clanConfig: ClanConfig?,
        myPubkeyHex: String?
    ) -> [StreetHouse] {
        let founding = foundingFounderPubkey(members: members, clanConfig: clanConfig)
        var seen: Set<String> = []
        let active = members.filter { row in
            guard row.status == "active" else { return false }
            guard !row.household_founder_pubkey.isEmpty else { return false }
            return seen.insert(row.household_founder_pubkey).inserted
        }
        let houses = active.map { row in
            StreetHouse(
                householdFounderPubkey: row.household_founder_pubkey,
                householdName: row.household_name,
                isFounding: founding != nil && row.household_founder_pubkey == founding,
                isYours: myPubkeyHex != nil && row.household_founder_pubkey == myPubkeyHex)
        }
        return houses.sorted { a, b in
            if a.isFounding != b.isFounding { return a.isFounding }
            if a.isYours != b.isYours { return a.isYours }
            let byName = a.householdName.localizedCaseInsensitiveCompare(b.householdName)
            if byName != .orderedSame { return byName == .orderedAscending }
            return a.householdFounderPubkey < b.householdFounderPubkey
        }
    }

    public static func house(
        forFounderPubkey pubkey: String, in houses: [StreetHouse]
    ) -> StreetHouse? {
        houses.first { $0.householdFounderPubkey == pubkey }
    }
}

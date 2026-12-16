import Foundation

/// One neighborhood this home family belongs to — stored on the
/// family record, never as a separate family/switcher entry.
public struct NeighborhoodMembership: Codable, Equatable, Identifiable, Hashable {
    /// Stable id: the hood dataset base URL on this family's box.
    public var id: String { hoodBaseURLString }
    public var hoodBaseURLString: String
    public var neighborhoodName: String?
    public var datasetName: String?

    public init(
        hoodBaseURLString: String,
        neighborhoodName: String? = nil,
        datasetName: String? = nil
    ) {
        self.hoodBaseURLString = hoodBaseURLString
        self.neighborhoodName = neighborhoodName
        self.datasetName = datasetName
    }

    public var displayLabel: String {
        let trimmed = neighborhoodName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? "Neighborhood" : trimmed
    }
}

/// Neighborhood refresh must not hit household-only routes.
public enum NeighborhoodLoadSet {
    public static let forbiddenPathSuffixes = [
        "/household/devices",
        "/household/config",
        "/household/members",
        "/locations",
        "/chores",
        "/games",
    ]

    public static func containsForbiddenHouseRoute(_ paths: [String]) -> Bool {
        paths.contains { path in
            forbiddenPathSuffixes.contains { path.hasSuffix($0) }
                || (path.contains("/household/") && !path.contains("/d/hood"))
        }
    }
}

public enum NeighborhoodMembershipStore {
    /// Convert legacy clan family records into membership rows on the
    /// matching home family on the same box, then remove clan records.
    public static func migrateLegacyClanRecords(in store: FamilyStore) throws {
        let clans = store.families.filter(\.isClan)
        guard !clans.isEmpty else { return }
        for clan in clans {
            let primary = NeighborhoodFoundingURLs.primaryBase(from: clan.nodeURLString)
            var home = store.families.first {
                $0.kind == .home
                    && NeighborhoodFoundingURLs.primaryBase(from: $0.nodeURLString) == primary
            }
            if home == nil, store.families.count == 1, clan.id == store.activeFamilyId {
                var solo = clan
                solo.kind = .home
                solo.nodeURLString = primary
                try store.updateFamily(solo)
                home = solo
            }
            if var home {
                let membership = NeighborhoodMembership(
                    hoodBaseURLString: clan.nodeURLString,
                    neighborhoodName: clan.householdName,
                    datasetName: clan.hostedDatasetName
                        ?? FamilyRecord.hostedDatasetName(forNodeURLString: clan.nodeURLString))
                if !home.neighborhoodMemberships.contains(where: {
                    $0.hoodBaseURLString == membership.hoodBaseURLString
                }) {
                    home.neighborhoodMemberships.append(membership)
                    try store.updateFamily(home)
                }
            }
            if store.activeFamilyId == clan.id, let replacement = store.families.first(where: {
                $0.kind == .home
                    && NeighborhoodFoundingURLs.primaryBase(from: $0.nodeURLString) == primary
            }) {
                try store.setActive(id: replacement.id)
            }
            try store.removeFamily(id: clan.id)
        }
    }
}
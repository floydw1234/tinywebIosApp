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

/// One neighborhood the family's box says the family is in.
public struct FamilyNeighborhood: Decodable, Equatable {
    /// The neighborhood's name on that box, as in `/d/<dataset>`.
    public var dataset: String
    public var name: String

    public init(dataset: String, name: String) {
        self.dataset = dataset
        self.name = name
    }
}

/// Reply from `GET /family/neighborhoods`. The whole list or a
/// failure, never part of it: what it does not list leaves the phone.
public struct FamilyNeighborhoodsResponse: Decodable, Equatable {
    public var neighborhoods: [FamilyNeighborhood]

    private enum CodingKeys: String, CodingKey { case neighborhoods }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        neighborhoods = try container.decode([FamilyNeighborhood].self, forKey: .neighborhoods)
        guard neighborhoods.allSatisfy({ !$0.dataset.isEmpty }) else {
            throw DecodingError.dataCorruptedError(
                forKey: .neighborhoods, in: container,
                debugDescription: "A listed neighborhood has no address")
        }
    }
}

extension FamilyRecord {
    /// This family's neighborhoods as exactly the ones its box lists.
    /// One the phone already had keeps its row and learns its name.
    func memberships(listedByBox listed: [FamilyNeighborhood]) -> [NeighborhoodMembership] {
        let box = NeighborhoodFoundingURLs.primaryBase(from: nodeURLString)
        var rows: [NeighborhoodMembership] = []
        for given in listed {
            let known = neighborhoodMemberships.first {
                FamilyRecord.hostedDatasetName(forNodeURLString: $0.hoodBaseURLString) == given.dataset
                    && NeighborhoodFoundingURLs.primaryBase(from: $0.hoodBaseURLString) == box
            }
            var row = known ?? NeighborhoodMembership(
                hoodBaseURLString: NeighborhoodFoundingURLs.hoodBase(from: box, dataset: given.dataset),
                datasetName: given.dataset)
            if !given.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                row.neighborhoodName = given.name
            }
            if !rows.contains(where: { $0.id == row.id }) { rows.append(row) }
        }
        return rows
    }
}

// The hood refresh step list lives with the other refresh steps in
// AppModel.performRefreshAll — the one owner of signedClient and of
// which steps run in which view context. No second copy here.

public enum NeighborhoodMembershipStore {
    /// Convert legacy clan family records into membership rows on the
    /// matching home family on the same box, then remove clan records.
    public static func migrateLegacyClanRecords(in store: FamilyStore) throws {
        let clans = store.families.filter(\.isClan)
        guard !clans.isEmpty else { return }
        for clan in clans {
            let primary = NeighborhoodFoundingURLs.primaryBase(from: clan.nodeURLString)
            let membership = NeighborhoodMembership(
                hoodBaseURLString: clan.nodeURLString,
                neighborhoodName: clan.householdName,
                datasetName: clan.hostedDatasetName
                    ?? FamilyRecord.hostedDatasetName(forNodeURLString: clan.nodeURLString))
            let home = store.families.first {
                $0.kind == .home
                    && NeighborhoodFoundingURLs.primaryBase(from: $0.nodeURLString) == primary
            }
            if home == nil, store.families.count == 1, clan.id == store.activeFamilyId {
                // The phone's only record holds its only keys: it
                // becomes the family itself, so it is never removed.
                var solo = clan
                solo.kind = .home
                solo.nodeURLString = primary
                solo.neighborhoodMemberships = [membership]
                // It held the neighborhood's name; the family's own
                // comes from its box.
                solo.householdName = nil
                try store.updateFamily(solo)
                continue
            }
            if var home, !home.neighborhoodMemberships.contains(where: {
                $0.hoodBaseURLString == membership.hoodBaseURLString
            }) {
                home.neighborhoodMemberships.append(membership)
                try store.updateFamily(home)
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
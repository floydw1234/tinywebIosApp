import Combine
import Foundation

/// What pushing the roster needs from the family it is of.
@MainActor
protocol RosterPushHost: NeighborhoodSigningHost {
    var isFamilyFounder: Bool { get }
    var people: PeopleModel { get }
    var activeFamilyNeighborhoodMemberships: [NeighborhoodMembership] { get }
}

extension AppModel: RosterPushHost {}

/// Tells each neighborhood the family is in who is in the family now.
@MainActor
public final class RosterPushModel: ObservableObject, NeighborhoodSigning {
    weak var host: (any RosterPushHost)?
    var signingHost: (any NeighborhoodSigningHost)? { host }

    /// Last roster-push failure, shown in People & permissions
    /// with a Retry button. Never set for non-founders.
    @Published public private(set) var rosterPushError: String?
    @Published public private(set) var isRosterPushing: Bool = false
    /// Monotonic `updated_at` for roster pushes: the server
    /// refuses a push that is not newer than the stored roster
    /// (409), so two pushes in the same second must not collide.
    private var lastRosterUpdatedAt: UInt64 = 0

    private func nextRosterStamp() -> UInt64 {
        lastRosterUpdatedAt = max(UInt64(Date().timeIntervalSince1970), lastRosterUpdatedAt + 1)
        return lastRosterUpdatedAt
    }

    /// The family's signed roster to send with an acceptance, built from
    /// roles asked of the box just now. Throws when they cannot be read:
    /// a roster is never signed from an old list.
    func freshSignedRoster(
        client: TinyWebClient, identity: TinyWebIdentity
    ) async throws -> [String: Any] {
        let roles = try await client.getFamilyRoles()
        return try FamilyRosterBuilder.signedRoster(
            identity: identity, roles: roles, updatedAt: nextRosterStamp())
    }

    /// Pushes the current home-family roster to every neighborhood
    /// the family belongs to, signed with the founder member key
    /// (`POST /neighborhood/roster` on each hood dataset). Founder
    /// only, and only while managing the home family: non-founders
    /// and clan-family views never push. Roles are re-fetched first
    /// so the roster is the box's confirmed state. If that re-fetch
    /// fails, the push aborts: a roster built from stale roles is
    /// never signed, because the hood accepts any newer stamp and
    /// stale membership would grant or revoke access wrongly. Any
    /// failure is kept in `rosterPushError` for the Retry button —
    /// never silent — and never fails the membership change itself.
    public func pushFamilyRosterToNeighborhoods() async {
        guard let host, host.isFamilyFounder, !isClanFamily else { return }
        let neighborhoods = host.activeFamilyNeighborhoodMemberships
        guard !neighborhoods.isEmpty else { return }
        guard let identity = try? familyIdentity() else {
            rosterPushError = "Your founder identity is unavailable, so the neighborhood roster could not be updated. Tap Retry."
            return
        }
        await host.people.loadFamilyPermissions()
        // `loadFamilyPermissions` publishes fresh roles only when
        // the whole fetch succeeded; on failure the previous roles
        // stay in place, flagged by `familyPermissionsError`.
        // Signing those stale roles would push wrong membership
        // with a newer `updated_at`, so abort before building,
        // stamping, or signing anything.
        if let loadError = host.people.familyPermissionsError {
            rosterPushError = "Your family changed, but the neighborhood roster could not be updated: \(loadError) Tap Retry to push it again."
            return
        }
        let updatedAt = nextRosterStamp()
        let body: [String: Any]
        do {
            body = try FamilyRosterBuilder.body(
                identity: identity, roles: host.people.familyRoles, updatedAt: updatedAt)
        } catch {
            rosterPushError = "The neighborhood roster could not be built. Tap Retry."
            return
        }
        isRosterPushing = true
        defer { isRosterPushing = false }
        var failures: [String] = []
        for neighborhood in neighborhoods {
            do {
                let hoodClient = try signedClient(
                    baseURLString: neighborhood.hoodBaseURLString)
                let reply = try await hoodClient.pushNeighborhoodRoster(body: body)
                if let serverError = reply.error {
                    failures.append(serverError)
                }
            } catch {
                failures.append(FriendlyError.foundingBoxMessage(for: error))
            }
        }
        if failures.isEmpty {
            rosterPushError = nil
        } else {
            rosterPushError = "Your family changed, but the neighborhood roster could not be updated: \(failures[0]) Tap Retry to push it again."
        }
    }

    /// Retry button: re-pushes the current roster (fresh
    /// `updated_at`, re-fetched roles).
    public func retryRosterPush() async {
        await pushFamilyRosterToNeighborhoods()
    }
}

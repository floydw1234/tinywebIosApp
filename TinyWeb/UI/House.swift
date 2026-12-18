import Foundation

/// One room in the House. Bedrooms are per person (member pubkey
/// hex); the other four rooms are fixed. The house maps attention,
/// never bodies: a room is a place in the app, not a claim about
/// where a person physically is.
public enum HouseRoomID: Hashable, Equatable {
    case livingRoom
    case kitchen
    case gameRoom
    case frontDoor
    case utilityRoom
    case bedroom(String) // member pubkey hex

    /// Stable fragment used in the last-entered storage key.
    public var storageKey: String {
        switch self {
        case .livingRoom: return "livingRoom"
        case .kitchen: return "kitchen"
        case .gameRoom: return "gameRoom"
        case .frontDoor: return "frontDoor"
        case .utilityRoom: return "utilityRoom"
        case .bedroom(let pubkeyHex): return "bedroom-\(pubkeyHex)"
        }
    }

    public var title: String {
        switch self {
        case .livingRoom: return "Living Room"
        case .kitchen: return "Kitchen"
        case .gameRoom: return "Game Room"
        case .frontDoor: return "Front Door"
        case .utilityRoom: return "Utility Room"
        case .bedroom: return "Bedroom"
        }
    }
}

/// Programmatic navigation destinations inside the House.
public enum HouseDestination: Hashable {
    case livingRoom
    case kitchen
    case gameRoom
    case gameMatch(String) // game id hex
    case frontDoor
    case utilityRoom
    case bedroom(String) // member pubkey hex
    case group(String) // group id hex (non-bulletin groups)
    case familyMap(centeredOn: String?) // member pubkey hex, if any
    case photo(String) // wall photo blob id hex
    case photoWall
    case street
    case streetHouse(String) // household founder pubkey hex
    case neighborhoodList
    case neighborhood(String) // NeighborhoodMembership.hoodBaseURLString
    /// A room opened inside a neighborhood (hood base URL + room):
    /// the route itself says whose room it is. Built by
    /// `AppModel.destination(_:)`.
    indirect case inNeighborhood(String, HouseDestination)
}

/// Per-family last-entered bookkeeping for room badges, kept on
/// this phone in `UserDefaults`, keyed by family id + room. A room
/// the user has never entered has no stored time until
/// `ensureInitialized` (or `lastEnteredOrInitialize`) stamps it
/// with `now` — that is the first-run rule, so an upgrade never
/// produces a badge avalanche from old history.
public final class HouseBadgeStore {
    public let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// Shared prefix of every badge key for one family (the
    /// manifest erases by prefix on forget; room keys are dynamic).
    public func keyPrefix(familyId: String) -> String {
        "house.lastEntered.v1.\(familyId)."
    }

    public func key(familyId: String, room: HouseRoomID) -> String {
        "\(keyPrefix(familyId: familyId))\(room.storageKey)"
    }

    /// The stored last-entered time, or nil when this room has
    /// never been entered (or initialized) for this family.
    public func lastEntered(familyId: String, room: HouseRoomID) -> Date? {
        let value = defaults.double(forKey: key(familyId: familyId, room: room))
        guard value > 0 else { return nil }
        return Date(timeIntervalSince1970: value)
    }

    /// Stamps every listed room that has no stored time with
    /// `now`. Returns true when anything was initialized.
    @discardableResult
    public func ensureInitialized(
        familyId: String, rooms: [HouseRoomID], now: Date = Date()
    ) -> Bool {
        var changed = false
        for room in rooms where lastEntered(familyId: familyId, room: room) == nil {
            defaults.set(now.timeIntervalSince1970, forKey: key(familyId: familyId, room: room))
            changed = true
        }
        return changed
    }

    /// The last-entered time, initializing it to `now` on first
    /// sight so the caller always gets a usable cutoff.
    public func lastEnteredOrInitialize(
        familyId: String, room: HouseRoomID, now: Date = Date()
    ) -> Date {
        if let stored = lastEntered(familyId: familyId, room: room) {
            return stored
        }
        defaults.set(now.timeIntervalSince1970, forKey: key(familyId: familyId, room: room))
        return now
    }

    /// Entering a room records the entry; its badge clears
    /// because nothing is newer than the entry time.
    public func markEntered(familyId: String, room: HouseRoomID, at date: Date = Date()) {
        defaults.set(date.timeIntervalSince1970, forKey: key(familyId: familyId, room: room))
    }

    /// Forgets every stored time for one family (used in tests).
    public func removeAll(familyId: String, rooms: [HouseRoomID]) {
        for room in rooms {
            defaults.removeObject(forKey: key(familyId: familyId, room: room))
        }
    }
}

/// Local dismiss for the house intercom banner, per family.
public final class AnnouncementDismissStore {
    public let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func key(familyId: String) -> String {
        "house.announcement.dismissed.v1.\(familyId)"
    }

    public func dismissedAnnouncementId(familyId: String) -> String? {
        defaults.string(forKey: key(familyId: familyId))
    }

    public func dismiss(familyId: String, announcementId: String) {
        defaults.set(announcementId, forKey: key(familyId: familyId))
    }

    public func clearDismissed(familyId: String) {
        defaults.removeObject(forKey: key(familyId: familyId))
    }
}

/// Household parent checks from the flat family roles
/// (`GET /family/roles`). Parents are founders and super users —
/// the box's `is_household_parent` rule; parent links are ignored
/// by the box and must not drive any local decision.
public enum HouseholdMembers {
    public static func isParent(memberHex: String, in roles: [FamilyMemberRole]) -> Bool {
        FamilyPermissions.role(of: memberHex, in: roles)?.isAdmin == true
    }
}

/// Which announcement to show on the house home screen: the newest
/// item unless that exact id was dismissed on this phone.
public enum HouseAnnouncements {
    public static func bannerCandidate(
        announcements: [NodeAnnouncement],
        dismissedId: String?
    ) -> NodeAnnouncement? {
        guard let newest = announcements.first else { return nil }
        if dismissedId == newest.id { return nil }
        return newest
    }
}

/// Pure badge counting: how many things are newer than the last
/// time the user entered the room.
public enum HouseBadges {
    /// Messages (or any unix-second timestamps) strictly newer
    /// than `lastEntered`. A nil cutoff means the room was never
    /// initialized; the count is zero rather than everything.
    public static func countNew(timestamps: [UInt64], since lastEntered: Date?) -> Int {
        guard let lastEntered else { return 0 }
        let cutoff = lastEntered.timeIntervalSince1970
        return timestamps.filter { TimeInterval($0) > cutoff }.count
    }

    /// Kitchen badge: events created or changed (the later of
    /// `created_at` / `updated_at`) since the kitchen was entered.
    public static func countNew(events: [NodeEvent], since lastEntered: Date?) -> Int {
        countNew(timestamps: events.map { max($0.created_at, $0.updated_at) }, since: lastEntered)
    }

    /// Incoming direct-message timestamps for one bedroom: only
    /// messages sent by that person count as new for the user.
    public static func directTimestamps(
        messages: [Message], partnerPubkeyHex: String, myPubkeyHex: String?
    ) -> [UInt64] {
        messages.filter { message in
            guard message.header.groupId == nil else { return false }
            let sender = message.header.senderPubkey.twHex
            guard sender == partnerPubkeyHex else { return false }
            guard sender != myPubkeyHex else { return false }
            return true
        }.map(\.header.timestamp)
    }

    /// Incoming group-message timestamps for one group.
    public static func groupTimestamps(
        messages: [Message], groupId: String, myPubkeyHex: String?
    ) -> [UInt64] {
        messages.filter { message in
            guard message.header.groupId?.twHex == groupId else { return false }
            guard message.header.senderPubkey.twHex != myPubkeyHex else { return false }
            return true
        }.map(\.header.timestamp)
    }
}

/// Honest presence: derived only from known activity (the last
/// message time we actually hold). Recent activity reads "Active
/// recently"; anything older or unknown shows nothing. Never a
/// physical location and never a fake live "online" state.
public enum HousePresence {
    /// Activity within this window counts as recent.
    public static let recentWindow: TimeInterval = 24 * 60 * 60

    public static func label(lastMessageTimestamp: UInt64?, now: Date = Date()) -> String? {
        guard let lastMessageTimestamp, lastMessageTimestamp > 0 else { return nil }
        let age = now.timeIntervalSince1970 - TimeInterval(lastMessageTimestamp)
        guard age <= recentWindow else { return nil }
        return "Active recently"
    }
}

/// One bedroom door on the house view.
public struct BedroomDoor: Identifiable, Equatable {
    public var pubkeyHex: String
    public var name: String
    public var isYou: Bool
    public var presenceLabel: String?
    public var lastMessageTimestamp: UInt64?

    public var id: String { pubkeyHex }
    public var room: HouseRoomID { .bedroom(pubkeyHex) }

    public init(
        pubkeyHex: String, name: String, isYou: Bool,
        presenceLabel: String?, lastMessageTimestamp: UInt64?
    ) {
        self.pubkeyHex = pubkeyHex
        self.name = name
        self.isYou = isYou
        self.presenceLabel = presenceLabel
        self.lastMessageTimestamp = lastMessageTimestamp
    }
}

/// Everything the house view needs, derived from loaded data.
public struct HouseLayout: Equatable {
    public var bedrooms: [BedroomDoor]
    public var bulletin: NodeGroup?
    public var otherGroups: [NodeGroup]

    public init(bedrooms: [BedroomDoor], bulletin: NodeGroup?, otherGroups: [NodeGroup]) {
        self.bedrooms = bedrooms
        self.bulletin = bulletin
        self.otherGroups = otherGroups
    }
}

/// Neighborhood (P5) re-aim rules. Governing rule (Dec 3):
/// "social life crosses, household operations stay home." The
/// neighborhood is a larger house — the same House screens run
/// against the clan dataset (same client, same endpoints, clan
/// record active) — so this policy only decides what the clan
/// view shows and who may announce. It builds no feature code.
///
/// Crossings: bulletin chat, messages, photo wall + posts,
/// events + RSVP, announcements. Household-only (never in the
/// clan view): chores, shopping/meal lists, bedrooms, parent
/// controls/monitoring, utility room. Watch/TV and games do not
/// re-aim cleanly (one household TV; household game table), so
/// they stay home-only in this slice.
public enum NeighborhoodPolicy {
    public static func showsBedrooms(isClan: Bool) -> Bool { !isClan }
    public static func showsChores(isClan: Bool) -> Bool { !isClan }
    public static func showsLists(isClan: Bool) -> Bool { !isClan }
    public static func showsUtilityRoom(isClan: Bool) -> Bool { !isClan }
    public static func showsMonitoring(isClan: Bool) -> Bool { !isClan }
    public static func showsWatchTV(isClan: Bool) -> Bool { !isClan }
    public static func showsGameRoom(isClan: Bool) -> Bool { !isClan }
    public static func showsBulletin(isClan: Bool) -> Bool { true }

    /// What the bulletin reads as on screen. At home it is the
    /// Living Room's family bulletin; in the neighborhood it is
    /// the Bulletin Board — a shared board, not a room from the
    /// house (Williams live test, Dec 15).
    public static func bulletinTitle(isClan: Bool) -> String {
        isClan ? "Bulletin Board" : "Living Room"
    }

    /// Membership (member families, invite, remove, withdraw)
    /// lives at the Front Door — join + founder inbox +
    /// membership — never on the home screen.
    public static func showsMembershipAtFrontDoor(isClan: Bool) -> Bool { isClan }
    public static func showsMembershipOnHome(isClan: Bool) -> Bool { false }
    public static func showsMessages(isClan: Bool) -> Bool { true }
    public static func showsPhotoWall(isClan: Bool) -> Bool { true }
    public static func showsEvents(isClan: Bool) -> Bool { true }
    public static func showsAnnouncements(isClan: Bool) -> Bool { true }

    /// Announcements: household parents (founder or super user) at
    /// home. In a neighborhood, only a member family's founder: the box
    /// gives family founders the neighborhood founder role and every
    /// other family member the plain member role, and lets only admins
    /// post (`is_parent_class_member` on a neighborhood dataset). The
    /// role passed in is always the person's role in their own family.
    public static func canPostAnnouncement(isClan: Bool, role: FamilyRole?) -> Bool {
        isClan ? role == .founder : role?.isAdmin == true
    }

    /// Dec 9 carry rule: a kid's home visibility level carries
    /// into the Neighborhood only when surveillance is enabled
    /// for that kid (master on AND the kid's Monitored switch
    /// on). Otherwise nothing carries — the clan view has no
    /// monitoring surface of its own.
    public static func carriedVisibilityLevel(
        homeLevel: FamilyVisibilityLevel, monitoringEnabled: Bool, monitored: Bool
    ) -> FamilyVisibilityLevel {
        (monitoringEnabled && monitored) ? homeLevel : .none
    }
}

/// Pure mapping from loaded family data to the house layout.
/// Kept free of views and storage so it is unit-testable.
public enum HouseViewModel {
    /// Doors are built for the other members of the household:
    /// you never see your own room in your own house; your room
    /// exists in everyone else's house. Doors are in name order
    /// (pubkey breaks ties). Presence comes only from that
    /// person's conversation summary — the last direct-message
    /// activity we know of.
    public static func bedrooms(
        users: [NodeUser],
        conversations: [ConversationSummary],
        myPubkeyHex: String?,
        now: Date = Date()
    ) -> [BedroomDoor] {
        // A box reply naming one partner twice must not trap.
        let byPartner = Dictionary(
            conversations.map { ($0.partnerPubkeyHex, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        return users
            .filter { $0.pubkey != myPubkeyHex }
            .map { user in
                let summary = byPartner[user.pubkey]
                let last = summary?.lastMessageTimestamp
                return BedroomDoor(
                    pubkeyHex: user.pubkey,
                    name: user.username,
                    isYou: user.pubkey == myPubkeyHex,
                    presenceLabel: HousePresence.label(lastMessageTimestamp: last, now: now),
                    lastMessageTimestamp: (last ?? 0) > 0 ? last : nil
                )
            }
            .sorted {
                let byName = $0.name.localizedCaseInsensitiveCompare($1.name)
                if byName != .orderedSame { return byName == .orderedAscending }
                return $0.pubkeyHex < $1.pubkeyHex
            }
    }

    /// The family bulletin: the group containing all members.
    /// When no group contains everyone, the first group; when
    /// there are no groups, nil. With no known members, the
    /// first group is the bulletin.
    public static func bulletinGroup(groups: [NodeGroup], users: [NodeUser]) -> NodeGroup? {
        guard !groups.isEmpty else { return nil }
        let memberKeys = Set(users.map(\.pubkey))
        if !memberKeys.isEmpty,
           let allFamily = groups.first(where: { memberKeys.isSubset(of: Set($0.members)) }) {
            return allFamily
        }
        return groups.first
    }

    /// Every group that is not the bulletin, in loaded order.
    public static func otherGroups(groups: [NodeGroup], bulletin: NodeGroup?) -> [NodeGroup] {
        guard let bulletin else { return groups }
        return groups.filter { $0.group_id != bulletin.group_id }
    }

    public static func layout(
        users: [NodeUser],
        groups: [NodeGroup],
        conversations: [ConversationSummary],
        myPubkeyHex: String?,
        now: Date = Date(),
        includeBedrooms: Bool = true
    ) -> HouseLayout {
        let bulletin = bulletinGroup(groups: groups, users: users)
        return HouseLayout(
            bedrooms: includeBedrooms
                ? bedrooms(
                    users: users, conversations: conversations,
                    myPubkeyHex: myPubkeyHex, now: now)
                : [],
            bulletin: bulletin,
            otherGroups: otherGroups(groups: groups, bulletin: bulletin)
        )
    }
}

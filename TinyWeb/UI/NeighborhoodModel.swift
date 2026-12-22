import Combine
import Foundation

/// What a neighborhood needs from the model it is on, and from the
/// family looking at it.
@MainActor
protocol NeighborhoodHost: NeighborhoodSigningHost {
    var familyFounderPubkeyHex: String? { get }
    var familyDoor: FrontDoorModel? { get }
    func refreshPermissions()
}

extension AppModel: NeighborhoodHost {}

/// One neighborhood: its member families, the Street, knocks at this
/// family's house in it, and inviting or taking out a family. Only a
/// neighborhood's model has one; a family has none.
@MainActor
public final class NeighborhoodModel: ObservableObject, NeighborhoodSigning {
    weak var host: (any NeighborhoodHost)?
    var signingHost: (any NeighborhoodSigningHost)? { host }
    public let membership: NeighborhoodMembership

    @Published public private(set) var neighborhoodCan = Capabilities.nothing
    @Published public private(set) var neighborhoodMembers: [NeighborhoodMemberRow] = []
    @Published public private(set) var neighborhoodMembersError: String?
    @Published public private(set) var neighborhoodMembersNotice: String?
    // Inviting a family
    @Published public private(set) var foundingError: String?
    @Published public private(set) var foundingNotice: String?
    @Published public private(set) var isFoundingBusy: Bool = false
    @Published public private(set) var lastInviteTransportMessage: String?
    @Published public private(set) var foundingInviteWords: [String]?
    @Published public private(set) var foundingInviteLink: String?
    // Street guest visits (knock/admit/deny + host knocks)
    @Published public private(set) var streetVisit: NeighborhoodGuestVisit?
    @Published public private(set) var streetVisitBusy: Bool = false
    @Published public private(set) var streetVisitError: String?
    @Published public private(set) var streetVisitNotice: String?
    @Published public private(set) var hostPendingVisits: [NeighborhoodGuestVisit] = []

    init(_ membership: NeighborhoodMembership) { self.membership = membership }

    /// What the box last said about the member families and about what
    /// this person may do here.
    func take(_ read: NeighborhoodMembersResponse) {
        neighborhoodCan = read.can
        if !read.members.isEmpty { neighborhoodMembers = read.members }
    }

    public var canWithdrawFromNeighborhood: Bool {
        neighborhoodMembers.contains { $0.status == "active" && $0.may(.withdraw) }
    }

    /// Which surface is asking for the member list. The neighborhood
    /// home only shows who is in the neighborhood; management
    /// (invite, remove, withdraw, dissolve/forget) lives at the
    /// Front Door.
    public func membersViewState(
        for surface: NeighborhoodMembersSurface
    ) -> NeighborhoodMembersViewState {
        NeighborhoodMembersViewState.make(
            members: neighborhoodMembers,
            neighborhoodCan: neighborhoodCan,
            myPubkeyHex: myPubkeyHex,
            canWithdraw: canWithdrawFromNeighborhood,
            forgetButtonTitle: forgetNeighborhoodButtonTitle,
            surface: surface)
    }

    /// Published so the Street redraws when the clan config lands
    /// after the roster in `loadNeighborhoodMembers()`: without a
    /// change notice the first paint keeps the stale title and can
    /// miss the founding mark until a later reload.
    @Published public private(set) var cachedClanConfig: ClanConfig?

    /// Neighborhood name from the loaded clan config, if any.
    public var neighborhoodName: String? { cachedClanConfig?.neighborhood_name }

    /// Houses on the Street: the neighborhood roster mapped by
    /// `StreetViewModel` (active families, founding and your own
    /// house marked).
    public var streetHouses: [StreetHouse] {
        // "Yours" is your family's house: the box lists houses by family
        // founder, so a parent or kid matches through the founder too.
        return StreetViewModel.houses(
            members: neighborhoodMembers, clanConfig: cachedClanConfig,
            myFamilyFounderHex: host?.familyFounderPubkeyHex)
    }

    public func streetHouse(forFounderPubkey pubkey: String) -> StreetHouse? {
        StreetViewModel.house(forFounderPubkey: pubkey, in: streetHouses)
    }

    public func loadNeighborhoodMembers() async {
        guard let client = try? signedClient(baseURLString: membership.hoodBaseURLString) else {
            neighborhoodMembers = []
            hostPendingVisits = []
            return
        }
        neighborhoodMembersError = nil
        do {
            let reply = try await client.getNeighborhoodMembers()
            let clanReply = try await client.getNeighborhoodClan()
            // Reconcile: both box answers arrived, so a box that
            // reports no neighborhood — or a member list without
            // this family on it — proves the local record is stale.
            // A failed load never reaches this check, so an
            // unreachable box can never wipe the phone's record.
            // Consult both rosters the box sent: the clan reply
            // carries its own member list, and either one showing
            // this family (or both being empty while a config is
            // present, e.g. mid-founding) proves the record live.
            // Matched by the family founder's key, never this phone's:
            // a parent, kid or second phone is not its family's founder,
            // and an unknown founder leaves the record alone.
            if NeighborhoodStaleCheck.shouldForgetNeighborhood(
                clanConfig: clanReply.clan_config,
                members: reply.members + (clanReply.members ?? []),
                myHouseholdFounderPubkey: host?.familyFounderPubkeyHex) {
                host?.familyDoor?.forget(
                    membership,
                    notice: "That neighborhood is no longer on your box, so it has been removed from this phone. You can start a new neighborhood or join one again from the Front Door.")
                return
            }
            neighborhoodMembers = reply.members.isEmpty
                ? (clanReply.members ?? reply.members) : reply.members
            neighborhoodCan = reply.can
            if let clan = clanReply.clan_config {
                cachedClanConfig = clan
            }
            await completePendingAdmissions()
            await refreshHostPendingVisits()
        } catch {
            neighborhoodMembersError = FriendlyError.foundingBoxMessage(for: error)
        }
    }

    // MARK: The Street

    /// Knocks waiting at this family's door that this person may answer.
    func refreshHostPendingVisits() async {
        // Knocks at your door are addressed to your family, by its
        // founder's key; with the founder unknown there is no door to ask.
        guard let client = signedClient,
              let hostFounder = host?.familyFounderPubkeyHex else {
            hostPendingVisits = []
            return
        }
        do {
            let reply = try await client.neighborhoodVisitsByHost(
                hostHouseholdFounderHex: hostFounder)
            hostPendingVisits = reply.visits.filter { $0.status == "pending" && $0.may(.decide) }
        } catch {
            hostPendingVisits = []
        }
    }

    public func beginStreetHouseVisit(hostHouseholdFounderHex: String) async {
        streetVisit = nil
        streetVisitError = nil
        guard let house = streetHouse(forFounderPubkey: hostHouseholdFounderHex),
              house.isVisitable else { return }
        await knockOnHouse(hostHouseholdFounderHex: hostHouseholdFounderHex)
    }

    /// Shown when a knock is tried before the family's member list has
    /// loaded, so the family's founder is not yet known.
    static let familyNotLoadedForKnock =
        "Your family's details are still loading. Try knocking again in a moment."

    public func knockOnHouse(hostHouseholdFounderHex: String) async {
        // The knock names your family by its founder's key, which the box
        // checks against the neighborhood's member families. Never this
        // phone's own key in its place: for a parent or kid that names no
        // family, and the box refuses the knock.
        guard let visitorFounder = host?.familyFounderPubkeyHex else {
            streetVisitError = Self.familyNotLoadedForKnock
            return
        }
        if hostHouseholdFounderHex.caseInsensitiveCompare(visitorFounder) == .orderedSame { return }
        streetVisitBusy = true
        streetVisitError = nil
        defer { streetVisitBusy = false }
        await request(failing: { streetVisitError = FriendlyError.message(for: $0) }) { client in
            let identity = try activeIdentity()
            guard let visitorMember = myPubkeyHex else { throw TinyWebClientError.missingIdentity }
            let knockedAt = UInt64(Date().timeIntervalSince1970)
            let sig = try NeighborhoodVisitWire.signKnock(
                identity: identity,
                visitorMemberHex: visitorMember,
                visitorHouseholdFounderHex: visitorFounder,
                hostHouseholdFounderHex: hostHouseholdFounderHex,
                knockedAt: knockedAt)
            let body = NeighborhoodVisitWire.knockBody(
                visitorMemberHex: visitorMember,
                visitorHouseholdFounderHex: visitorFounder,
                hostHouseholdFounderHex: hostHouseholdFounderHex,
                knockedAt: knockedAt,
                knockSignatureHex: sig)
            streetVisit = try await client.neighborhoodVisitKnock(body: body)
            streetVisitNotice = nil
        }
    }

    public func admitHostVisit(_ visit: NeighborhoodGuestVisit) async {
        streetVisitBusy = true
        streetVisitNotice = nil
        defer { streetVisitBusy = false }
        await request(failing: { streetVisitNotice = FriendlyError.message(for: $0) }) { client in
            let identity = try activeIdentity()
            let admittedAt = UInt64(Date().timeIntervalSince1970)
            let sig = try NeighborhoodVisitWire.signAdmit(
                identity: identity, visit: visit, admittedAt: admittedAt, expiresAt: nil)
            let body = NeighborhoodVisitWire.admitBody(
                visitId: visit.visit_id, admittedAt: admittedAt,
                admitSignatureHex: sig, expiresAt: nil)
            _ = try await client.neighborhoodVisitAdmit(body: body)
            streetVisitNotice = "Guest admitted for the day."
            await loadNeighborhoodMembers()
        }
    }

    public func denyHostVisit(_ visit: NeighborhoodGuestVisit) async {
        streetVisitBusy = true
        streetVisitNotice = nil
        defer { streetVisitBusy = false }
        await request(failing: { streetVisitNotice = FriendlyError.message(for: $0) }) { client in
            _ = try await client.neighborhoodVisitDeny(visitId: visit.visit_id)
            streetVisitNotice = "Knock declined."
            await loadNeighborhoodMembers()
        }
    }

    // MARK: Who is in the neighborhood

    /// The founder-approval half of the join, owned by this
    /// phone (the only holder of the neighborhood founder's
    /// member key): sign the admit digest and POST it to the hood
    /// dataset's `/neighborhood/admit`, the only writer of the
    /// pending admission row. Re-issuing is safe: the endpoint
    /// refreshes a still-pending row.
    private func admitHousehold(
        hoodClient: TinyWebClient,
        identity: TinyWebIdentity,
        householdFounderHex: String,
        householdName: String
    ) async throws {
        let admittedAt = UInt64(Date().timeIntervalSince1970)
        let founderHex = identity.memberPubkeyHex
        let sig = try NeighborhoodFoundingCrypto.admitSignature(
            neighborhoodFounderHex: founderHex,
            householdFounderHex: householdFounderHex,
            householdName: householdName,
            admittedAt: admittedAt,
            signer: identity)
        let reply = try await hoodClient.admitNeighborhoodMember(
            neighborhoodFounderPubkey: founderHex,
            householdFounderPubkey: householdFounderHex,
            householdName: householdName,
            admittedAt: admittedAt,
            admitSignature: sig)
        if let err = reply.error { throw TinyWebClientError.node(status: 200, message: err) }
    }

    /// Completion on load: an outgoing delivered invite that
    /// names a household with no member row in this hood yet is a
    /// half-finished invite action (the admission step is the
    /// retry, same owner, same step — not a second mechanism).
    /// Only the neighborhood founder's phone attempts it.
    private func completePendingAdmissions() async {
        guard neighborhoodCan.may(.approveFamilies),
              let identity = try? familyIdentity(),
              let hoodClient = try? signedClient(baseURLString: membership.hoodBaseURLString),
              let inbox = try? await primarySignedClient().getFrontDoorInbox() else {
            return
        }
        var admittedAny = false
        for invite in inbox.outgoing {
            guard invite.status == "delivered",
                  let founderHex = invite.invited_household_founder_pubkey?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                  !founderHex.isEmpty,
                  let name = invite.invited_household_name?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                  !name.isEmpty,
                  !neighborhoodMembers.contains(where: {
                      $0.household_founder_pubkey
                        .caseInsensitiveCompare(founderHex) == .orderedSame
                  }) else {
                continue
            }
            do {
                try await admitHousehold(
                    hoodClient: hoodClient, identity: identity,
                    householdFounderHex: founderHex, householdName: name)
                admittedAny = true
            } catch {
                foundingError = "An invite you sent names \(name), but its admission did not complete, so that family cannot accept yet. \(FriendlyError.foundingBoxMessage(for: error))"
                return
            }
        }
        if admittedAny, let reply = try? await hoodClient.getNeighborhoodMembers() {
            take(reply)
        }
    }

    public func inviteFamilyToNeighborhood(
        targetBoxURL rawTarget: String
    ) async {
        let target = NeighborhoodFoundingURLs.normalizeBoxURL(rawTarget)
        guard !target.isEmpty else {
            foundingError = "Enter the other family’s box address."
            return
        }
        // The neighborhood is asked first who may invite: the
        // family's own box, which sends it, does not know. Family
        // founder status must not gate it (Williams ruling, Dec 15).
        guard let identity = try? familyIdentity() else {
            foundingError = "Your founder identity is unavailable, so the invite cannot be sent."
            return
        }
        // Box URL only (Williams decision, Dec 15, 2026):
        // neighborhood invites ask for the family's box URL and
        // nothing else. There is no name or founder-key entry:
        // the target box says who the family is when it answers.
        // The invite is to THIS model's neighborhood, from either
        // door; a family may be in more than one.
        let dataset = membership.datasetName ?? NeighborhoodFoundingURLs.defaultDatasetName
        let hoodBase = membership.hoodBaseURLString
        let primaryBase = NeighborhoodFoundingURLs.primaryBase(from: hoodBase)
        let foundingBox = primaryBase
        guard let hoodClient = try? signedClient(baseURLString: hoodBase),
              let primaryClient = try? signedClient(baseURLString: foundingBox) else {
            foundingError = "Could not reach your box."
            return
        }
        isFoundingBusy = true
        defer { isFoundingBusy = false }
        foundingError = nil
        foundingNotice = nil
        lastInviteTransportMessage = nil
        foundingInviteWords = nil
        foundingInviteLink = nil
        do {
            let clan = try await hoodClient.getNeighborhoodClan()
            guard let config = clan.clan_config else {
                foundingError = "Found a neighborhood on your box first."
                return
            }
            guard clan.may(.approveFamilies) else {
                foundingError = "Only the neighborhood founder can send invites."
                host?.refreshPermissions()
                return
            }
            cachedClanConfig = config
            let members: [NeighborhoodMemberRow]
            if let clanMembers = clan.members {
                members = clanMembers
            } else {
                members = try await hoodClient.getNeighborhoodMembers().members
            }
            let memberFamilies = members
                .filter { $0.status == "active" || $0.status == "pending" }
                .map {
                    NeighborhoodMemberFamily(
                        household_founder_pubkey: $0.household_founder_pubkey,
                        household_name: $0.household_name)
                }
            let now = UInt64(Date().timeIntervalSince1970)
            let built = try NeighborhoodInviteBuilder.build(
                identity: identity,
                neighborhoodName: config.neighborhood_name,
                neighborhoodDataset: dataset,
                foundingBoxURL: foundingBox,
                targetBoxURL: target,
                memberFamilies: memberFamilies,
                now: now)
            let inviteReply = try await primaryClient.issueNeighborhoodInvite(body: built.body)
            if let err = inviteReply.error {
                foundingError = err
                return
            }
            // Founder admission, in the same action: when the
            // invite reply names the invited household (the
            // founding box learned it from the delivery response),
            // this phone completes the approval the household's
            // accept will check for. An invite naming no household
            // (direct delivery failed; words transport) admits
            // nobody and the words UX below stands unchanged.
            let invitedFounder = inviteReply.invited_household_founder_pubkey?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let invitedName = inviteReply.invited_household_name?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !invitedFounder.isEmpty && !invitedName.isEmpty {
                do {
                    try await admitHousehold(
                        hoodClient: hoodClient, identity: identity,
                        householdFounderHex: invitedFounder,
                        householdName: invitedName)
                } catch {
                    foundingError = "The invite was sent to \(target), but the admission did not complete, so that family cannot accept yet. \(FriendlyError.foundingBoxMessage(for: error))"
                    return
                }
            }
            foundingNotice = "Invite sent to \(target)."
            if inviteReply.transport == "direct", inviteReply.delivered == true {
                lastInviteTransportMessage =
                    "Delivered to their Front Door inbox. They can accept or decline there."
                foundingNotice = (foundingNotice ?? "") + " " + (lastInviteTransportMessage ?? "")
            } else {
                foundingInviteWords = built.words
                foundingInviteLink = built.link
                lastInviteTransportMessage =
                    "Could not deliver directly. Share the link and three words below."
            }
            // The sent list is on the family's door.
            await host?.familyDoor?.loadFrontDoorInbox()
            await loadNeighborhoodMembers()
        } catch {
            foundingError = FriendlyError.foundingBoxMessage(for: error)
            askAgainIfRefused(error)
        }
    }

    public func removeNeighborhoodFamily(_ row: NeighborhoodMemberRow) async {
        guard let me = myPubkeyHex, let client = signedClient,
              let identity = try? familyIdentity() else {
            neighborhoodMembersError = "Your founder identity or box connection is unavailable, so the family cannot be removed."
            return
        }
        isFoundingBusy = true
        defer { isFoundingBusy = false }
        neighborhoodMembersError = nil
        neighborhoodMembersNotice = nil
        do {
            let removedAt = UInt64(Date().timeIntervalSince1970)
            let sig = try NeighborhoodFoundingCrypto.removeSignature(
                neighborhoodFounderHex: me,
                householdFounderHex: row.household_founder_pubkey,
                removedAt: removedAt,
                signer: identity)
            let peerNode = await peerNodePubkey(for: row)
            let reply = try await client.removeNeighborhoodMember(
                neighborhoodFounderPubkey: me,
                householdFounderPubkey: row.household_founder_pubkey,
                removedAt: removedAt,
                signature: sig,
                peerNodePubkey: peerNode)
            if let err = reply.error {
                neighborhoodMembersError = err
                return
            }
            if peerNode == nil {
                neighborhoodMembersNotice = "Removed \(row.household_name). This phone does not know that family’s box node key, so the founding box could not unpair it directly; the removal still applies and the removed box drops itself when it sees it."
            }
            await loadNeighborhoodMembers()
        } catch {
            neighborhoodMembersError = FriendlyError.foundingBoxMessage(for: error)
            askAgainIfRefused(error)
        }
    }

    public func withdrawFromNeighborhood() async {
        guard let nf = cachedClanConfig?.neighborhood_founder_pubkey
                ?? neighborhoodMembers.first?.neighborhood_founder_pubkey else {
            neighborhoodMembersError = "The neighborhood's details are still loading. Try again in a moment."
            return
        }
        guard let me = myPubkeyHex, let client = signedClient,
              let identity = try? familyIdentity() else {
            neighborhoodMembersError = "Your founder identity or box connection is unavailable, so your family cannot withdraw."
            return
        }
        isFoundingBusy = true
        defer { isFoundingBusy = false }
        neighborhoodMembersError = nil
        do {
            let removedAt = UInt64(Date().timeIntervalSince1970)
            let sig = try NeighborhoodFoundingCrypto.withdrawSignature(
                neighborhoodFounderHex: nf,
                householdFounderHex: me,
                removedAt: removedAt,
                signer: identity)
            let reply = try await client.withdrawNeighborhoodMember(
                neighborhoodFounderPubkey: nf,
                householdFounderPubkey: me,
                removedAt: removedAt,
                signature: sig)
            if let err = reply.error {
                neighborhoodMembersError = err
                return
            }
            foundingNotice = "Your family withdrew from the neighborhood."
            await loadNeighborhoodMembers()
        } catch {
            neighborhoodMembersError = FriendlyError.foundingBoxMessage(for: error)
            askAgainIfRefused(error)
        }
    }

    /// Best-known node pubkey for a member family's box, used as
    /// `peer_node_pubkey` on remove. The phone only knows a member
    /// box's address from the outgoing founding invite it sent to
    /// that family; the node key itself comes from that box's
    /// unsigned `/node/info`. Returns nil when neither is known.
    private func peerNodePubkey(for row: NeighborhoodMemberRow) async -> String? {
        guard let inbox = try? await primarySignedClient().getFrontDoorInbox(),
              let targetBoxURL = inbox.outgoing.first(where: {
                  $0.invited_household_founder_pubkey == row.household_founder_pubkey
              })?.target_box_url, !targetBoxURL.isEmpty,
              let targetURL = URL(string: targetBoxURL),
              let signedClient else {
            return nil
        }
        // Unsigned `/node/info` on the other family's box: keep the
        // transport and clock, but not this box's TLS pin.
        let boxClient = signedClient.withConfiguration(
            TinyWebClientConfiguration(
                baseURL: targetURL, apiKey: signedClient.configuration.apiKey))
        guard let info = try? await boxClient.nodeInfo(),
              let nodePubkey = info.node_pubkey, !nodePubkey.isEmpty else {
            return nil
        }
        return nodePubkey
    }

    /// Local-forget button wording: the neighborhood founder sees
    /// the dissolve wording; the local behavior is identical.
    public var forgetNeighborhoodButtonTitle: String {
        neighborhoodCan.may(.approveFamilies)
            ? "Dissolve neighborhood"
            : "Delete this neighborhood from this phone"
    }

    /// Deletes the neighborhood from this phone only. The local
    /// record and every cached neighborhood surface go first, with
    /// no server round-trip; the best-effort server call
    /// (`POST /neighborhood/withdraw`, captured before the removal)
    /// fires afterwards and its failure is ignored — it can never
    /// block or roll back the local forget. `serverCall` is a test
    /// seam for that best-effort call.
    public func forgetNeighborhoodLocally(
        serverCall: (() async throws -> Void)? = nil
    ) async {
        let name = cachedClanConfig?.neighborhood_name ?? membership.neighborhoodName
        let bestEffort: () async -> Void
        if let serverCall {
            bestEffort = { try? await serverCall() }
        } else if let hood = try? signedClient(baseURLString: membership.hoodBaseURLString),
                  let me = myPubkeyHex,
                  let identity = try? familyIdentity(),
                  let founder = cachedClanConfig?.neighborhood_founder_pubkey
                    ?? neighborhoodMembers.first?.neighborhood_founder_pubkey {
            bestEffort = {
                let removedAt = UInt64(Date().timeIntervalSince1970)
                guard let sig = try? NeighborhoodFoundingCrypto.withdrawSignature(
                    neighborhoodFounderHex: founder,
                    householdFounderHex: me,
                    removedAt: removedAt,
                    signer: identity) else { return }
                _ = try? await hood.withdrawNeighborhoodMember(
                    neighborhoodFounderPubkey: founder,
                    householdFounderPubkey: me,
                    removedAt: removedAt,
                    signature: sig)
            }
        } else {
            bestEffort = {}
        }
        let notice = name.map {
            "“\($0)” has been removed from this phone. You can start a new neighborhood or join one again from the Front Door."
        } ?? "The neighborhood has been removed from this phone. You can start a new neighborhood or join one again from the Front Door."
        host?.familyDoor?.forget(membership, notice: notice)
        await bestEffort()
    }
}

/// Where a member-families list is being shown.
public enum NeighborhoodMembersSurface: Equatable {
    case neighborhoodHome
    case frontDoor
}

/// What one surface may show or do with the member families. Pure
/// and total, mirroring `FrontDoorInboxViewModel`: the gates that
/// used to live inline in `NeighborhoodMembersCard`'s view body
/// (per-row remove, withdraw, invite, dissolve/forget title) live
/// here, owned by the neighborhood model surface, so the home and
/// the Front Door cannot drift apart. The actions themselves stay
/// on `NeighborhoodModel` (`inviteFamilyToNeighborhood`,
/// `removeNeighborhoodFamily`, `withdrawFromNeighborhood`,
/// `forgetNeighborhoodLocally`) — this state only decides which
/// controls a surface exposes.
public struct NeighborhoodMembersViewState: Equatable {
    public var members: [NeighborhoodMemberRow]
    public var removableMembers: [NeighborhoodMemberRow]
    public var canInvite: Bool
    public var canWithdraw: Bool
    public var forgetButtonTitle: String?
    public var showsManagement: Bool

    public init(
        members: [NeighborhoodMemberRow],
        removableMembers: [NeighborhoodMemberRow],
        canInvite: Bool, canWithdraw: Bool,
        forgetButtonTitle: String?, showsManagement: Bool
    ) {
        self.members = members
        self.removableMembers = removableMembers
        self.canInvite = canInvite
        self.canWithdraw = canWithdraw
        self.forgetButtonTitle = forgetButtonTitle
        self.showsManagement = showsManagement
    }

    public func canRemove(_ row: NeighborhoodMemberRow) -> Bool {
        removableMembers.contains(row)
    }

    public static func make(
        members: [NeighborhoodMemberRow],
        neighborhoodCan: Capabilities,
        myPubkeyHex: String?,
        canWithdraw: Bool,
        forgetButtonTitle: String,
        surface: NeighborhoodMembersSurface
    ) -> Self {
        // Removed families stay on the box as tombstones and in the
        // stored roster, but no surface shows them.
        let displayMembers = members.filter { $0.status != "removed" }
        guard surface == .frontDoor else {
            return NeighborhoodMembersViewState(
                members: displayMembers, removableMembers: [],
                canInvite: false, canWithdraw: false,
                forgetButtonTitle: nil, showsManagement: false)
        }
        return NeighborhoodMembersViewState(
            members: displayMembers,
            removableMembers: displayMembers.filter {
                $0.may(.remove)
                    && $0.household_founder_pubkey != myPubkeyHex
                    && ($0.status == "active" || $0.status == "pending")
            },
            canInvite: neighborhoodCan.may(.approveFamilies),
            canWithdraw: canWithdraw,
            forgetButtonTitle: forgetButtonTitle,
            showsManagement: true)
    }
}

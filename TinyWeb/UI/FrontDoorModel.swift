import Combine
import Foundation

/// What the front door needs from the family it belongs to.
@MainActor
protocol FrontDoorHost: NeighborhoodSigningHost {
    var activeFamily: FamilyRecord? { get }
    var familyStore: FamilyStore { get }
    var familyConfig: FamilyConfig { get }
    var houseCan: Capabilities { get }
    var joining: JoiningModel { get }
    var remoteInvites: RemoteInvitesModel { get }
    var activeFamilyNeighborhoodMemberships: [NeighborhoodMembership] { get }
    func neighborhoodModel(hoodBaseURLString: String) -> AppModel?
    func closeNeighborhood(hoodBaseURLString: String)
    func tookFamilyName(_ saved: FamilyConfig)
}

extension AppModel: FrontDoorHost {}

/// The family's side of neighborhoods: founding one, the invites that
/// reach this family, and which neighborhoods it is in. What happens
/// inside a neighborhood is `NeighborhoodModel`'s.
@MainActor
public final class FrontDoorModel: ObservableObject, NeighborhoodSigning {
    weak var host: (any FrontDoorHost)?
    var signingHost: (any NeighborhoodSigningHost)? { host }

    @Published public private(set) var foundingError: String?
    @Published public private(set) var foundingNotice: String?
    @Published public private(set) var isFoundingBusy: Bool = false
    @Published public private(set) var frontDoorInbox: FrontDoorInboxResponse?
    @Published public private(set) var frontDoorInboxError: String?
    @Published public var redeemFoundingWords: String = ""
    /// The received founding invite link the invited founder holds
    /// (never this phone's last issued invite link).
    @Published public var redeemFoundingLink: String = ""

    /// Which question about the family's neighborhoods was asked last,
    /// and which one the saved list answers.
    private var neighborhoodsAsked = 0
    private var neighborhoodsTaken = 0

    /// Everything the family's Front Door shows or offers.
    public func loadFrontDoor() async {
        guard let host, !isClanFamily else { return }
        await host.remoteInvites.loadRemoteInviteState()
        await loadFrontDoorInbox()
        // Each neighborhood says whether this person may invite families to it.
        for membership in host.activeFamilyNeighborhoodMemberships {
            await loadNeighborhood(hoodBaseURLString: membership.hoodBaseURLString)
        }
    }

    public func loadFrontDoorInbox() async {
        guard host?.houseCan.may(.representFamily) == true else {
            frontDoorInbox = nil
            frontDoorInboxError = nil
            return
        }
        guard let client = try? primarySignedClient() else { return }
        isFoundingBusy = true
        defer { isFoundingBusy = false }
        foundingError = nil
        frontDoorInboxError = nil
        do {
            frontDoorInbox = try await client.getFrontDoorInbox()
        } catch {
            frontDoorInbox = nil
            frontDoorInboxError = FriendlyError.foundingBoxMessage(for: error)
        }
    }

    private func loadNeighborhood(hoodBaseURLString: String) async {
        await host?.neighborhoodModel(hoodBaseURLString: hoodBaseURLString)?
            .hood?.loadNeighborhoodMembers()
    }

    public var frontDoorInboxViewModel: FrontDoorInboxViewModel {
        FrontDoorInboxViewModel.make(
            representsFamily: host?.houseCan.may(.representFamily) == true,
            inbox: frontDoorInbox)
    }

    // MARK: Which neighborhoods the family is in

    /// Asks the family's box which neighborhoods the family is in. Its
    /// answer is the only thing that changes the ones on this phone;
    /// until it comes, the last answer stays. One that arrives after the
    /// answer to a later question is old and is dropped.
    func loadNeighborhoods() async throws {
        guard let host, let client = host.signedClient else { throw BoxRequestError.notConnected }
        neighborhoodsAsked += 1
        let question = neighborhoodsAsked
        let listed = try await client.getFamilyNeighborhoods()
        guard question > neighborhoodsTaken, var record = host.activeFamily else { return }
        neighborhoodsTaken = question
        let before = record.neighborhoodMemberships
        let rows = record.memberships(listedByBox: listed)
        guard rows != before else { return }
        record.neighborhoodMemberships = rows
        try host.familyStore.updateFamily(record)
        for gone in before where !rows.contains(where: { $0.id == gone.id }) {
            host.closeNeighborhood(hoodBaseURLString: gone.hoodBaseURLString)
        }
    }

    /// Asks whether the family is still in this neighborhood. If not, it
    /// is gone from here, `notice` says so, and the answer is true.
    func askIfLeft(_ membership: NeighborhoodMembership, notice: String) async throws -> Bool {
        try await loadNeighborhoods()
        guard let host, !host.activeFamilyNeighborhoodMemberships.contains(where: {
            $0.id == membership.id
        }) else { return false }
        foundingError = nil
        foundingNotice = notice
        return true
    }

    // MARK: Founding

    /// Found a neighborhood. When the family has no name on the box
    /// yet, `familyName` is the name the founder typed right on the
    /// founding screen: it is saved to the box first
    /// (`POST /household/config`), and founding only proceeds with
    /// the saved name. A save failure stops founding and shows the
    /// box's reason — founding never dead-ends on an unnamed family.
    public func foundNeighborhood(named rawName: String, familyName inlineFamilyName: String? = nil) async {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            foundingError = "Enter a neighborhood name."
            return
        }
        guard let host, let home = host.activeFamily else {
            foundingError = "Your family is unavailable, so the neighborhood cannot be started."
            return
        }
        switch FoundingNamePlan.plan(
            currentHouseholdName: host.familyConfig.householdName,
            inlineFamilyName: inlineFamilyName) {
        case .foundWithSavedName:
            break
        case .saveThenFound(let newName):
            guard let saver = try? primarySignedClient() else {
                foundingError = "Could not reach your box to save your family name."
                return
            }
            isFoundingBusy = true
            foundingError = nil
            foundingNotice = nil
            do {
                let saved = try await saver.setHouseholdName(newName)
                host.tookFamilyName(saved)
            } catch {
                isFoundingBusy = false
                foundingError = "Could not save your family name: \(FriendlyError.foundingBoxMessage(for: error))"
                return
            }
        case .refuseEmptyFamilyName:
            foundingError = "Give your family a name below, then found the neighborhood."
            return
        }
        isFoundingBusy = true
        defer { isFoundingBusy = false }
        foundingError = nil
        foundingNotice = nil
        do {
            let identity = try familyIdentity()
            let client = try primarySignedClient()
            guard let boxNode = try await client.nodeInfo().node_pubkey, !boxNode.isEmpty else {
                foundingError = Self.boxDidNotSayWhoItIs
                return
            }
            let familyId = try await FamilyIds.ensure(client: client, founder: identity)
            let foundedAt = UInt64(Date().timeIntervalSince1970)
            let id = try NeighborhoodFoundingCrypto.makeNeighborhoodId()
            let sigs = try NeighborhoodFoundingCrypto.clanFoundSignatures(
                identity: identity,
                neighborhoodId: id,
                familyIdHex: familyId,
                boxNodeHex: boxNode,
                foundedAt: foundedAt)
            let reply = try await client.foundNeighborhood(
                neighborhoodName: name,
                neighborhoodId: id.twHex,
                foundedAt: foundedAt,
                signature: sigs.found,
                admitSignature: sigs.admit,
                acceptSignature: sigs.accept)
            if let serverError = reply.error {
                foundingError = serverError
                return
            }
            guard let dataset = reply.neighborhood_dataset, !dataset.isEmpty else {
                foundingError = "The box did not confirm the neighborhood was created."
                return
            }
            let hoodBase = NeighborhoodFoundingURLs.hoodBase(from: home.nodeURLString, dataset: dataset)
            foundingNotice = "“\(name)” is ready."
            try await loadNeighborhoods()
            await loadNeighborhood(hoodBaseURLString: hoodBase)
        } catch {
            foundingError = FriendlyError.foundingBoxMessage(for: error)
            askAgainIfRefused(error)
        }
    }

    /// Joining a neighborhood signs for the box the family lives on.
    private static let boxDidNotSayWhoItIs = "Your box did not say who it is. Update it and try again."

    // MARK: Invites to this family

    public func acceptFrontDoorInvite(_ invite: FrontDoorInvite) async {
        guard let invitedName = invite.invited_household_name,
              !invitedName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            foundingError = "This invitation does not name your household, so it cannot be accepted."
            return
        }
        guard let host, let me = myPubkeyHex, let client = try? primarySignedClient(),
              let identity = try? familyIdentity() else {
            foundingError = "Your founder identity or box connection is unavailable, so the invite cannot be accepted."
            return
        }
        isFoundingBusy = true
        defer { isFoundingBusy = false }
        foundingError = nil
        do {
            guard let boxNode = try await client.nodeInfo().node_pubkey, !boxNode.isEmpty else {
                foundingError = Self.boxDidNotSayWhoItIs
                return
            }
            let familyId = try await FamilyIds.ensure(client: client, founder: identity)
            let acceptedAt = UInt64(Date().timeIntervalSince1970)
            let acceptSig = try NeighborhoodFoundingCrypto.acceptSignature(
                neighborhoodFounderHex: invite.neighborhood_founder_pubkey,
                neighborhoodIdHex: invite.neighborhood_id,
                householdFounderHex: me,
                familyIdHex: familyId,
                boxNodeHex: boxNode,
                acceptedAt: acceptedAt,
                signer: identity)
            let reply = try await client.acceptFrontDoorInbox(
                inviteId: invite.invite_id,
                acceptedAt: acceptedAt,
                acceptSignature: acceptSig)
            if let err = reply.error {
                foundingError = err
                return
            }
            // This box's own name for it; the invite carries the founding box's.
            guard let hoodDataset = reply.neighborhood_dataset, !hoodDataset.isEmpty else {
                foundingError = "The box did not confirm where the neighborhood is."
                return
            }
            guard let nodeBase = host.activeFamily?.nodeURLString ?? client.baseURLString else {
                foundingError = TinyWebClientConfiguration.missingBaseURLMessage
                return
            }
            let hoodBase = NeighborhoodFoundingURLs.hoodBase(
                from: nodeBase,
                dataset: hoodDataset)
            let synced = reply.synced == true
            if reply.status == FrontDoorInboxActionResponse.awaitingFounder {
                foundingNotice = "You accepted “\(invite.neighborhood_name)”. It opens once its founder approves your family."
            } else {
                foundingNotice = "You joined “\(invite.neighborhood_name)”."
                    + (synced ? "" : " It is still arriving from the other family's box.")
            }
            await loadFrontDoorInbox()
            try await loadNeighborhoods()
            if synced { await loadNeighborhood(hoodBaseURLString: hoodBase) }
        } catch {
            foundingError = FriendlyError.foundingBoxMessage(for: error)
            askAgainIfRefused(error)
        }
    }

    /// The neighborhood founder's yes to a family that accepted first. A
    /// link and its words may have been passed on, so the founder reads
    /// the name and decides; a family whose own box took the invite is
    /// approved without asking (`completePendingAdmissions`).
    public func approveFamily(_ invite: FrontDoorInvite) async {
        let family = invite.invited_household_founder_pubkey?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let familyId = invite.invited_family_id?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let name = invite.invited_household_name?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !family.isEmpty, !familyId.isEmpty, !name.isEmpty else {
            foundingError = "The box does not say which family accepted, so it cannot be approved."
            return
        }
        guard let nodeBase = host?.activeFamily?.nodeURLString,
              let identity = try? familyIdentity() else {
            foundingError = "Your founder identity or box connection is unavailable, so the family cannot be approved."
            return
        }
        let hoodBase = NeighborhoodFoundingURLs.hoodBase(
            from: nodeBase, dataset: invite.foundingDataset)
        isFoundingBusy = true
        defer { isFoundingBusy = false }
        foundingError = nil
        do {
            try await admitHousehold(
                hoodClient: signedClient(baseURLString: hoodBase), identity: identity,
                neighborhoodIdHex: invite.neighborhood_id,
                householdFounderHex: family,
                familyIdHex: familyId)
            foundingNotice = "You approved \(name) for “\(invite.neighborhood_name)”."
            await loadFrontDoorInbox()
            await loadNeighborhood(hoodBaseURLString: hoodBase)
        } catch {
            foundingError = FriendlyError.foundingBoxMessage(for: error)
            askAgainIfRefused(error)
        }
    }

    /// Also takes back an acceptance the neighborhood's founder has not
    /// approved yet.
    public func declineFrontDoorInvite(_ invite: FrontDoorInvite) async {
        guard let me = myPubkeyHex, let client = try? primarySignedClient(),
              let identity = try? familyIdentity() else {
            foundingError = "Your founder identity or box connection is unavailable, so the invite cannot be declined."
            return
        }
        isFoundingBusy = true
        defer { isFoundingBusy = false }
        foundingError = nil
        do {
            let declinedAt = UInt64(Date().timeIntervalSince1970)
            let sig = try NeighborhoodFoundingCrypto.declineSignature(
                neighborhoodFounderHex: invite.neighborhood_founder_pubkey,
                householdFounderHex: me,
                inviteId: invite.invite_id,
                declinedAt: declinedAt,
                signer: identity)
            let reply = try await client.declineFrontDoorInbox(
                inviteId: invite.invite_id,
                neighborhoodFounderPubkey: invite.neighborhood_founder_pubkey,
                householdFounderPubkey: me,
                declinedAt: declinedAt,
                signature: sig)
            if let err = reply.error {
                foundingError = err
                return
            }
            foundingNotice = "Declined the invitation to “\(invite.neighborhood_name)”."
            await loadFrontDoorInbox()
            try await loadNeighborhoods()
        } catch {
            foundingError = FriendlyError.foundingBoxMessage(for: error)
            askAgainIfRefused(error)
        }
    }

    public func redeemFoundingInviteWords() async {
        guard let client = try? primarySignedClient() else {
            foundingError = "Your box connection is unavailable, so the invite cannot be redeemed."
            return
        }
        let words = redeemFoundingWords.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else {
            foundingError = "Enter the three words from the invite."
            return
        }
        isFoundingBusy = true
        defer { isFoundingBusy = false }
        foundingError = nil
        do {
            let parts = words.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            guard parts.count == 3 else {
                foundingError = "Enter exactly three words."
                return
            }
            // Source the full founding payload from the RECEIVED
            // invite: the link the invited founder holds, or a
            // stored received invite in the inbox. Never from this
            // phone's last issued invite.
            let payload: FoundingInvitePayload
            let wordKeyHex: String
            let receivedLink: RemoteInviteLink?
            if !redeemFoundingLink.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                guard let parsed = try? RemoteInviteLinkCodec.parse(redeemFoundingLink) else {
                    foundingError = "That is not a complete founding invite link. Paste the whole received link and try again."
                    return
                }
                receivedLink = parsed
            } else {
                receivedLink = host?.joining.remoteJoinLink
            }
            if let receivedLink {
                do {
                    let derived = try FoundingInvitePayload.fromReceivedLink(
                        receivedLink, words: parts)
                    payload = derived.payload
                    wordKeyHex = derived.wordKeyHex
                } catch {
                    foundingError = "That link could not be opened with these words, or it does not carry the founding invite details. Paste the received founding link and check the three words."
                    return
                }
            } else if let stored = frontDoorInbox?.incoming.first(where: {
                $0.sealed_payload?.isEmpty == false
            }) {
                let key = try RemoteInviteCrypto.wordKey(
                    inviteIdHex: stored.invite_id, words: parts)
                guard let derived = FoundingInvitePayload.fromStoredInvite(
                    stored, wordKeyHex: key.twHex) else {
                    foundingError = "The stored invite is missing founding details, so it cannot be redeemed. Paste the received founding link instead."
                    return
                }
                payload = derived
                wordKeyHex = key.twHex
            } else {
                foundingError = "Paste the received founding invite link first, then the three words."
                return
            }
            let reply = try await client.redeemFrontDoorInbox(
                payload: payload, wordKeyHex: wordKeyHex)
            if let err = reply.error {
                foundingError = err
                return
            }
            foundingNotice = "Invite landed in your Front Door inbox."
            redeemFoundingWords = ""
            redeemFoundingLink = ""
            await loadFrontDoorInbox()
        } catch {
            foundingError = FriendlyError.foundingBoxMessage(for: error)
            askAgainIfRefused(error)
        }
    }
}

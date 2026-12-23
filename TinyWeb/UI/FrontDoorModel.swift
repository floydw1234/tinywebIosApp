import Combine
import Foundation

/// What the front door needs from the family it belongs to.
@MainActor
protocol FrontDoorHost: NeighborhoodSigningHost {
    var activeFamily: FamilyRecord? { get }
    var families: [FamilyRecord] { get }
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

    func upsertNeighborhoodMembership(
        hoodBaseURL: String,
        neighborhoodName: String?,
        dataset: String?,
        on familyId: String
    ) throws {
        guard let host, var record = host.familyStore.record(id: familyId) else { return }
        let entry = NeighborhoodMembership(
            hoodBaseURLString: hoodBaseURL,
            neighborhoodName: neighborhoodName,
            datasetName: dataset)
        if let index = record.neighborhoodMemberships.firstIndex(where: {
            $0.hoodBaseURLString == hoodBaseURL
        }) {
            record.neighborhoodMemberships[index] = entry
        } else {
            record.neighborhoodMemberships.append(entry)
        }
        try host.familyStore.updateFamily(record)
    }

    /// The neighborhoods the family's box just listed replace the ones
    /// saved here. `before` is what was saved when the box was asked: if
    /// this phone founded, joined or left one meanwhile, the answer is
    /// already old and is dropped; the next refresh asks again.
    func take(_ listed: [FamilyNeighborhood], askedWith before: [NeighborhoodMembership]) throws {
        guard let host, var record = host.activeFamily,
              record.neighborhoodMemberships.map(\.id) == before.map(\.id) else { return }
        let rows = record.memberships(listedByBox: listed)
        guard rows != record.neighborhoodMemberships else { return }
        record.neighborhoodMemberships = rows
        try host.familyStore.updateFamily(record)
        for gone in before where !rows.contains(where: { $0.id == gone.id }) {
            host.closeNeighborhood(hoodBaseURLString: gone.hoodBaseURLString)
        }
    }

    /// The family is no longer in this neighborhood: its record, the
    /// neighborhood's model and any screen of it go. The family's own
    /// data was never touched, so nothing reloads.
    func forget(_ membership: NeighborhoodMembership, notice: String) {
        guard let host, let familyId = host.activeFamilyId else { return }
        if var record = host.familyStore.record(id: familyId) {
            record.neighborhoodMemberships.removeAll {
                $0.hoodBaseURLString == membership.hoodBaseURLString
            }
            do {
                try host.familyStore.updateFamily(record)
            } catch { host.surface(error); return }
        }
        host.closeNeighborhood(hoodBaseURLString: membership.hoodBaseURLString)
        foundingError = nil
        foundingNotice = notice
    }

    private func homeFamilyOnSameBox(as record: FamilyRecord?) -> FamilyRecord? {
        let anchor = record ?? host?.activeFamily
        guard let anchor else { return nil }
        let primary = NeighborhoodFoundingURLs.primaryBase(from: anchor.nodeURLString)
        if anchor.kind == .home,
           NeighborhoodFoundingURLs.primaryBase(from: anchor.nodeURLString) == primary {
            return anchor
        }
        return host?.families.first {
            $0.kind == .home
                && NeighborhoodFoundingURLs.primaryBase(from: $0.nodeURLString) == primary
        }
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
            let foundedAt = UInt64(Date().timeIntervalSince1970)
            let id = try NeighborhoodFoundingCrypto.makeNeighborhoodId()
            let sigs = try NeighborhoodFoundingCrypto.clanFoundSignatures(
                identity: identity,
                neighborhoodId: id,
                neighborhoodName: name,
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
            try upsertNeighborhoodMembership(
                hoodBaseURL: hoodBase,
                neighborhoodName: name,
                dataset: dataset,
                on: home.id)
            foundingNotice = "“\(name)” is ready."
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
            let acceptedAt = UInt64(Date().timeIntervalSince1970)
            let acceptSig = try NeighborhoodFoundingCrypto.acceptSignature(
                neighborhoodFounderHex: invite.neighborhood_founder_pubkey,
                neighborhoodIdHex: invite.neighborhood_id,
                householdFounderHex: me,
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
            if let home = homeFamilyOnSameBox(as: host.activeFamily) ?? host.activeFamily {
                try upsertNeighborhoodMembership(
                    hoodBaseURL: hoodBase,
                    neighborhoodName: invite.neighborhood_name,
                    dataset: hoodDataset,
                    on: home.id)
            }
            let synced = reply.synced == true
            if reply.status == FrontDoorInboxActionResponse.awaitingFounder {
                foundingNotice = "You accepted “\(invite.neighborhood_name)”. It opens once its founder approves your family."
            } else {
                foundingNotice = "You joined “\(invite.neighborhood_name)”."
                    + (synced ? "" : " It is still arriving from the other family's box.")
            }
            await loadFrontDoorInbox()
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
        let name = invite.invited_household_name?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !family.isEmpty, !name.isEmpty else {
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
                householdFounderHex: family)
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
            let notice = "Declined the invitation to “\(invite.neighborhood_name)”."
            if let given = reply.neighborhood_dataset, let host,
               let nodeBase = host.activeFamily?.nodeURLString {
                let hoodBase = NeighborhoodFoundingURLs.hoodBase(from: nodeBase, dataset: given)
                if let membership = host.activeFamilyNeighborhoodMemberships.first(where: {
                    $0.hoodBaseURLString == hoodBase
                }) {
                    forget(membership, notice: notice)
                }
            }
            foundingNotice = notice
            await loadFrontDoorInbox()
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

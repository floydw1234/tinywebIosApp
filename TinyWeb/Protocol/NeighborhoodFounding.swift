import Foundation

/// Neighborhood founding wire types and signing helpers. Digests
/// match `identity.rs` on the Rust server (see founding REPORT).

public enum NeighborhoodFoundingError: Error, Equatable {
    case invalidPubkey
    case missingHouseholdName
    case missingNeighborhoodName
    case missingInviteTarget
    case foundingDetailsUnavailable
}

public struct ClanConfig: Codable, Equatable {
    public var neighborhood_name: String
    public var neighborhood_founder_pubkey: String
    /// Its own, picked at founding: 32 bytes, in hex. The name may change.
    public var neighborhood_id: String
    public var founded_at: UInt64
    public var signature: String

    public init(
        neighborhood_name: String,
        neighborhood_founder_pubkey: String,
        neighborhood_id: String,
        founded_at: UInt64,
        signature: String
    ) {
        self.neighborhood_name = neighborhood_name
        self.neighborhood_founder_pubkey = neighborhood_founder_pubkey
        self.neighborhood_id = neighborhood_id
        self.founded_at = founded_at
        self.signature = signature
    }
}

public struct NeighborhoodMemberFamily: Codable, Equatable {
    public var household_founder_pubkey: String
    public var household_name: String
}

public struct NeighborhoodMemberRow: Codable, Equatable, Identifiable, CarriesCapabilities {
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
    public var capabilities: Capabilities?

    public var id: String { household_founder_pubkey }

    /// What the family calls itself now. Blank from the box means the
    /// family's own box has not said its name to this one yet.
    public var familyName: String {
        let name = household_name.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? "A family" : name
    }
}

public struct NeighborhoodFoundResponse: Codable, Equatable {
    /// The name the family's box gave the new neighborhood.
    public var neighborhood_dataset: String?
    public var clan_config: ClanConfig?
    public var member: NeighborhoodMemberRow?
    public var error: String?
}

public struct NeighborhoodClanResponse: Codable, Equatable, CarriesCapabilities {
    public var clan_config: ClanConfig?
    public var members: [NeighborhoodMemberRow]?
    public var capabilities: Capabilities?
}

public struct NeighborhoodMembersResponse: Codable, Equatable, CarriesCapabilities {
    public var members: [NeighborhoodMemberRow]
    public var capabilities: Capabilities?
}

public struct NeighborhoodMemberMutationResponse: Codable, Equatable {
    public var status: String?
    public var member: NeighborhoodMemberRow?
    public var error: String?
}

/// Whether a neighborhood's answers no longer show this family: it
/// reports no neighborhood at all, or a non-empty member list (from
/// either neighborhood endpoint) without this family as an active or
/// pending member. An empty list while there still is a neighborhood
/// says nothing: right after founding it can lag. A yes is a reason to
/// ask the family's own box, which alone says what the family is in.
public enum NeighborhoodStaleCheck {
    public static func isGone(
        clanConfig: ClanConfig?,
        members: [NeighborhoodMemberRow],
        myHouseholdFounderPubkey: String?
    ) -> Bool {
        guard let me = myHouseholdFounderPubkey, !me.isEmpty else { return false }
        guard clanConfig != nil else { return true }
        guard !members.isEmpty else { return false }
        return !members.contains {
            $0.household_founder_pubkey == me
                && ($0.status == "active" || $0.status == "pending")
        }
    }
}

public struct FrontDoorInvite: Codable, Equatable, Identifiable {
    public var invite_id: String
    public var neighborhood_name: String
    public var neighborhood_dataset: String?
    public var neighborhood_founder_pubkey: String
    public var neighborhood_id: String
    public var founding_box_url: String?
    public var target_box_url: String?
    public var invited_household_founder_pubkey: String?
    /// The invited family's id, as its own box said: what the founder admits.
    public var invited_family_id: String?
    public var invited_household_name: String?
    public var member_families: [NeighborhoodMemberFamily]?
    public var expires_at: UInt64?
    public var transport: String?
    public var delivered: Bool?
    public var direction: String?
    public var status: String?
    public var verifier_hash: String?
    public var sealed_payload: String?
    public var signature: String?

    public var id: String { invite_id }

    public init(
        invite_id: String,
        neighborhood_name: String,
        neighborhood_founder_pubkey: String,
        neighborhood_id: String,
        neighborhood_dataset: String? = nil,
        founding_box_url: String? = nil,
        target_box_url: String? = nil,
        invited_household_founder_pubkey: String? = nil,
        invited_family_id: String? = nil,
        invited_household_name: String? = nil,
        member_families: [NeighborhoodMemberFamily]? = nil,
        expires_at: UInt64? = nil,
        transport: String? = nil,
        delivered: Bool? = nil,
        direction: String? = nil,
        status: String? = nil,
        verifier_hash: String? = nil,
        sealed_payload: String? = nil,
        signature: String? = nil
    ) {
        self.invite_id = invite_id
        self.neighborhood_name = neighborhood_name
        self.neighborhood_founder_pubkey = neighborhood_founder_pubkey
        self.neighborhood_id = neighborhood_id
        self.neighborhood_dataset = neighborhood_dataset
        self.founding_box_url = founding_box_url
        self.target_box_url = target_box_url
        self.invited_household_founder_pubkey = invited_household_founder_pubkey
        self.invited_family_id = invited_family_id
        self.invited_household_name = invited_household_name
        self.member_families = member_families
        self.expires_at = expires_at
        self.transport = transport
        self.delivered = delivered
        self.direction = direction
        self.status = status
        self.verifier_hash = verifier_hash
        self.sealed_payload = sealed_payload
        self.signature = signature
    }
}

extension FrontDoorInvite {
    /// The family accepted, and the neighborhood's founder has not
    /// approved it yet.
    public var awaitsFounder: Bool { status == FrontDoorInboxActionResponse.awaitingFounder }

    public var isAnswerable: Bool {
        status == nil || status == "pending" || status == "delivered"
    }

    /// The neighborhood's name on the box that founded it.
    public var foundingDataset: String {
        neighborhood_dataset ?? NeighborhoodFoundingURLs.defaultDatasetName
    }

    /// Where the invitation stands, in plain words, for the family that
    /// `received` it or the one that sent it.
    public func statusText(received: Bool) -> String? {
        let named = invited_household_name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let family = named.isEmpty ? "The other family" : named
        switch status {
        case "pending":
            return received ? "Waiting for your answer." : "Not delivered yet. Share its link and three words."
        case "delivered":
            return received ? "Waiting for your answer." : "Delivered. Waiting for \(family) to answer."
        case FrontDoorInboxActionResponse.awaitingFounder:
            return received
                ? "You accepted. Waiting for the neighborhood's founder to approve your family."
                : "\(family) accepted. Approve them to let them in."
        case "accepted": return received ? "You joined." : "\(family) joined."
        case "declined": return received ? "You declined." : "\(family) declined."
        case "burned": return "Closed after too many wrong tries at the words."
        case "expired": return "Expired."
        case "cancelled": return "Cancelled."
        default: return status
        }
    }
}

/// The buttons a received invitation offers; nil where there is none.
public struct InviteAnswers: Equatable {
    public var accept: String?
    public var decline: String?

    public init(accept: String?, decline: String?) {
        self.accept = accept
        self.decline = decline
    }

    public static func of(_ invite: FrontDoorInvite) -> InviteAnswers {
        if invite.isAnswerable { return InviteAnswers(accept: "Accept", decline: "Decline") }
        return InviteAnswers(accept: nil, decline: invite.awaitsFounder ? "Take back" : nil)
    }
}

public struct FrontDoorInboxResponse: Codable, Equatable {
    public var incoming: [FrontDoorInvite]
    public var outgoing: [FrontDoorInvite]

    public init(incoming: [FrontDoorInvite] = [], outgoing: [FrontDoorInvite] = []) {
        self.incoming = incoming
        self.outgoing = outgoing
    }

    private enum CodingKeys: String, CodingKey {
        case incoming, outgoing
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        incoming = try c.decodeIfPresent([FrontDoorInvite].self, forKey: .incoming) ?? []
        outgoing = try c.decodeIfPresent([FrontDoorInvite].self, forKey: .outgoing) ?? []
    }
}

public struct FrontDoorInboxActionResponse: Codable, Equatable {
    /// The `status` of an acceptance the neighborhood's founder has yet
    /// to approve.
    public static let awaitingFounder = "awaiting_founder"

    public var status: String?
    /// After accepting: this box's own name for the neighborhood, and
    /// whether it has arrived from the founding box yet. After taking an
    /// acceptance back: the neighborhood given up.
    public var neighborhood_dataset: String?
    public var synced: Bool?
    public var error: String?
}

public struct NeighborhoodInviteIssueResponse: Codable, Equatable {
    public var transport: String?
    public var delivered: Bool?
    public var direction: String?
    public var invite_id: String?
    public var invited_household_founder_pubkey: String?
    public var invited_household_name: String?
    public var invited_family_id: String?
    public var error: String?
}

/// `GET`/`POST /family/id`: the family's own id, null until its founder
/// gives it one.
public struct FamilyIdRecord: Codable, Equatable {
    public var family_id: String?
    public var error: String?
}

/// Sealed founding-invite payload carried by the shareable link.
/// It carries every founding field the words redeem needs, so the
/// invited founder can rebuild the full server payload from the
/// received link plus the three words.
public struct FoundingSealedPayload: Codable, Equatable {
    public var v: Int
    public var invite_id: String
    public var neighborhood_id: String
    public var role: String
    public var membership_kind: String
    public var sponsor: String
    public var issuer: String
    public var expires_at: UInt64
    public var signature: String
    public var neighborhood_name: String
    public var neighborhood_dataset: String
    public var founding_box_url: String
    public var target_box_url: String
    public var invited_household_founder_pubkey: String?
    public var invited_household_name: String?
    public var member_families: [NeighborhoodMemberFamily]

    public init(
        v: Int = 2, invite_id: String, neighborhood_id: String, role: String,
        membership_kind: String, sponsor: String, issuer: String,
        expires_at: UInt64, signature: String,
        neighborhood_name: String, neighborhood_dataset: String,
        founding_box_url: String, target_box_url: String,
        invited_household_founder_pubkey: String? = nil,
        invited_household_name: String? = nil,
        member_families: [NeighborhoodMemberFamily] = []
    ) {
        self.v = v; self.invite_id = invite_id; self.neighborhood_id = neighborhood_id
        self.role = role; self.membership_kind = membership_kind
        self.sponsor = sponsor; self.issuer = issuer
        self.expires_at = expires_at; self.signature = signature
        self.neighborhood_name = neighborhood_name
        self.neighborhood_dataset = neighborhood_dataset
        self.founding_box_url = founding_box_url
        self.target_box_url = target_box_url
        self.invited_household_founder_pubkey = invited_household_founder_pubkey
        self.invited_household_name = invited_household_name
        self.member_families = member_families
    }
}

/// The full founding payload `parse_founding_payload` reads on the
/// server, shared by invite issue, deliver, and words redeem.
public struct FoundingInvitePayload: Equatable {
    public var invite_id: String
    public var neighborhood_name: String
    public var neighborhood_dataset: String
    public var neighborhood_founder_pubkey: String
    public var neighborhood_id: String
    public var founding_box_url: String
    public var target_box_url: String
    public var invited_household_founder_pubkey: String?
    public var invited_household_name: String?
    public var member_families: [NeighborhoodMemberFamily]
    public var expires_at: UInt64
    public var verifier_hash: String
    public var sealed_payload: String
    public var signature: String

    public init(
        invite_id: String, neighborhood_name: String, neighborhood_dataset: String,
        neighborhood_founder_pubkey: String, neighborhood_id: String,
        founding_box_url: String, target_box_url: String,
        invited_household_founder_pubkey: String? = nil,
        invited_household_name: String? = nil,
        member_families: [NeighborhoodMemberFamily] = [],
        expires_at: UInt64, verifier_hash: String, sealed_payload: String,
        signature: String
    ) {
        self.invite_id = invite_id
        self.neighborhood_name = neighborhood_name
        self.neighborhood_dataset = neighborhood_dataset
        self.neighborhood_founder_pubkey = neighborhood_founder_pubkey
        self.neighborhood_id = neighborhood_id
        self.founding_box_url = founding_box_url
        self.target_box_url = target_box_url
        self.invited_household_founder_pubkey = invited_household_founder_pubkey
        self.invited_household_name = invited_household_name
        self.member_families = member_families
        self.expires_at = expires_at
        self.verifier_hash = verifier_hash
        self.sealed_payload = sealed_payload
        self.signature = signature
    }

    /// Exactly the `parse_founding_payload` field set. The invited
    /// founder key is omitted when unknown so the server can learn
    /// it from the target box; an empty household name is omitted
    /// the same way (the server defaults it to empty).
    public func body() -> [String: Any] {
        var body: [String: Any] = [
            "invite_id": invite_id,
            "neighborhood_name": neighborhood_name,
            "neighborhood_dataset": neighborhood_dataset,
            "neighborhood_founder_pubkey": neighborhood_founder_pubkey,
            "neighborhood_id": neighborhood_id,
            "founding_box_url": founding_box_url,
            "target_box_url": target_box_url,
            "member_families": member_families.map {
                ["household_founder_pubkey": $0.household_founder_pubkey,
                 "household_name": $0.household_name]
            },
            "expires_at": expires_at,
            "verifier_hash": verifier_hash,
            "sealed_payload": sealed_payload,
            "signature": signature,
        ]
        if let invited_household_founder_pubkey,
           !invited_household_founder_pubkey.isEmpty {
            body["invited_household_founder_pubkey"] = invited_household_founder_pubkey
        }
        if let invited_household_name, !invited_household_name.isEmpty {
            body["invited_household_name"] = invited_household_name
        }
        return body
    }

    /// Redeem body: the full founding payload plus `word_key`.
    public func redeemBody(wordKeyHex: String) -> [String: Any] {
        var body = body()
        body["word_key"] = wordKeyHex
        return body
    }

    /// Rebuild the payload from a stored received invite (an inbox
    /// row) plus the word key the three words derive. The verifier
    /// is recomputed from the word key when the row does not carry
    /// it, which the server's inbox JSON does not.
    public static func fromStoredInvite(
        _ invite: FrontDoorInvite, wordKeyHex: String
    ) -> FoundingInvitePayload? {
        guard !invite.neighborhood_name.isEmpty,
              !invite.neighborhood_founder_pubkey.isEmpty,
              let sealed = invite.sealed_payload, !sealed.isEmpty,
              let expires = invite.expires_at,
              let signature = invite.signature, !signature.isEmpty else {
            return nil
        }
        let verifier: String
        if let carried = invite.verifier_hash, !carried.isEmpty {
            verifier = carried
        } else if let keyData = try? TinyWebHex.decode(wordKeyHex), keyData.count == 32 {
            verifier = RemoteInviteCrypto.verifierHash(wordKey: keyData).twHex
        } else {
            return nil
        }
        return FoundingInvitePayload(
            invite_id: invite.invite_id,
            neighborhood_name: invite.neighborhood_name,
            neighborhood_dataset: invite.neighborhood_dataset
                ?? NeighborhoodFoundingURLs.defaultDatasetName,
            neighborhood_founder_pubkey: invite.neighborhood_founder_pubkey,
            neighborhood_id: invite.neighborhood_id,
            founding_box_url: invite.founding_box_url ?? "",
            target_box_url: invite.target_box_url ?? "",
            invited_household_founder_pubkey: invite.invited_household_founder_pubkey,
            invited_household_name: invite.invited_household_name,
            member_families: invite.member_families ?? [],
            expires_at: expires,
            verifier_hash: verifier,
            sealed_payload: sealed,
            signature: signature)
    }

    /// Rebuild the payload from a received founding link plus its
    /// three words. This is the invited founder's copy of the
    /// invite, never this phone's last issued invite.
    public static func fromReceivedLink(
        _ link: RemoteInviteLink, words: [String]
    ) throws -> (payload: FoundingInvitePayload, wordKeyHex: String) {
        let wordKey = try RemoteInviteCrypto.wordKey(
            inviteIdHex: link.inviteId, words: words)
        let sealed: FoundingSealedPayload
        do {
            sealed = try RemoteInviteCrypto.unsealFounding(
                sealedPayload: link.sealedPayload, wordKey: wordKey)
        } catch {
            throw NeighborhoodFoundingError.foundingDetailsUnavailable
        }
        guard sealed.invite_id.lowercased() == link.inviteId.lowercased() else {
            throw NeighborhoodFoundingError.foundingDetailsUnavailable
        }
        let foundingBox = sealed.founding_box_url.isEmpty
            ? (link.nodeBase ?? "") : sealed.founding_box_url
        let payload = FoundingInvitePayload(
            invite_id: link.inviteId,
            neighborhood_name: sealed.neighborhood_name,
            neighborhood_dataset: sealed.neighborhood_dataset,
            neighborhood_founder_pubkey: sealed.sponsor,
            neighborhood_id: sealed.neighborhood_id,
            founding_box_url: NeighborhoodFoundingURLs.normalizeBoxURL(foundingBox),
            target_box_url: sealed.target_box_url,
            invited_household_founder_pubkey: sealed.invited_household_founder_pubkey,
            invited_household_name: sealed.invited_household_name,
            member_families: sealed.member_families,
            expires_at: sealed.expires_at,
            verifier_hash: RemoteInviteCrypto.verifierHash(wordKey: wordKey).twHex,
            sealed_payload: link.sealedPayload,
            signature: sealed.signature)
        return (payload, wordKey.twHex)
    }
}

/// UI-facing inbox summary, for whoever may act for the family.
public struct FrontDoorInboxViewModel: Equatable {
    public var showsInbox: Bool
    public var incoming: [FrontDoorInvite]
    public var outgoing: [FrontDoorInvite]

    public init(showsInbox: Bool, incoming: [FrontDoorInvite], outgoing: [FrontDoorInvite]) {
        self.showsInbox = showsInbox
        self.incoming = incoming
        self.outgoing = outgoing
    }

    public static func make(representsFamily: Bool, inbox: FrontDoorInboxResponse?) -> Self {
        guard representsFamily, let inbox else {
            return FrontDoorInboxViewModel(showsInbox: false, incoming: [], outgoing: [])
        }
        return FrontDoorInboxViewModel(
            showsInbox: true, incoming: inbox.incoming, outgoing: inbox.outgoing)
    }
}

public enum NeighborhoodFoundingURLs {
    public static let defaultDatasetName = "hood"

    /// `<home-or-api-base>/d/<dataset>` for hood TWREQUEST calls.
    public static func hoodBase(from nodeURLString: String, dataset: String) -> String {
        var trimmed = nodeURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") { trimmed.removeLast() }
        if let hosted = FamilyRecord.hostedDatasetName(forNodeURLString: trimmed) {
            // Already on a hood dataset — normalize to the requested name when it matches.
            if hosted == dataset { return trimmed }
            return primaryBase(from: trimmed) + "/d/\(dataset)"
        }
        return "\(trimmed)/d/\(dataset)"
    }

    /// Strip a trailing `/d/<name>` hosted suffix to reach primary routes.
    public static func primaryBase(from nodeURLString: String) -> String {
        guard let url = URL(string: nodeURLString) else { return nodeURLString }
        let segments = url.pathComponents.filter { $0 != "/" && !$0.isEmpty }
        guard segments.count >= 2 else { return nodeURLString.trimmingCharacters(in: .whitespacesAndNewlines) }
        for index in segments.indices.dropLast() where segments[index] == "d" {
            let prefix = segments[..<index]
            var path = prefix.isEmpty ? "" : "/" + prefix.joined(separator: "/")
            if let host = url.host {
                var base = "\(url.scheme ?? "https")://\(host)"
                if let port = url.port { base += ":\(port)" }
                base += path
                return base
            }
        }
        var trimmed = nodeURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") { trimmed.removeLast() }
        return trimmed
    }

    public static func normalizeBoxURL(_ raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while value.hasSuffix("/") { value.removeLast() }
        return value
    }
}

public enum NeighborhoodFoundingCrypto {
    public static func sign(
        digest: Data, identity: TinyWebIdentity
    ) throws -> String {
        let sig = try SodiumKit.signDetached(
            message: digest, secretKey: identity.member.secretKey)
        return sig.twHex
    }

    /// A new neighborhood's own id.
    public static func makeNeighborhoodId() throws -> Data {
        try SodiumKit.randomBytes(count: 32)
    }

    /// A family's id record for `POST /family/id`: 32 random bytes,
    /// signed once by the family's founder.
    public static func familyIdRecord(
        identity: TinyWebIdentity, createdAt: UInt64
    ) throws -> (familyIdHex: String, signature: String) {
        let id = try SodiumKit.randomBytes(count: 32)
        let digest = try Digests.familyIdDigest(
            householdFounderPubkey: identity.member.publicKey,
            familyId: id,
            createdAt: createdAt)
        return (id.twHex, try sign(digest: digest, identity: identity))
    }

    public static func clanFoundSignatures(
        identity: TinyWebIdentity,
        neighborhoodId: Data,
        familyIdHex: String,
        boxNodeHex: String,
        foundedAt: UInt64
    ) throws -> (found: String, admit: String, accept: String) {
        guard let boxNode = try? TinyWebHex.decode(boxNodeHex), boxNode.count == 32,
              let family = try? TinyWebHex.decode(familyIdHex), family.count == 32 else {
            throw NeighborhoodFoundingError.invalidPubkey
        }
        let founder = identity.member.publicKey
        let foundDigest = try Digests.clanFoundingDigest(
            neighborhoodFounderPubkey: founder,
            neighborhoodId: neighborhoodId,
            foundedAt: foundedAt)
        let admitDigest = try Digests.neighborhoodAdmitDigest(
            neighborhoodFounderPubkey: founder,
            neighborhoodId: neighborhoodId,
            householdFounderPubkey: founder,
            familyId: family,
            admittedAt: foundedAt)
        let acceptDigest = try Digests.neighborhoodAcceptDigest(
            neighborhoodFounderPubkey: founder,
            neighborhoodId: neighborhoodId,
            householdFounderPubkey: founder,
            familyId: family,
            boxNodePubkey: boxNode,
            acceptedAt: foundedAt)
        return (
            try sign(digest: foundDigest, identity: identity),
            try sign(digest: admitDigest, identity: identity),
            try sign(digest: acceptDigest, identity: identity)
        )
    }

    /// The neighborhood founder's admission signature: the same
    /// admit digest and signing path as the founding
    /// self-admission in `clanFoundSignatures`, over another
    /// household's founder.
    public static func admitSignature(
        neighborhoodFounderHex: String,
        neighborhoodIdHex: String,
        householdFounderHex: String,
        familyIdHex: String,
        admittedAt: UInt64,
        signer: TinyWebIdentity
    ) throws -> String {
        guard let nf = try? TinyWebHex.decode(neighborhoodFounderHex), nf.count == 32,
              let id = try? TinyWebHex.decode(neighborhoodIdHex),
              let hf = try? TinyWebHex.decode(householdFounderHex), hf.count == 32,
              let family = try? TinyWebHex.decode(familyIdHex), family.count == 32 else {
            throw NeighborhoodFoundingError.invalidPubkey
        }
        let digest = try Digests.neighborhoodAdmitDigest(
            neighborhoodFounderPubkey: nf,
            neighborhoodId: id,
            householdFounderPubkey: hf,
            familyId: family,
            admittedAt: admittedAt)
        return try sign(digest: digest, identity: signer)
    }

    public static func acceptSignature(
        neighborhoodFounderHex: String,
        neighborhoodIdHex: String,
        householdFounderHex: String,
        familyIdHex: String,
        boxNodeHex: String,
        acceptedAt: UInt64,
        signer: TinyWebIdentity
    ) throws -> String {
        guard let nf = try? TinyWebHex.decode(neighborhoodFounderHex), nf.count == 32,
              let hf = try? TinyWebHex.decode(householdFounderHex), hf.count == 32,
              let family = try? TinyWebHex.decode(familyIdHex), family.count == 32,
              let id = try? TinyWebHex.decode(neighborhoodIdHex),
              let boxNode = try? TinyWebHex.decode(boxNodeHex), boxNode.count == 32 else {
            throw NeighborhoodFoundingError.invalidPubkey
        }
        let digest = try Digests.neighborhoodAcceptDigest(
            neighborhoodFounderPubkey: nf,
            neighborhoodId: id,
            householdFounderPubkey: hf,
            familyId: family,
            boxNodePubkey: boxNode,
            acceptedAt: acceptedAt)
        return try sign(digest: digest, identity: signer)
    }

    public static func declineSignature(
        neighborhoodFounderHex: String,
        householdFounderHex: String,
        inviteId: String,
        declinedAt: UInt64,
        signer: TinyWebIdentity
    ) throws -> String {
        guard let nf = try? TinyWebHex.decode(neighborhoodFounderHex), nf.count == 32,
              let hf = try? TinyWebHex.decode(householdFounderHex), hf.count == 32 else {
            throw NeighborhoodFoundingError.invalidPubkey
        }
        let digest = try Digests.neighborhoodDeclineDigest(
            neighborhoodFounderPubkey: nf,
            householdFounderPubkey: hf,
            inviteId: inviteId,
            declinedAt: declinedAt)
        return try sign(digest: digest, identity: signer)
    }

    public static func removeSignature(
        neighborhoodFounderHex: String,
        neighborhoodIdHex: String,
        householdFounderHex: String,
        removedAt: UInt64,
        signer: TinyWebIdentity
    ) throws -> String {
        guard let nf = try? TinyWebHex.decode(neighborhoodFounderHex), nf.count == 32,
              let id = try? TinyWebHex.decode(neighborhoodIdHex),
              let hf = try? TinyWebHex.decode(householdFounderHex), hf.count == 32 else {
            throw NeighborhoodFoundingError.invalidPubkey
        }
        let digest = try Digests.neighborhoodRemoveDigest(
            neighborhoodFounderPubkey: nf,
            neighborhoodId: id,
            householdFounderPubkey: hf,
            removedAt: removedAt)
        return try sign(digest: digest, identity: signer)
    }

    public static func withdrawSignature(
        neighborhoodFounderHex: String,
        neighborhoodIdHex: String,
        householdFounderHex: String,
        removedAt: UInt64,
        signer: TinyWebIdentity
    ) throws -> String {
        guard let nf = try? TinyWebHex.decode(neighborhoodFounderHex), nf.count == 32,
              let id = try? TinyWebHex.decode(neighborhoodIdHex),
              let hf = try? TinyWebHex.decode(householdFounderHex), hf.count == 32 else {
            throw NeighborhoodFoundingError.invalidPubkey
        }
        let digest = try Digests.neighborhoodWithdrawDigest(
            neighborhoodFounderPubkey: nf,
            neighborhoodId: id,
            householdFounderPubkey: hf,
            removedAt: removedAt)
        return try sign(digest: digest, identity: signer)
    }
}

/// Build `POST /neighborhood/invite` JSON (founding invite record).
public enum NeighborhoodInviteBuilder {
    public struct BuiltInvite {
        public var body: [String: Any]
        public var words: [String]?
        public var link: String?
    }

    public static func build(
        identity: TinyWebIdentity,
        neighborhoodName: String,
        neighborhoodIdHex: String,
        neighborhoodDataset: String,
        foundingBoxURL: String,
        targetBoxURL: String,
        memberFamilies: [NeighborhoodMemberFamily],
        now: UInt64
    ) throws -> BuiltInvite {
        let inviteId = try RemoteInviteCrypto.makeInviteId()
        let inviteHex = inviteId.twHex
        let words = RemoteInviteWords.pickThree()
        guard words.count == 3 else {
            throw RemoteInviteError.sealFailed
        }
        let normalized = RemoteInviteWords.normalize(words: words)
        let wordKey = RemoteInviteCrypto.wordKey(inviteId: inviteId, normalizedWords: normalized)
        let verifier = RemoteInviteCrypto.verifierHash(wordKey: wordKey)
        let expires = now + RemoteInviteCrypto.expirySeconds
        let digest = try RemoteInviteCrypto.founderDigest(
            inviteId: inviteId,
            role: .user,
            sponsorPubkey: identity.member.publicKey,
            kind: .resident,
            householdId: neighborhoodIdHex,
            expiresAt: expires,
            verifierHash: verifier)
        let signature = try NeighborhoodFoundingCrypto.sign(digest: digest, identity: identity)
        let founding = NeighborhoodFoundingURLs.normalizeBoxURL(foundingBoxURL)
        let target = NeighborhoodFoundingURLs.normalizeBoxURL(targetBoxURL)
        // Box URL only: the sealed payload names no invited
        // founder or household. The target box identifies the
        // family when it answers the invite.
        let sealedPayload = FoundingSealedPayload(
            invite_id: inviteHex,
            neighborhood_id: neighborhoodIdHex,
            role: "user",
            membership_kind: "resident",
            sponsor: identity.memberPubkeyHex,
            issuer: identity.memberPubkeyHex,
            expires_at: expires,
            signature: signature,
            neighborhood_name: neighborhoodName,
            neighborhood_dataset: neighborhoodDataset,
            founding_box_url: founding,
            target_box_url: target,
            member_families: memberFamilies)
        let sealed = try RemoteInviteCrypto.sealFounding(payload: sealedPayload, wordKey: wordKey)
        let payload = FoundingInvitePayload(
            invite_id: inviteHex,
            neighborhood_name: neighborhoodName,
            neighborhood_dataset: neighborhoodDataset,
            neighborhood_founder_pubkey: identity.memberPubkeyHex,
            neighborhood_id: neighborhoodIdHex,
            founding_box_url: founding,
            target_box_url: target,
            invited_household_founder_pubkey: sealedPayload.invited_household_founder_pubkey,
            invited_household_name: sealedPayload.invited_household_name,
            member_families: memberFamilies,
            expires_at: expires,
            verifier_hash: verifier.twHex,
            sealed_payload: sealed,
            signature: signature)
        let link = RemoteInviteLinkCodec.buildLink(
            nodeBase: founding, inviteId: inviteHex, sealedPayload: sealed)
        return BuiltInvite(body: payload.body(), words: words, link: link)
    }
}

// MARK: - Founding next build: inline family naming

/// Whether a family has a name. How long one may be is the box's to say.
public enum HouseholdNameRules {
    /// The name without the spaces around it, or nil with nothing typed.
    public static func typed(_ raw: String) -> String? {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }

    /// True when the family still needs a name before founding.
    public static func needsName(currentName: String?) -> Bool {
        guard let currentName else { return true }
        return currentName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

/// What founding must do about the family name, decided before any
/// request is sent. `saveThenFound` is the inline-naming path: the
/// name the founder typed on the founding screen is saved to the box
/// first, and founding only proceeds with the saved name.
public enum FoundingNamePlan: Equatable {
    case foundWithSavedName(String)
    case saveThenFound(String)
    case refuseEmptyFamilyName

    public static func plan(
        currentHouseholdName: String?, inlineFamilyName: String?
    ) -> FoundingNamePlan {
        if !HouseholdNameRules.needsName(currentName: currentHouseholdName) {
            return .foundWithSavedName(
                currentHouseholdName!
                    .trimmingCharacters(in: .whitespacesAndNewlines))
        }
        guard let name = HouseholdNameRules.typed(inlineFamilyName ?? "") else {
            return .refuseEmptyFamilyName
        }
        return .saveThenFound(name)
    }
}

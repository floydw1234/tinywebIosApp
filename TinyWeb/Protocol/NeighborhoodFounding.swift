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

public struct NeighborhoodMemberFamily: Codable, Equatable {
    public var household_founder_pubkey: String
    public var household_name: String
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

public struct NeighborhoodFoundResponse: Codable, Equatable {
    public var clan_config: ClanConfig?
    public var member: NeighborhoodMemberRow?
    public var error: String?
}

public struct NeighborhoodClanResponse: Codable, Equatable {
    public var clan_config: ClanConfig?
    public var members: [NeighborhoodMemberRow]?
}

public struct NeighborhoodMembersResponse: Codable, Equatable {
    public var members: [NeighborhoodMemberRow]
}

public struct NeighborhoodMemberMutationResponse: Codable, Equatable {
    public var status: String?
    public var member: NeighborhoodMemberRow?
    public var error: String?
}

public struct FrontDoorInvite: Codable, Equatable, Identifiable {
    public var invite_id: String
    public var neighborhood_name: String
    public var neighborhood_dataset: String?
    public var neighborhood_founder_pubkey: String
    public var neighborhood_household_id: String?
    public var founding_box_url: String?
    public var target_box_url: String?
    public var invited_household_founder_pubkey: String?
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
        neighborhood_dataset: String? = nil,
        neighborhood_household_id: String? = nil,
        founding_box_url: String? = nil,
        target_box_url: String? = nil,
        invited_household_founder_pubkey: String? = nil,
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
        self.neighborhood_dataset = neighborhood_dataset
        self.neighborhood_household_id = neighborhood_household_id
        self.founding_box_url = founding_box_url
        self.target_box_url = target_box_url
        self.invited_household_founder_pubkey = invited_household_founder_pubkey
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
    public var status: String?
    public var member: NeighborhoodMemberRow?
    public var cleanup: [String: Bool]?
    public var error: String?
}

public struct NeighborhoodInviteIssueResponse: Codable, Equatable {
    public var transport: String?
    public var delivered: Bool?
    public var direction: String?
    public var invite_id: String?
    public var invited_household_founder_pubkey: String?
    public var invited_household_name: String?
    public var error: String?
}

/// Sealed founding-invite payload carried by the shareable link.
/// It carries every founding field the words redeem needs, so the
/// invited founder can rebuild the full server payload from the
/// received link plus the three words. The plain remote-intro
/// fields are kept so the existing unseal preview still reads it.
public struct FoundingSealedPayload: Codable, Equatable {
    public var v: Int
    public var invite_id: String
    public var household_id: String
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
        v: Int = 2, invite_id: String, household_id: String, role: String,
        membership_kind: String, sponsor: String, issuer: String,
        expires_at: UInt64, signature: String,
        neighborhood_name: String, neighborhood_dataset: String,
        founding_box_url: String, target_box_url: String,
        invited_household_founder_pubkey: String? = nil,
        invited_household_name: String? = nil,
        member_families: [NeighborhoodMemberFamily] = []
    ) {
        self.v = v; self.invite_id = invite_id; self.household_id = household_id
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
    public var neighborhood_household_id: String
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
        neighborhood_founder_pubkey: String, neighborhood_household_id: String,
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
        self.neighborhood_household_id = neighborhood_household_id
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
            "neighborhood_household_id": neighborhood_household_id,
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
            neighborhood_household_id: invite.neighborhood_household_id
                ?? invite.neighborhood_founder_pubkey,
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
            neighborhood_household_id: sealed.household_id,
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

/// UI-facing inbox summary (founders only).
public struct FrontDoorInboxViewModel: Equatable {
    public var showsInbox: Bool
    public var incoming: [FrontDoorInvite]
    public var outgoing: [FrontDoorInvite]

    public init(showsInbox: Bool, incoming: [FrontDoorInvite], outgoing: [FrontDoorInvite]) {
        self.showsInbox = showsInbox
        self.incoming = incoming
        self.outgoing = outgoing
    }

    public static func make(isFamilyFounder: Bool, inbox: FrontDoorInboxResponse?) -> Self {
        guard isFamilyFounder, let inbox else {
            return FrontDoorInboxViewModel(showsInbox: false, incoming: [], outgoing: [])
        }
        return FrontDoorInboxViewModel(
            showsInbox: true, incoming: inbox.incoming, outgoing: inbox.outgoing)
    }
}

public enum NeighborhoodFoundingURLs {
    public static let defaultDatasetName = "hood"

    /// `<home-or-api-base>/d/<dataset>` for hood TWREQUEST calls.
    public static func hoodBase(from nodeURLString: String, dataset: String = defaultDatasetName) -> String {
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

    public static func clanFoundSignatures(
        identity: TinyWebIdentity,
        neighborhoodName: String,
        foundingHouseholdName: String,
        foundedAt: UInt64
    ) throws -> (found: String, admit: String, accept: String) {
        let founder = identity.member.publicKey
        let householdId = identity.memberPubkeyHex
        let foundDigest = try Digests.clanFoundingDigest(
            neighborhoodFounderPubkey: founder,
            householdId: householdId,
            neighborhoodName: neighborhoodName,
            foundedAt: foundedAt)
        let admitDigest = try Digests.neighborhoodAdmitDigest(
            neighborhoodFounderPubkey: founder,
            householdFounderPubkey: founder,
            householdName: foundingHouseholdName,
            admittedAt: foundedAt)
        let acceptDigest = try Digests.neighborhoodAcceptDigest(
            neighborhoodFounderPubkey: founder,
            householdFounderPubkey: founder,
            householdName: foundingHouseholdName,
            acceptedAt: foundedAt)
        return (
            try sign(digest: foundDigest, identity: identity),
            try sign(digest: admitDigest, identity: identity),
            try sign(digest: acceptDigest, identity: identity)
        )
    }

    public static func admitSignature(
        neighborhoodFounderHex: String,
        householdFounderHex: String,
        householdName: String,
        admittedAt: UInt64,
        signer: TinyWebIdentity
    ) throws -> String {
        guard let nf = try? TinyWebHex.decode(neighborhoodFounderHex), nf.count == 32,
              let hf = try? TinyWebHex.decode(householdFounderHex), hf.count == 32 else {
            throw NeighborhoodFoundingError.invalidPubkey
        }
        let digest = try Digests.neighborhoodAdmitDigest(
            neighborhoodFounderPubkey: nf,
            householdFounderPubkey: hf,
            householdName: householdName,
            admittedAt: admittedAt)
        return try sign(digest: digest, identity: signer)
    }

    public static func acceptSignature(
        neighborhoodFounderHex: String,
        householdFounderHex: String,
        householdName: String,
        acceptedAt: UInt64,
        signer: TinyWebIdentity
    ) throws -> String {
        guard let nf = try? TinyWebHex.decode(neighborhoodFounderHex), nf.count == 32,
              let hf = try? TinyWebHex.decode(householdFounderHex), hf.count == 32 else {
            throw NeighborhoodFoundingError.invalidPubkey
        }
        let digest = try Digests.neighborhoodAcceptDigest(
            neighborhoodFounderPubkey: nf,
            householdFounderPubkey: hf,
            householdName: householdName,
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
        householdFounderHex: String,
        removedAt: UInt64,
        signer: TinyWebIdentity
    ) throws -> String {
        guard let nf = try? TinyWebHex.decode(neighborhoodFounderHex), nf.count == 32,
              let hf = try? TinyWebHex.decode(householdFounderHex), hf.count == 32 else {
            throw NeighborhoodFoundingError.invalidPubkey
        }
        let digest = try Digests.neighborhoodRemoveDigest(
            neighborhoodFounderPubkey: nf,
            householdFounderPubkey: hf,
            removedAt: removedAt)
        return try sign(digest: digest, identity: signer)
    }

    public static func withdrawSignature(
        neighborhoodFounderHex: String,
        householdFounderHex: String,
        removedAt: UInt64,
        signer: TinyWebIdentity
    ) throws -> String {
        guard let nf = try? TinyWebHex.decode(neighborhoodFounderHex), nf.count == 32,
              let hf = try? TinyWebHex.decode(householdFounderHex), hf.count == 32 else {
            throw NeighborhoodFoundingError.invalidPubkey
        }
        let digest = try Digests.neighborhoodWithdrawDigest(
            neighborhoodFounderPubkey: nf,
            householdFounderPubkey: hf,
            removedAt: removedAt)
        return try sign(digest: digest, identity: signer)
    }
}

public struct NeighborhoodRosterResponse: Codable, Equatable {
    public var household_founder_pubkey: String
    public var member_pubkeys: [String]
    public var updated_at: UInt64
    public var signature: String
    public var error: String?
}

/// Builds the founder-signed roster for `POST /neighborhood/roster`.
/// Mirrors the server derivation (`primary_family_member_pubkeys`):
/// resident members only — helpers never propagate — with the
/// household founder always included. The list is sorted ascending
/// by raw key bytes and deduplicated, exactly as
/// `neighborhood_roster_digest` normalizes it, so wire order equals
/// digest order.
public enum FamilyRosterBuilder {
    public static func memberPubkeys(
        roles: [FamilyMemberRole], founderHex: String
    ) throws -> [Data] {
        let founder = founderHex
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let founderData = try? TinyWebHex.decode(founder),
              founderData.count == 32 else {
            throw NeighborhoodFoundingError.invalidPubkey
        }
        var members: [Data] = [founderData]
        for entry in roles where !entry.isHelper {
            let hex = entry.member
                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard let data = try? TinyWebHex.decode(hex), data.count == 32 else {
                throw NeighborhoodFoundingError.invalidPubkey
            }
            if !members.contains(data) { members.append(data) }
        }
        members.sort { $0.twHex < $1.twHex }
        return members
    }

    /// Sorted, deduplicated resident member pubkeys as hex.
    public static func memberPubkeyHexes(
        roles: [FamilyMemberRole], founderHex: String
    ) throws -> [String] {
        try memberPubkeys(roles: roles, founderHex: founderHex).map { $0.twHex }
    }

    /// The exact roster-push body:
    /// `{household_founder_pubkey, family_roster: {member_pubkeys,
    /// updated_at, signature}}` — the only fields
    /// `parse_family_roster_body` reads. The signature is the
    /// founder member key over `neighborhoodRosterDigest`.
    public static func body(
        identity: TinyWebIdentity,
        roles: [FamilyMemberRole],
        updatedAt: UInt64
    ) throws -> [String: Any] {
        let founderHex = identity.memberPubkeyHex
        let members = try memberPubkeys(roles: roles, founderHex: founderHex)
        let digest = try Digests.neighborhoodRosterDigest(
            householdFounderPubkey: identity.member.publicKey,
            memberPubkeys: members,
            updatedAt: updatedAt)
        let signature = try NeighborhoodFoundingCrypto.sign(
            digest: digest, identity: identity)
        return [
            "household_founder_pubkey": founderHex,
            "family_roster": [
                "member_pubkeys": members.map { $0.twHex },
                "updated_at": updatedAt,
                "signature": signature,
            ] as [String: Any],
        ]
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
        neighborhoodDataset: String,
        foundingBoxURL: String,
        targetBoxURL: String,
        invitedFounderHex: String?,
        invitedHouseholdName: String?,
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
        let householdId = identity.memberPubkeyHex
        let expires = now + RemoteInviteCrypto.expirySeconds
        let digest = try RemoteInviteCrypto.founderDigest(
            inviteId: inviteId,
            role: .user,
            sponsorPubkey: identity.member.publicKey,
            kind: .resident,
            householdId: householdId,
            expiresAt: expires,
            verifierHash: verifier)
        let signature = try NeighborhoodFoundingCrypto.sign(digest: digest, identity: identity)
        let founding = NeighborhoodFoundingURLs.normalizeBoxURL(foundingBoxURL)
        let target = NeighborhoodFoundingURLs.normalizeBoxURL(targetBoxURL)
        let invitedHex = invitedFounderHex?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let invitedName = invitedHouseholdName?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let sealedPayload = FoundingSealedPayload(
            invite_id: inviteHex,
            household_id: householdId,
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
            invited_household_founder_pubkey: (invitedHex?.isEmpty == false) ? invitedHex : nil,
            invited_household_name: (invitedName?.isEmpty == false) ? invitedName : nil,
            member_families: memberFamilies)
        let sealed = try RemoteInviteCrypto.sealFounding(payload: sealedPayload, wordKey: wordKey)
        let payload = FoundingInvitePayload(
            invite_id: inviteHex,
            neighborhood_name: neighborhoodName,
            neighborhood_dataset: neighborhoodDataset,
            neighborhood_founder_pubkey: householdId,
            neighborhood_household_id: householdId,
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

// MARK: - Founding next build: family naming + invite by family name

/// The box's household-name rules, mirrored from the server parser
/// (`POST /household/config`): trimmed, non-empty, at most 80
/// characters.
public enum HouseholdNameRules {
    public static let maxLength = 80

    public enum Problem: Error, Equatable {
        case empty
        case tooLong
    }

    /// The trimmed name, or the reason it cannot be used.
    public static func validated(_ raw: String) -> Result<String, Problem> {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty { return .failure(.empty) }
        if name.count > maxLength { return .failure(.tooLong) }
        return .success(name)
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
    case refuseFamilyNameTooLong

    public static func plan(
        currentHouseholdName: String?, inlineFamilyName: String?
    ) -> FoundingNamePlan {
        if !HouseholdNameRules.needsName(currentName: currentHouseholdName) {
            return .foundWithSavedName(
                currentHouseholdName!
                    .trimmingCharacters(in: .whitespacesAndNewlines))
        }
        switch HouseholdNameRules.validated(inlineFamilyName ?? "") {
        case .success(let name): return .saveThenFound(name)
        case .failure(.empty): return .refuseEmptyFamilyName
        case .failure(.tooLong): return .refuseFamilyNameTooLong
        }
    }
}

/// Invite-by-family-name form: validation plus the proposed
/// name-resolution request fields. UNPROVEN against a live box until
/// the server name-resolution slice lands; the validation and the
/// loud-error behavior below do not depend on it.
public enum InviteByFamilyName {
    public enum Problem: Error, Equatable {
        case empty
        case tooLong
    }

    public static func validated(_ raw: String) -> Result<String, Problem> {
        switch HouseholdNameRules.validated(raw) {
        case .success(let name): return .success(name)
        case .failure(.empty): return .failure(.empty)
        case .failure(.tooLong): return .failure(.tooLong)
        }
    }

    /// Fields merged into the founding invite body for a name invite:
    /// the invited family's name is set, no box address is sent, and
    /// `target_family_name` asks the box to resolve the name within
    /// its configured directory and check the founder key before
    /// delivering. Today's parser ignores the extra field, so this
    /// degrades to the link-and-words invite until the server lands.
    public static func requestFields(familyName: String) -> [String: Any] {
        [
            "invited_household_name": familyName,
            "target_family_name": familyName,
            "target_box_url": "",
        ]
    }

    /// The message shown when the box refuses a name invite. The
    /// box's own words always lead, so an unknown or ambiguous name
    /// fails loudly and is never mistaken for success.
    public static func refusalMessage(boxError: String, familyName: String) -> String {
        "Could not invite \u{201C}\(familyName)\u{201D} by name: \(boxError)"
    }
}
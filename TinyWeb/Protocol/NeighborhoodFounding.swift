import Foundation

/// Neighborhood founding wire types and signing helpers. Digests
/// match `identity.rs` on the Rust server (see founding REPORT).

public enum NeighborhoodFoundingError: Error, Equatable {
    case invalidPubkey
    case missingHouseholdName
    case missingNeighborhoodName
    case missingInviteTarget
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
        status: String? = nil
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
    public var error: String?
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
        invitedFounderHex: String,
        invitedHouseholdName: String,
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
        let digest = try RemoteInviteCrypto.founderDigest(
            inviteId: inviteId,
            role: .user,
            sponsorPubkey: identity.member.publicKey,
            kind: .resident,
            householdId: householdId,
            expiresAt: now + RemoteInviteCrypto.expirySeconds,
            verifierHash: verifier)
        let signature = try NeighborhoodFoundingCrypto.sign(digest: digest, identity: identity)
        let payload = RemoteSealedPayload(
            invite_id: inviteHex,
            household_id: householdId,
            role: "user",
            membership_kind: "resident",
            sponsor: identity.memberPubkeyHex,
            issuer: identity.memberPubkeyHex,
            expires_at: now + RemoteInviteCrypto.expirySeconds,
            signature: signature)
        let sealed = try RemoteInviteCrypto.seal(payload: payload, wordKey: wordKey)
        let founding = NeighborhoodFoundingURLs.normalizeBoxURL(foundingBoxURL)
        let target = NeighborhoodFoundingURLs.normalizeBoxURL(targetBoxURL)
        let membersJSON = try JSONEncoder().encode(memberFamilies)
        let membersObject = try JSONSerialization.jsonObject(with: membersJSON)
        let body: [String: Any] = [
            "invite_id": inviteHex,
            "neighborhood_name": neighborhoodName,
            "neighborhood_dataset": neighborhoodDataset,
            "neighborhood_founder_pubkey": householdId,
            "neighborhood_household_id": householdId,
            "founding_box_url": founding,
            "target_box_url": target,
            "invited_household_founder_pubkey": invitedFounderHex,
            "invited_household_name": invitedHouseholdName,
            "member_families": membersObject,
            "expires_at": now + RemoteInviteCrypto.expirySeconds,
            "verifier_hash": verifier.twHex,
            "sealed_payload": sealed,
            "signature": signature,
        ]
        let linkNode = founding
        let link = RemoteInviteLinkCodec.buildLink(
            nodeBase: linkNode, inviteId: inviteHex, sealedPayload: sealed)
        return BuiltInvite(body: body, words: words, link: link)
    }
}
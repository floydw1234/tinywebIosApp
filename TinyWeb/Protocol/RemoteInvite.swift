import CryptoKit
import Foundation

/// Remote invites (founder create + joiner redeem). The link names
/// the box and the invite, nothing more; the 3 words travel by voice
/// and only the box can check them. See REPORT-rinvite.md.

public enum RemoteInviteKind: String, Codable, Equatable, CaseIterable {
    case resident
    case helper
    public var displayName: String {
        switch self { case .resident: return "Resident"; case .helper: return "Helper" }
    }
}

public enum RemoteInviteError: Error, Equatable {
    case invalidInviteId
    case invalidWordKey
    case invalidSponsor
    case invalidHousehold
    case sealFailed
    case unsealFailed
    case badLink
    case missingPayloadField(String)
}

private final class RemoteInviteBundleAnchor {}

/// The sealed payload JSON (v=2), exactly the wire keys.
public struct RemoteSealedPayload: Codable, Equatable {
    public var v: Int
    public var invite_id: String
    public var household_id: String
    public var role: String
    public var membership_kind: String
    public var sponsor: String
    public var issuer: String
    public var expires_at: UInt64
    public var signature: String

    public init(v: Int = 2, invite_id: String, household_id: String, role: String,
                membership_kind: String, sponsor: String, issuer: String,
                expires_at: UInt64, signature: String) {
        self.v = v; self.invite_id = invite_id; self.household_id = household_id
        self.role = role; self.membership_kind = membership_kind
        self.sponsor = sponsor; self.issuer = issuer
        self.expires_at = expires_at; self.signature = signature
    }
}

/// One parsed invite link: which box, and which invite on it.
public struct RemoteInviteLink: Equatable {
    public var nodeBase: String?
    public var inviteId: String
    public init(nodeBase: String?, inviteId: String) {
        self.nodeBase = nodeBase; self.inviteId = inviteId
    }

    /// The box as a person reads it: "home.tinyweb.win".
    public var boxName: String? {
        guard let nodeBase else { return nil }
        return nodeBase.replacingOccurrences(of: "https://", with: "")
    }
}

public enum RemoteInviteWords {
    /// Embedded list of everyday words (app resource
    /// `remote-words.txt`), the same file on Android.
    public static var wordList: [String] {
        if let cached = cachedList { return cached }
        let loaded = loadWordList()
        cachedList = loaded
        return loaded
    }
    private static var cachedList: [String]?

    static func loadWordList() -> [String] {
        let bundle = Bundle(for: RemoteInviteBundleAnchor.self)
        guard let url = bundle.url(forResource: "remote-words", withExtension: "txt"),
              let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return text.split(whereSeparator: \.isNewline).map {
            $0.trimmingCharacters(in: .whitespaces).lowercased()
        }.filter { !$0.isEmpty }
    }

    /// The words in what someone typed: capitals, commas and extra
    /// spaces don't count.
    public static func split(_ raw: String) -> [String] {
        raw.split(whereSeparator: { !$0.isLetter }).map { $0.lowercased() }
    }

    /// Lowercase, joined with one space.
    public static func normalize(_ raw: String) -> String {
        split(raw).joined(separator: " ")
    }

    public static func normalize(words: [String]) -> String {
        normalize(words.joined(separator: " "))
    }

    /// Three random words from the embedded list.
    public static func pickThree() -> [String] {
        let list = wordList
        guard list.count >= 3 else { return [] }
        var picked: [String] = []
        var seen = Set<Int>()
        while picked.count < 3 {
            let idx = Int.random(in: 0..<list.count)
            if seen.insert(idx).inserted { picked.append(list[idx]) }
        }
        return picked
    }

    /// Deterministic pick for tests.
    public static func pick(from list: [String], indices: [Int]) -> [String] {
        indices.compactMap { list.indices.contains($0) ? list[$0] : nil }
    }
}

public enum RemoteInviteCrypto {
    public static let inviteByteCount = 16
    public static let expirySeconds: UInt64 = 24 * 60 * 60

    public static func makeInviteId() throws -> Data {
        try SodiumKit.randomBytes(count: inviteByteCount)
    }

    public static func isWellFormedInviteId(_ hex: String) -> Bool {
        let t = hex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard t.count == 32, let d = try? TinyWebHex.decode(t) else { return false }
        return d.count == 16
    }

    /// word_key = SHA256("TWREMOTEWORDS1\0" || invite raw || normalized words UTF-8)
    public static func wordKey(inviteId: Data, normalizedWords: String) -> Data {
        Digests.sha256(Digests.concat([
            Data("TWREMOTEWORDS1\0".utf8), inviteId, Data(normalizedWords.utf8),
        ]))
    }

    public static func wordKey(inviteIdHex: String, words: [String]) throws -> Data {
        guard let invite = try? TinyWebHex.decode(inviteIdHex), invite.count == 16 else {
            throw RemoteInviteError.invalidInviteId
        }
        return wordKey(inviteId: invite, normalizedWords: RemoteInviteWords.normalize(words: words))
    }

    /// verifier_hash = SHA256("TWREMOTEVERIFIER\0" || word_key)
    public static func verifierHash(wordKey: Data) -> Data {
        Digests.sha256(Digests.concat([Data("TWREMOTEVERIFIER\0".utf8), wordKey]))
    }

    public static func roleByte(for role: FamilyRole) -> UInt8 {
        // user=0, super_user=1, fledgling=2 (founder maps to 0, never issued)
        switch role {
        case .user, .founder: return 0
        case .superUser: return 1
        case .fledgling: return 2
        }
    }

    public static func kindByte(for kind: RemoteInviteKind) -> UInt8 {
        kind == .resident ? 0 : 1
    }

    /// Founder digest signed with the MEMBER key:
    /// SHA256("TWREMOTEINVITE2\0" || invite raw || role_byte ||
    /// sponsor raw || kind_byte || SHA256(household UTF-8) ||
    /// expires u64 LE || verifier raw)
    public static func founderDigest(
        inviteId: Data, role: FamilyRole, sponsorPubkey: Data,
        kind: RemoteInviteKind, householdId: String,
        expiresAt: UInt64, verifierHash: Data
    ) throws -> Data {
        guard inviteId.count == 16 else { throw RemoteInviteError.invalidInviteId }
        guard sponsorPubkey.count == 32 else { throw RemoteInviteError.invalidSponsor }
        guard verifierHash.count == 32 else { throw RemoteInviteError.invalidWordKey }
        guard !householdId.isEmpty else { throw RemoteInviteError.invalidHousehold }
        return Digests.sha256(Digests.concat([
            Data("TWREMOTEINVITE2\0".utf8),
            inviteId,
            Data([roleByte(for: role)]),
            sponsorPubkey,
            Data([kindByte(for: kind)]),
            Digests.sha256(Data(householdId.utf8)),
            Digests.u64le(expiresAt),
            verifierHash,
        ]))
    }

    // MARK: AES-GCM seal (wire: IV(12) || ct || tag(16), base64url no padding)

    public static func seal(payload: RemoteSealedPayload, wordKey: Data, iv: Data? = nil) throws -> String {
        guard wordKey.count == 32 else { throw RemoteInviteError.invalidWordKey }
        let nonceData: Data
        if let iv {
            guard iv.count == 12 else { throw RemoteInviteError.sealFailed }
            nonceData = iv
        } else {
            nonceData = try SodiumKit.randomBytes(count: 12)
        }
        let json = try JSONEncoder().encode(payload)
        let nonce = try AES.GCM.Nonce(data: nonceData)
        let sealed = try AES.GCM.seal(json, using: SymmetricKey(data: wordKey), nonce: nonce)
        var wire = Data()
        wire.append(nonceData)
        wire.append(sealed.ciphertext)
        wire.append(sealed.tag)
        return base64URLEncode(wire)
    }

    public static func unseal(sealedPayload: String, wordKey: Data) throws -> RemoteSealedPayload {
        guard wordKey.count == 32 else { throw RemoteInviteError.invalidWordKey }
        guard let wire = base64URLDecode(sealedPayload), wire.count > 12 + 16 else {
            throw RemoteInviteError.unsealFailed
        }
        let nonceData = wire.prefix(12)
        let tag = wire.suffix(16)
        let ciphertext = wire.dropFirst(12).dropLast(16)
        do {
            let box = try AES.GCM.SealedBox(
                nonce: AES.GCM.Nonce(data: nonceData),
                ciphertext: ciphertext, tag: tag)
            let json = try AES.GCM.open(box, using: SymmetricKey(data: wordKey))
            return try JSONDecoder().decode(RemoteSealedPayload.self, from: json)
        } catch let error as RemoteInviteError {
            throw error
        } catch {
            throw RemoteInviteError.unsealFailed
        }
    }

    public static func base64URLEncode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    public static func base64URLDecode(_ string: String) -> Data? {
        var s = string.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while s.count % 4 != 0 { s.append("=") }
        return Data(base64Encoded: s)
    }
}

public enum RemoteInviteLinkCodec {
    /// `https://<box>/join#<invite_id>`. Never the sealed payload:
    /// whoever holds that can try every set of words without the box.
    public static func buildLink(nodeBase: String, inviteId: String) -> String {
        "\(trimmed(nodeBase))/join#\(inviteId)"
    }

    /// Reads a link in any of its forms, pasted or tapped. Throws
    /// `badLink` for anything else.
    /// - `https://<box>/join#<invite_id>`
    /// - `tinyweb://join?box=<https address>&invite=<invite_id>`, from
    ///   the "Open in Tinyweb" button on the box's own page
    /// - `<box>#/remote/<invite_id>/<sealed>`, from older apps; the
    ///   sealed part is not used
    public static func parse(_ raw: String) throws -> RemoteInviteLink {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.lowercased().hasPrefix("tinyweb:") { return try parseAppLink(text) }
        guard let hash = text.firstIndex(of: "#") else { throw RemoteInviteError.badLink }
        // A link that passed through another app may have gained a query.
        let base = trimmed(String(text[..<hash].prefix { $0 != "?" }))
        let route = String(text[text.index(after: hash)...])
        if route.hasPrefix("/remote/") {
            let parts = route.dropFirst("/remote/".count).split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count >= 2, !parts[1].isEmpty else { throw RemoteInviteError.badLink }
            return RemoteInviteLink(
                nodeBase: base.isEmpty ? nil : base, inviteId: try inviteId(String(parts[0])))
        }
        guard base.hasSuffix("/join") else { throw RemoteInviteError.badLink }
        return RemoteInviteLink(
            nodeBase: try box(String(base.dropLast("/join".count))), inviteId: try inviteId(route))
    }

    private static func parseAppLink(_ text: String) throws -> RemoteInviteLink {
        guard let parts = URLComponents(string: text), parts.host?.lowercased() == "join",
              let address = parts.queryItems?.first(where: { $0.name == "box" })?.value,
              let invite = parts.queryItems?.first(where: { $0.name == "invite" })?.value
        else { throw RemoteInviteError.badLink }
        return RemoteInviteLink(nodeBase: try box(address), inviteId: try inviteId(invite))
    }

    /// A box's address and nothing else: https, and no name before an
    /// "@" that would read as a different box.
    private static func box(_ raw: String) throws -> String {
        let address = trimmed(raw)
        guard let parts = URLComponents(string: address), parts.scheme?.lowercased() == "https",
              parts.host?.isEmpty == false, parts.user == nil, parts.password == nil,
              parts.query == nil, parts.fragment == nil else { throw RemoteInviteError.badLink }
        return address
    }

    private static func inviteId(_ raw: String) throws -> String {
        let id = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard RemoteInviteCrypto.isWellFormedInviteId(id) else { throw RemoteInviteError.badLink }
        return id
    }

    private static func trimmed(_ raw: String) -> String {
        var base = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while base.hasSuffix("/") { base.removeLast() }
        return base
    }
}

// MARK: - Wire shapes for the box endpoints

public struct RemoteAddState: Codable, Equatable, CarriesCapabilities {
    public var enabled: Bool
    public var capabilities: Capabilities?
    public init(enabled: Bool, capabilities: Capabilities? = nil) {
        self.enabled = enabled
        self.capabilities = capabilities
    }
    private enum CodingKeys: String, CodingKey {
        case enabled, remote_add_enabled, remoteAddEnabled, remote_add, capabilities
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let v = try c.decodeIfPresent(Bool.self, forKey: .enabled) { enabled = v }
        else if let v = try c.decodeIfPresent(Bool.self, forKey: .remote_add_enabled) { enabled = v }
        else if let v = try c.decodeIfPresent(Bool.self, forKey: .remoteAddEnabled) { enabled = v }
        else if let v = try c.decodeIfPresent(Bool.self, forKey: .remote_add) { enabled = v }
        else { enabled = false }
        capabilities = try c.decodeIfPresent(Capabilities.self, forKey: .capabilities)
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(enabled, forKey: .enabled)
        try c.encodeIfPresent(capabilities, forKey: .capabilities)
    }
}

public struct RemoteInviteIssueBody: Encodable, Equatable {
    public var invite_id: String
    public var role: String
    public var membership_kind: String
    public var fledgling_sponsor_member_pubkey: String?
    public var expires_at: UInt64
    public var signature: String
    public var household_id: String
    public var verifier_hash: String
    public var sealed_payload: String
    public init(invite_id: String, role: String, membership_kind: String,
                fledgling_sponsor_member_pubkey: String? = nil, expires_at: UInt64,
                signature: String, household_id: String, verifier_hash: String,
                sealed_payload: String) {
        self.invite_id = invite_id; self.role = role
        self.membership_kind = membership_kind
        self.fledgling_sponsor_member_pubkey = fledgling_sponsor_member_pubkey
        self.expires_at = expires_at; self.signature = signature
        self.household_id = household_id; self.verifier_hash = verifier_hash
        self.sealed_payload = sealed_payload
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(invite_id, forKey: .invite_id)
        try c.encode(role, forKey: .role)
        try c.encode(membership_kind, forKey: .membership_kind)
        try c.encodeIfPresent(fledgling_sponsor_member_pubkey, forKey: .fledgling_sponsor_member_pubkey)
        try c.encode(expires_at, forKey: .expires_at)
        try c.encode(signature, forKey: .signature)
        try c.encode(household_id, forKey: .household_id)
        try c.encode(verifier_hash, forKey: .verifier_hash)
        try c.encode(sealed_payload, forKey: .sealed_payload)
    }
    private enum CodingKeys: String, CodingKey {
        case invite_id, role, membership_kind, fledgling_sponsor_member_pubkey
        case expires_at, signature, household_id, verifier_hash, sealed_payload
    }
}

public struct RemoteInviteStatus: Codable, Equatable {
    public var invite_id: String?
    public var role: String?
    public var membership_kind: String?
    public var sponsor: String?
    public var issuer: String?
    public var household_id: String?
    public var expires_at: UInt64?
    public var failed_attempts: Int
    public var failed_attempts_max: Int
    public var sealed_payload: String?
    public var remote_added: Bool?
    public var remote_added_at: UInt64?

    public init(invite_id: String? = nil, role: String? = nil, membership_kind: String? = nil,
                sponsor: String? = nil, issuer: String? = nil, household_id: String? = nil,
                expires_at: UInt64? = nil, failed_attempts: Int = 0,
                failed_attempts_max: Int = 5, sealed_payload: String? = nil,
                remote_added: Bool? = nil, remote_added_at: UInt64? = nil) {
        self.invite_id = invite_id; self.role = role; self.membership_kind = membership_kind
        self.sponsor = sponsor; self.issuer = issuer; self.household_id = household_id
        self.expires_at = expires_at; self.failed_attempts = failed_attempts
        self.failed_attempts_max = failed_attempts_max; self.sealed_payload = sealed_payload
        self.remote_added = remote_added; self.remote_added_at = remote_added_at
    }

    private enum CodingKeys: String, CodingKey {
        case invite_id, role, membership_kind, sponsor, issuer, household_id
        case expires_at, failed_attempts, failed_attempts_max, sealed_payload
        case remote_added, remote_added_at
        case invite, outstanding, remote_invite
    }

    public init(from decoder: Decoder) throws {
        // Wrapper forms: {invite:{...}} / {outstanding:{...}}
        if let c = try? decoder.container(keyedBy: CodingKeys.self) {
            if let inner = try? c.decode(RemoteInviteStatus.self, forKey: .invite) { self = inner; return }
            if let inner = try? c.decode(RemoteInviteStatus.self, forKey: .outstanding) { self = inner; return }
            if let inner = try? c.decode(RemoteInviteStatus.self, forKey: .remote_invite) { self = inner; return }
        }
        let c = try decoder.container(keyedBy: CodingKeys.self)
        invite_id = try c.decodeIfPresent(String.self, forKey: .invite_id)
        role = try c.decodeIfPresent(String.self, forKey: .role)
        membership_kind = try c.decodeIfPresent(String.self, forKey: .membership_kind)
        sponsor = try c.decodeIfPresent(String.self, forKey: .sponsor)
        issuer = try c.decodeIfPresent(String.self, forKey: .issuer)
        household_id = try c.decodeIfPresent(String.self, forKey: .household_id)
        expires_at = try c.decodeIfPresent(UInt64.self, forKey: .expires_at)
        failed_attempts = try c.decodeIfPresent(Int.self, forKey: .failed_attempts) ?? 0
        failed_attempts_max = try c.decodeIfPresent(Int.self, forKey: .failed_attempts_max) ?? 5
        sealed_payload = try c.decodeIfPresent(String.self, forKey: .sealed_payload)
        remote_added = try c.decodeIfPresent(Bool.self, forKey: .remote_added)
        remote_added_at = try c.decodeIfPresent(UInt64.self, forKey: .remote_added_at)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(invite_id, forKey: .invite_id)
        try c.encodeIfPresent(role, forKey: .role)
        try c.encodeIfPresent(membership_kind, forKey: .membership_kind)
        try c.encodeIfPresent(sponsor, forKey: .sponsor)
        try c.encodeIfPresent(issuer, forKey: .issuer)
        try c.encodeIfPresent(household_id, forKey: .household_id)
        try c.encodeIfPresent(expires_at, forKey: .expires_at)
        try c.encode(failed_attempts, forKey: .failed_attempts)
        try c.encode(failed_attempts_max, forKey: .failed_attempts_max)
        try c.encodeIfPresent(sealed_payload, forKey: .sealed_payload)
        try c.encodeIfPresent(remote_added, forKey: .remote_added)
        try c.encodeIfPresent(remote_added_at, forKey: .remote_added_at)
    }

    public var hasInvite: Bool { invite_id?.isEmpty == false }
}

public struct RemoteRedeemResult: Codable, Equatable {
    public var status: String?
    public var role: String?
    public var membership_kind: String?
    public var sponsor: String?
    public var household_id: String?
    public var member_pubkey: String?
    /// Remote-added fields the box sends on a redeem, kept so
    /// they are not dropped in decoding.
    public var remote_added: Bool?
    public var remote_added_at: UInt64?
    /// As in `EnrollStatusResult`.
    public var parents_read_chats: Bool?
    public init(status: String? = nil, role: String? = nil, membership_kind: String? = nil,
                sponsor: String? = nil, household_id: String? = nil, member_pubkey: String? = nil,
                remote_added: Bool? = nil, remote_added_at: UInt64? = nil,
                parents_read_chats: Bool? = nil) {
        self.status = status; self.role = role; self.membership_kind = membership_kind
        self.sponsor = sponsor; self.household_id = household_id; self.member_pubkey = member_pubkey
        self.remote_added = remote_added; self.remote_added_at = remote_added_at
        self.parents_read_chats = parents_read_chats
    }

    /// True when this redeem created a helper membership.
    public var isHelperMembership: Bool {
        membership_kind?.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() == "helper"
    }
}

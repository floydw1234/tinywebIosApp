import Combine
import Foundation

/// What remote invites need from the family they belong to.
@MainActor
protocol RemoteInvitesHost: FeatureHost {
    var configuration: TinyWebClientConfiguration { get }
}

extension AppModel: RemoteInvitesHost {}

/// Inviting someone who is not here: a link and three words.
@MainActor
public final class RemoteInvitesModel: ObservableObject, FeatureModel {
    weak var host: (any RemoteInvitesHost)?
    var featureHost: (any FeatureHost)? { host }

    @Published public private(set) var remoteAddCan = Capabilities.nothing
    @Published public private(set) var remoteAddEnabled: Bool?
    @Published public private(set) var remoteInviteStatus: RemoteInviteStatus?
    /// The 3 words for a just-created invite. Cleared when the
    /// founder leaves the create screen or hides them; never stored.
    @Published public var remoteInviteWords: [String]?
    @Published public private(set) var remoteInviteLink: String?
    @Published public private(set) var remoteInviteError: String?
    @Published public private(set) var isRemoteInviteBusy: Bool = false

    /// What the box just said, read again on the side.
    func take(_ read: RemoteAddState) {
        remoteAddEnabled = read.enabled
        remoteAddCan = read.can
    }

    /// Box refusal text verbatim when it is a node error, else plain words.
    static func remoteBoxMessage(for error: Error) -> String {
        if let clientError = error as? TinyWebClientError {
            if case .node(_, let message) = clientError {
                let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
            if let status = clientError.status, status == 409 {
                return FriendlyError.message(for: error)
            }
        }
        return FriendlyError.message(for: error)
    }

    /// Why a link and its words were refused, in plain words, for the
    /// person joining.
    static func joinRefusal(for error: Error) -> String {
        let said = remoteBoxMessage(for: error)
        let text = said.lowercased()
        let askForNew = "Ask the person who invited you for a new one."
        // The box burns an invite on the fifth wrong try, and that
        // refusal also begins "Wrong invite words".
        if text.contains("burned") {
            return "The words were wrong too many times, so this invite no longer works. \(askForNew)"
        }
        if text.contains("wrong invite words") {
            return "Those aren't the right words. Check them with the person who invited you."
                + (triesLeft(in: text).map { " You can try \($0) more \($0 == 1 ? "time" : "times")." } ?? "")
        }
        if text.contains("already used") { return "This invite has already been used. \(askForNew)" }
        if text.contains("cancelled") { return "This invite was cancelled. \(askForNew)" }
        if text.contains("expired") { return "This invite has expired. \(askForNew)" }
        if text.contains("unknown remote invite") {
            return "The family box doesn't know this invite. \(askForNew)"
        }
        if text.contains("remote add is disabled") {
            return "This family has turned off joining by link. Ask the person who invited you to turn it on."
        }
        return said
    }

    /// From "(failed attempt 2 of 5)".
    private static func triesLeft(in text: String) -> Int? {
        guard let match = text.firstMatch(of: /failed attempt (\d+) of (\d+)/),
              let used = Int(match.1), let most = Int(match.2), most > used else { return nil }
        return most - used
    }

    public func loadRemoteInviteState() async {
        guard let client = signedClient else { return }
        isRemoteInviteBusy = true; defer { isRemoteInviteBusy = false }
        remoteInviteError = nil
        do {
            let remoteAdd = try await client.getRemoteAdd()
            remoteAddEnabled = remoteAdd.enabled
            remoteAddCan = remoteAdd.can
        } catch { remoteInviteError = Self.remoteBoxMessage(for: error); return }
        if remoteAddCan.may(.invite) { await refreshRemoteInviteStatus() }
    }

    public func refreshRemoteInviteStatus() async {
        guard let client = signedClient else { return }
        do {
            let status = try await client.getRemoteInviteStatus()
            remoteInviteStatus = status.hasInvite ? status : nil
            if let inviteId = remoteInviteStatus?.invite_id,
               let nodeBase = host?.configuration.baseURL?.absoluteString {
                remoteInviteLink = RemoteInviteLinkCodec.buildLink(
                    nodeBase: nodeBase, inviteId: inviteId)
            }
        } catch let error as TinyWebClientError where error.status == 404 {
            remoteInviteStatus = nil
        } catch {
            // A status refresh failure keeps the last known card.
            if remoteInviteStatus == nil {
                remoteInviteError = Self.remoteBoxMessage(for: error)
            }
        }
    }

    public func setRemoteAdd(enabled: Bool) async {
        isRemoteInviteBusy = true; defer { isRemoteInviteBusy = false }
        remoteInviteError = nil
        await request(failing: { remoteInviteError = Self.remoteBoxMessage(for: $0) }) { client in
            try await client.setRemoteAdd(enabled: enabled)
            remoteAddEnabled = enabled
        }
    }

    /// The box's own name for this household, which an invite must
    /// carry. The id this phone files the family under is a different
    /// one. A box too old to say gets nil.
    private func householdId(from client: TinyWebClient) async throws -> String? {
        do { return try await client.getRemoteInviteStatus().household_id }
        catch let error as TinyWebClientError where error.status == 404 { return nil }
    }

    public func createRemoteInvite(
        role: FamilyRole, kind: RemoteInviteKind, sponsorHex: String?
    ) async {
        if role == .fledgling, (sponsorHex ?? "").isEmpty {
            remoteInviteError = "Pick a sponsor for the fledgling first."
            return
        }
        isRemoteInviteBusy = true; defer { isRemoteInviteBusy = false }
        remoteInviteError = nil
        var alreadyOpen = false
        await request(failing: { error in
            remoteInviteError = Self.remoteBoxMessage(for: error)
            alreadyOpen = (error as? TinyWebClientError)?.status == 409
        }) { client in
            guard let me = myPubkeyHex else { throw TinyWebClientError.missingIdentity }
            let identity = try activeIdentity()
            let inviteId = try RemoteInviteCrypto.makeInviteId()
            let inviteIdHex = inviteId.twHex
            let words = RemoteInviteWords.pickThree()
            guard words.count == 3 else {
                remoteInviteError = "The word list is missing. Reinstall the app and try again."
                return
            }
            let normalized = RemoteInviteWords.normalize(words: words)
            let wordKey = RemoteInviteCrypto.wordKey(inviteId: inviteId, normalizedWords: normalized)
            let verifier = RemoteInviteCrypto.verifierHash(wordKey: wordKey)
            let householdId = try await householdId(from: client) ?? me
            let sponsor = role == .fledgling ? (sponsorHex ?? "") : me
            guard let sponsorData = try? TinyWebHex.decode(sponsor), sponsorData.count == 32 else {
                remoteInviteError = "The sponsor is not valid. Pick a sponsor from the list."
                return
            }
            let expiresAt = UInt64(Date().timeIntervalSince1970) + RemoteInviteCrypto.expirySeconds
            let digest = try RemoteInviteCrypto.founderDigest(
                inviteId: inviteId, role: role, sponsorPubkey: sponsorData,
                kind: kind, householdId: householdId,
                expiresAt: expiresAt, verifierHash: verifier)
            let signature = try SodiumKit.signDetached(
                message: digest, secretKey: identity.member.secretKey)
            let payload = RemoteSealedPayload(
                invite_id: inviteIdHex, household_id: householdId,
                role: role.rawValue, membership_kind: kind.rawValue,
                sponsor: sponsor, issuer: me,
                expires_at: expiresAt, signature: signature.twHex)
            let sealed = try RemoteInviteCrypto.seal(payload: payload, wordKey: wordKey)
            let body = RemoteInviteIssueBody(
                invite_id: inviteIdHex, role: role.rawValue,
                membership_kind: kind.rawValue,
                fledgling_sponsor_member_pubkey: role == .fledgling ? sponsor : nil,
                expires_at: expiresAt, signature: signature.twHex,
                household_id: householdId, verifier_hash: verifier.twHex,
                sealed_payload: sealed)
            try await client.issueRemoteInvite(body)
            remoteInviteWords = words
            if let nodeBase = host?.configuration.baseURL?.absoluteString {
                remoteInviteLink = RemoteInviteLinkCodec.buildLink(
                    nodeBase: nodeBase, inviteId: inviteIdHex)
            }
            remoteInviteStatus = RemoteInviteStatus(
                invite_id: inviteIdHex, role: role.rawValue,
                membership_kind: kind.rawValue, sponsor: sponsor, issuer: me,
                household_id: householdId, expires_at: expiresAt,
                failed_attempts: 0, failed_attempts_max: 5,
                sealed_payload: sealed)
        }
        if alreadyOpen { await refreshRemoteInviteStatus() }
    }

    public func cancelRemoteInvite() async {
        guard let inviteId = remoteInviteStatus?.invite_id else {
            remoteInviteError = "There is no open invite to cancel."
            return
        }
        isRemoteInviteBusy = true; defer { isRemoteInviteBusy = false }
        remoteInviteError = nil
        await request(failing: { remoteInviteError = Self.remoteBoxMessage(for: $0) }) { client in
            try await client.cancelRemoteInvite(inviteId: inviteId)
            remoteInviteStatus = nil
            remoteInviteLink = nil
            remoteInviteWords = nil
        }
    }

    public func hideRemoteInviteWords() { remoteInviteWords = nil }
}

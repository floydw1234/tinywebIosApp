import XCTest
@testable import TinyWeb

/// Letting someone in, and joining with a link and three words: what
/// they send to the box and show, whichever class holds the code.
final class JoiningModelTests: XCTestCase {
    private let words = ["apple", "river", "stone"]
    private let inviteId = "000102030405060708090a0b0c0d0e0f"

    private func sent(_ box: PretendBox, _ what: String) throws -> [[String: Any]] {
        try box.sent.filter { $0.what == what }.map {
            try XCTUnwrap(JSONSerialization.jsonObject(with: $0.body) as? [String: Any])
        }
    }

    // MARK: Letting someone in

    private func waiting(_ code: String, _ name: String, invite: String) -> String {
        #"""
        {"status":"pending","code":"\#(code)","invite_id":"\#(invite)",
        "display_name":"\#(name)","device_label":"Kid iPhone",
        "member_pubkey":"\#(String(repeating: "a", count: 64))",
        "device_pubkey":"\#(String(repeating: "b", count: 64))",
        "cert_hash":"\#(String(repeating: "c", count: 64))","expires_at":4102444800}
        """#
    }

    /// A parent showing an invite, with Alex waiting on it and nearby.
    @MainActor
    private func parent(_ box: PretendBox) async throws -> (model: AppModel, alex: NearbyJoiner) {
        let model = try await box.phone(exchange: { _, _, _ in
            PresenceExchangeResult(joinerName: "Alex", signature: Data(repeating: 0xCD, count: 64))
        }).model
        model.startParentInvite()
        model.stopParentInvite()
        let invite = try XCTUnwrap(model.parentInviteId)
        box.answer("/enroll/pending", #"""
        {"pending":[\#(waiting("c1", "Alex", invite: invite)),\#(waiting("c2", "Sam", invite: invite))],
        "capabilities":{"can_approve":true}}
        """#)
        await model.refreshParentInvitePending()
        box.reply(to: "POST /enroll/presence-challenge", 200, #"""
        {"nonce":"\#(String(repeating: "ab", count: 32))","expires_at":4102444800}
        """#)
        let alex = try XCTUnwrap(model.knownPendingJoiners.first)
        return (model, NearbyJoiner(
            pending: alex, peripheralId: UUID(), displayName: "Alex", rssi: -50))
    }

    @MainActor
    func testTheWaitingListIsWhatTheBoxLastSaid() async throws {
        let box = PretendBox()
        let (model, _) = try await parent(box)
        XCTAssertEqual(model.knownPendingJoiners.map(\.displayName), ["Alex", "Sam"])
        XCTAssertEqual(model.pendingJoiner?.displayName, "Alex")
        XCTAssertTrue(model.approvalsCan.may(.approve))

        box.broken = ["/enroll/pending"]
        await model.refreshParentInvitePending()
        XCTAssertEqual(model.knownPendingJoiners.count, 2, "a failed look changes nothing")
        XCTAssertNil(model.errorMessage)
        XCTAssertFalse(model.isCheckingJoin)

        box.broken = []
        box.answer("/enroll/pending", #"{"pending":[]}"#)
        await model.refreshParentInvitePending()
        XCTAssertTrue(model.knownPendingJoiners.isEmpty)
        XCTAssertNil(model.pendingJoiner)
        XCTAssertFalse(model.approvalsCan.may(.approve))
    }

    @MainActor
    func testLettingSomeoneInKeepsTheInviteAndTheOthers() async throws {
        let box = PretendBox()
        let (model, alex) = try await parent(box)
        let invite = model.parentInviteId
        box.reply(to: "POST /enroll/approve", 200, #"""
        {"status":"approved","member_pubkey":"\#(alex.pending.memberPubkey)",
        "device_pubkey":"\#(alex.pending.devicePubkey)","approver":"me"}
        """#)
        await model.approveNearbyJoin(alex, role: .superUser)
        XCTAssertNil(model.joinApprovalError(for: alex))
        let body = try XCTUnwrap(sent(box, "POST /enroll/approve").first)
        XCTAssertEqual(body["code"] as? String, "c1")
        XCTAssertEqual(body["role"] as? String, "super_user")
        XCTAssertEqual(body["presence_nonce"] as? String, String(repeating: "ab", count: 32))
        XCTAssertEqual(model.knownPendingJoiners.map(\.displayName), ["Sam"])
        XCTAssertNil(model.pendingJoiner)
        XCTAssertEqual(model.joinApprovalStatus, "Alex can now open the app on their Kid iPhone.")
        XCTAssertEqual(model.parentInviteId, invite)
        XCTAssertFalse(model.isPresenceApproving)
        XCTAssertNil(model.approvingJoinerCode)
    }

    @MainActor
    func testAStaleCheckIsTriedOnceMoreThenSaidOnThatRow() async throws {
        let box = PretendBox()
        let (model, alex) = try await parent(box)
        box.reply(to: "POST /enroll/approve", 409, #"{"error":"Presence challenge expired"}"#)
        await model.approveNearbyJoin(alex)
        XCTAssertEqual(try sent(box, "POST /enroll/presence-challenge").count, 2)
        XCTAssertEqual(try sent(box, "POST /enroll/approve").count, 2)
        XCTAssertEqual(model.joinApprovalError(for: alex), PresenceFailure.tooLongMessage)
        XCTAssertEqual(model.knownPendingJoiners.count, 2)

        // Any other refusal is said at once, not tried again.
        box.reply(to: "POST /enroll/approve", 403, #"{"error":"Invalid presence signature"}"#)
        await model.approveNearbyJoin(alex)
        XCTAssertEqual(try sent(box, "POST /enroll/approve").count, 3)
        XCTAssertEqual(model.joinApprovalError(for: alex), PresenceFailure.notTogetherMessage)
        XCTAssertNil(model.errorMessage)
        XCTAssertFalse(model.isPresenceApproving)
    }

    // MARK: Joining with a link and three words

    private func link() throws -> String {
        let key = try RemoteInviteCrypto.wordKey(inviteIdHex: inviteId, words: words)
        let hex = String(repeating: "ab", count: 32)
        let sealed = try RemoteInviteCrypto.seal(
            payload: RemoteSealedPayload(
                invite_id: inviteId, household_id: hex, role: "user",
                membership_kind: "helper", sponsor: hex, issuer: hex,
                expires_at: 4_102_444_800, signature: hex + hex),
            wordKey: key)
        return RemoteInviteLinkCodec.buildLink(
            nodeBase: "https://other.test/api", inviteId: inviteId, sealedPayload: sealed)
    }

    @MainActor
    func testALinkIsReadBeforeAnythingIsSent() async throws {
        let box = PretendBox()
        let model = try await box.phone().model
        model.handleRemoteInviteText("hello")
        XCTAssertNil(model.remoteJoinLink)
        XCTAssertEqual(
            model.remoteJoinError,
            "That link is not a complete invite link. Paste the whole link and try again.")

        model.handleRemoteInviteURL(try XCTUnwrap(URL(string: link())))
        XCTAssertNil(model.remoteJoinError)
        XCTAssertEqual(model.remoteJoinLink?.inviteId, inviteId)

        model.previewRemoteJoin(words: ["not", "those", "words"])
        XCTAssertTrue(model.remoteJoinPreviewFailed)
        XCTAssertNil(model.remoteJoinPreview)
        model.previewRemoteJoin(words: words)
        XCTAssertFalse(model.remoteJoinPreviewFailed)
        XCTAssertEqual(model.remoteJoinPreview?.membership_kind, "helper")

        await model.submitRemoteRedeem(words: words, displayName: "  ")
        XCTAssertEqual(model.remoteJoinError, "Enter your name.")
        await model.submitRemoteRedeem(words: ["apple", " ", "stone"], displayName: "Pat")
        XCTAssertEqual(model.remoteJoinError, "Enter all three words.")
        XCTAssertTrue(box.sent.isEmpty)

        model.clearRemoteJoin()
        XCTAssertNil(model.remoteJoinLink)
        XCTAssertNil(model.remoteJoinPreview)
        XCTAssertNil(model.remoteJoinError)
    }

    @MainActor
    func testARefusedLinkAddsNoFamilyAndSaysWhatTheBoxSaid() async throws {
        let box = PretendBox()
        let model = try await box.phone().model
        box.reply(to: "POST /enroll/remote-redeem", 403, #"{"error":"This invite has expired"}"#)
        model.handleRemoteInviteText(try link())
        await model.submitRemoteRedeem(words: words, displayName: "Pat")
        XCTAssertEqual(model.remoteJoinError, "This invite has expired")
        XCTAssertNotNil(model.remoteJoinLink, "the link stays for another try")
        XCTAssertEqual(model.families.count, 1)
    }

    @MainActor
    func testARedeemedLinkAddsTheFamilyAndOpensIt() async throws {
        let box = PretendBox()
        let model = try await box.phone().model
        let phone = PhoneModel(first: model)
        let first = model.activeFamilyId
        box.reply(
            to: "POST /enroll/remote-redeem", 200,
            #"{"status":"approved","role":"user","membership_kind":"helper"}"#)
        model.handleRemoteInviteText(try link())
        model.displayNameDraft = "Pat"
        await model.submitRemoteRedeem(words: words, displayName: " Pat ")
        XCTAssertNil(model.remoteJoinError)
        let body = try XCTUnwrap(sent(box, "POST /enroll/remote-redeem").first)
        XCTAssertEqual(body["invite_id"] as? String, inviteId)
        XCTAssertEqual(body["display_name"] as? String, "Pat")
        XCTAssertEqual(
            body["word_key"] as? String,
            try RemoteInviteCrypto.wordKey(inviteIdHex: inviteId, words: words).twHex)

        XCTAssertEqual(phone.familyStore.families.count, 2)
        XCTAssertNotEqual(phone.model.activeFamilyId, first)
        XCTAssertEqual(phone.model.activeFamily?.nodeURLString, "https://other.test/api")
        XCTAssertEqual(phone.model.activeFamily?.myMembershipKind, "helper")
        XCTAssertTrue(phone.model.isEnrolled)
        XCTAssertEqual(
            phone.model.activeFamily?.meta.memberPubkey, body["member_pubkey"] as? String)
        XCTAssertNil(model.remoteJoinLink)
        XCTAssertEqual(model.displayNameDraft, "")
    }
}

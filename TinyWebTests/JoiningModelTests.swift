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
        model.lettingIn.startParentInvite()
        model.lettingIn.stopParentInvite()
        let invite = try XCTUnwrap(model.lettingIn.parentInviteId)
        box.answer("/enroll/pending", #"""
        {"pending":[\#(waiting("c1", "Alex", invite: invite)),\#(waiting("c2", "Sam", invite: invite))],
        "capabilities":{"can_approve":true}}
        """#)
        await model.lettingIn.refreshParentInvitePending()
        box.reply(to: "POST /enroll/presence-challenge", 200, #"""
        {"nonce":"\#(String(repeating: "ab", count: 32))","expires_at":4102444800}
        """#)
        let alex = try XCTUnwrap(model.lettingIn.knownPendingJoiners.first)
        return (model, NearbyJoiner(
            pending: alex, peripheralId: UUID(), displayName: "Alex", rssi: -50))
    }

    @MainActor
    func testTheWaitingListIsWhatTheBoxLastSaid() async throws {
        let box = PretendBox()
        let (model, _) = try await parent(box)
        XCTAssertEqual(model.lettingIn.knownPendingJoiners.map(\.displayName), ["Alex", "Sam"])
        XCTAssertEqual(model.lettingIn.pendingJoiner?.displayName, "Alex")
        XCTAssertTrue(model.lettingIn.approvalsCan.may(.approve))

        box.broken = ["/enroll/pending"]
        await model.lettingIn.refreshParentInvitePending()
        XCTAssertEqual(model.lettingIn.knownPendingJoiners.count, 2, "a failed look changes nothing")
        XCTAssertNil(model.errorMessage)
        XCTAssertFalse(model.lettingIn.isCheckingJoin)

        box.broken = []
        box.answer("/enroll/pending", #"{"pending":[]}"#)
        await model.lettingIn.refreshParentInvitePending()
        XCTAssertTrue(model.lettingIn.knownPendingJoiners.isEmpty)
        XCTAssertNil(model.lettingIn.pendingJoiner)
        XCTAssertFalse(model.lettingIn.approvalsCan.may(.approve))
    }

    @MainActor
    func testLettingSomeoneInKeepsTheInviteAndTheOthers() async throws {
        let box = PretendBox()
        let (model, alex) = try await parent(box)
        let invite = model.lettingIn.parentInviteId
        box.reply(to: "POST /enroll/approve", 200, #"""
        {"status":"approved","member_pubkey":"\#(alex.pending.memberPubkey)",
        "device_pubkey":"\#(alex.pending.devicePubkey)","approver":"me"}
        """#)
        await model.lettingIn.approveNearbyJoin(alex, role: .superUser)
        XCTAssertNil(model.lettingIn.joinApprovalError(for: alex))
        let body = try XCTUnwrap(sent(box, "POST /enroll/approve").first)
        XCTAssertEqual(body["code"] as? String, "c1")
        XCTAssertEqual(body["role"] as? String, "super_user")
        XCTAssertEqual(body["presence_nonce"] as? String, String(repeating: "ab", count: 32))
        XCTAssertEqual(model.lettingIn.knownPendingJoiners.map(\.displayName), ["Sam"])
        XCTAssertNil(model.lettingIn.pendingJoiner)
        XCTAssertEqual(model.lettingIn.joinApprovalStatus, "Alex can now open the app on their Kid iPhone.")
        XCTAssertEqual(model.lettingIn.parentInviteId, invite)
        XCTAssertFalse(model.lettingIn.isPresenceApproving)
        XCTAssertNil(model.lettingIn.approvingJoinerCode)
    }

    @MainActor
    func testAStaleCheckIsTriedOnceMoreThenSaidOnThatRow() async throws {
        let box = PretendBox()
        let (model, alex) = try await parent(box)
        box.reply(to: "POST /enroll/approve", 409, #"{"error":"Presence challenge expired"}"#)
        await model.lettingIn.approveNearbyJoin(alex)
        XCTAssertEqual(try sent(box, "POST /enroll/presence-challenge").count, 2)
        XCTAssertEqual(try sent(box, "POST /enroll/approve").count, 2)
        XCTAssertEqual(model.lettingIn.joinApprovalError(for: alex), PresenceFailure.tooLongMessage)
        XCTAssertEqual(model.lettingIn.knownPendingJoiners.count, 2)

        // Any other refusal is said at once, not tried again.
        box.reply(to: "POST /enroll/approve", 403, #"{"error":"Invalid presence signature"}"#)
        await model.lettingIn.approveNearbyJoin(alex)
        XCTAssertEqual(try sent(box, "POST /enroll/approve").count, 3)
        XCTAssertEqual(model.lettingIn.joinApprovalError(for: alex), PresenceFailure.notTogetherMessage)
        XCTAssertNil(model.errorMessage)
        XCTAssertFalse(model.lettingIn.isPresenceApproving)
    }

    // MARK: Joining with a link and three words

    private func link() -> String {
        RemoteInviteLinkCodec.buildLink(nodeBase: "https://other.test/api", inviteId: inviteId)
    }

    @MainActor
    func testALinkIsReadBeforeAnythingIsSent() async throws {
        let box = PretendBox()
        let model = try await box.phone().model
        model.joining.handleRemoteInviteText("hello")
        XCTAssertNil(model.joining.remoteJoinLink)
        XCTAssertEqual(
            model.joining.remoteJoinError,
            "That link is not a complete invite link. Paste the whole link and try again.")

        model.joining.handleRemoteInviteURL(try XCTUnwrap(URL(string: link())))
        XCTAssertNil(model.joining.remoteJoinError)
        XCTAssertEqual(model.joining.remoteJoinLink?.inviteId, inviteId)

        XCTAssertTrue(model.joining.showsRemoteJoin, "a tapped link opens the screen")
        XCTAssertFalse(model.joining.isAlreadyOnInvitingBox)

        await model.joining.submitRemoteRedeem(words: words, displayName: "  ")
        XCTAssertEqual(model.joining.remoteJoinError, "Enter your name.")
        await model.joining.submitRemoteRedeem(words: ["apple", " ", "stone"], displayName: "Pat")
        XCTAssertEqual(model.joining.remoteJoinError, "Enter all three words.")
        XCTAssertTrue(box.sent.isEmpty)

        model.joining.clearRemoteJoin()
        XCTAssertNil(model.joining.remoteJoinLink)
        XCTAssertNil(model.joining.remoteJoinError)
    }

    @MainActor
    func testARefusedLinkAddsNoFamilyAndSaysWhatTheBoxSaid() async throws {
        let box = PretendBox()
        let model = try await box.phone().model
        box.reply(to: "POST /enroll/remote-redeem", 403, #"{"error":"Remote invite expired"}"#)
        model.joining.handleRemoteInviteText(link())
        await model.joining.submitRemoteRedeem(words: words, displayName: "Pat")
        XCTAssertEqual(
            model.joining.remoteJoinError,
            "This invite has expired. Ask the person who invited you for a new one.")
        XCTAssertNotNil(model.joining.remoteJoinLink, "the link stays for another try")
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
        model.joining.handleRemoteInviteURL(try XCTUnwrap(URL(string: link())))
        model.joining.displayNameDraft = "Pat"
        await model.joining.submitRemoteRedeem(
            words: [" " + words.joined(separator: ",  ").uppercased() + ". "], displayName: " Pat ")
        XCTAssertNil(model.joining.remoteJoinError)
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
        XCTAssertNil(model.joining.remoteJoinLink)
        XCTAssertFalse(model.joining.showsRemoteJoin)
        XCTAssertEqual(model.joining.displayNameDraft, "")
    }

    /// A kid's friend who joins as a fledgling is told that parents can
    /// read chats when the box says so, and only then (Will, Dec 28).
    @MainActor
    func testAFledglingIsToldThatParentsCanReadChats() async throws {
        for (said, told) in [(#","parents_read_chats":true"#, true), (#","parents_read_chats":false"#, false), ("", false)] {
            let box = PretendBox()
            let model = try await box.phone().model
            let phone = PhoneModel(first: model)
            box.reply(
                to: "POST /enroll/remote-redeem", 200,
                #"{"status":"enrolled","role":"fledgling","membership_kind":"resident"\#(said)}"#)
            model.joining.handleRemoteInviteURL(try XCTUnwrap(URL(string: link())))
            await model.joining.submitRemoteRedeem(words: words, displayName: "Pat")
            XCTAssertNil(model.joining.remoteJoinError)
            XCTAssertEqual(phone.tellsParentsReadChats, told, said)
        }
        let approved = try JSONDecoder().decode(
            EnrollStatusResult.self, from: Data(#"{"status":"approved","parents_read_chats":true}"#.utf8))
        XCTAssertEqual(approved.parents_read_chats, true)
        XCTAssertEqual(PhoneModel.parentsReadChatsNote, "Parents in this family can read chats.")
    }

    /// What the box says when it refuses, and what the person reads.
    @MainActor
    func testARefusalSaysWhatToDo() {
        func said(_ status: Int, _ text: String) -> String {
            RemoteInvitesModel.joinRefusal(for: TinyWebClientError.node(status: status, message: text))
        }
        let ask = " Ask the person who invited you for a new one."
        XCTAssertEqual(said(400, "Remote invite already used"), "This invite has already been used." + ask)
        XCTAssertEqual(said(400, "Remote invite cancelled"), "This invite was cancelled." + ask)
        XCTAssertEqual(said(400, "Remote invite expired"), "This invite has expired." + ask)
        XCTAssertEqual(said(404, "Unknown remote invite"), "The family box doesn't know this invite." + ask)
        let burned = "The words were wrong too many times, so this invite no longer works." + ask
        XCTAssertEqual(said(400, "Remote invite burned after too many failed attempts; ask the founder to reissue"), burned)
        XCTAssertEqual(said(401, "Wrong invite words. This invite has been burned after 5 failed attempts; ask the founder to reissue."), burned)
        let wrong = "Those aren't the right words. Check them with the person who invited you."
        XCTAssertEqual(said(401, "Wrong invite words (failed attempt 1 of 5)."), wrong + " You can try 4 more times.")
        XCTAssertEqual(said(401, "Wrong invite words (failed attempt 4 of 5)."), wrong + " You can try 1 more time.")
        XCTAssertEqual(said(429, "Daily remote enrollment cap reached"), "Daily remote enrollment cap reached")
    }
}

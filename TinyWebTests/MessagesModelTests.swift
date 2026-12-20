import XCTest
@testable import TinyWeb

/// Direct messages, groups and reactions on this phone: what they send
/// to the box and show, whichever class holds the code.
final class MessagesModelTests: XCTestCase {
    /// A real key: messages are sealed to it.
    private var friend = ""
    private let groupId = String(repeating: "0a", count: 16)

    override func setUpWithError() throws {
        SodiumKit.initialize()
        friend = try SodiumKit.generateSignKeyPair().publicKey.twHex
    }

    private func submitted(_ box: PretendBox) throws -> [Message] {
        try box.sent.filter { $0.what == "POST /messages/submit" }.map { try Message(decoding: $0.body) }
    }

    private func reactions(_ box: PretendBox) throws -> [MessageReaction] {
        try box.sent.filter { $0.what == "POST /content/submit" }
            .map { try Reactions.reaction(inEnvelopeBytes: $0.body) }
    }

    // MARK: One person

    @MainActor
    func testAMessageGoesOutAndTheThreadIsReadBack() async throws {
        let box = PretendBox()
        let model = try await box.phone().model
        await model.sendDirectMessage(to: friend, text: "   ")
        XCTAssertTrue(box.sent.isEmpty)

        await model.sendDirectMessage(to: friend, text: " hello ", replyTo: "earlier")
        let message = try XCTUnwrap(submitted(box).first)
        XCTAssertEqual(message.header.recipientsPubkey.map(\.twHex), [friend])
        box.answer("/messages/conversation", MessageList(messages: [message]).encoded())
        box.answer("/reactions", #"{"context":"c","reactions":[]}"#)
        model.errorMessage = nil
        await model.loadDirectThread(partnerHex: friend)
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.selectedPartnerHex, friend)
        XCTAssertEqual(model.directThread.map(\.text), ["hello"])
        XCTAssertEqual(model.directThread.first?.replyTo, "earlier")
        XCTAssertEqual(model.directThread.first?.isMine, true)

        // A thread that fails to load never shows under another name.
        box.broken = ["/messages/conversation"]
        await model.loadDirectThread(partnerHex: String(repeating: "cc", count: 32))
        XCTAssertNotNil(model.errorMessage)
        XCTAssertEqual(model.selectedPartnerHex, friend)
        XCTAssertEqual(model.directThread.count, 1)
    }

    @MainActor
    func testAConversationWithYourselfIsNotListed() async throws {
        let box = PretendBox()
        let (model, me) = try await box.phone()
        box.answer("/messages/conversations", ConversationList(conversations: [
            ConversationSummary(partnerPubkey: try TinyWebHex.decode(me), lastMessageTimestamp: 2),
            ConversationSummary(partnerPubkey: try TinyWebHex.decode(friend), lastMessageTimestamp: 1),
        ], totalCount: 2).encoded())
        await model.loadConversations()
        XCTAssertEqual(model.conversations.map(\.partnerPubkeyHex), [friend])
    }

    @MainActor
    func testOpeningAPersonGoesToTheirRoomButNeverYourOwn() async throws {
        let box = PretendBox()
        let (model, me) = try await box.phone()
        await model.selectPerson(try user(me))
        XCTAssertTrue(model.housePath.isEmpty)
        await model.selectPerson(try user(friend))
        XCTAssertEqual(model.housePath, [.bedroom(friend)])
        XCTAssertEqual(model.chatPath, [.direct(friend)])
    }

    private func user(_ hex: String) throws -> NodeUser {
        try JSONDecoder().decode(
            NodeUser.self, from: Data(#"{"pubkey":"\#(hex)","username":"Pat"}"#.utf8))
    }

    // MARK: Groups

    /// A phone in one group with `friend`.
    @MainActor
    private func inAGroup(_ box: PretendBox) async throws -> (model: AppModel, me: String, group: NodeGroup) {
        let (model, me) = try await box.phone()
        box.answer("/groups", #"""
        {"groups":[{"group_id":"\#(groupId)","name":"Cousins","creator":"\#(me)",
        "created_at":1,"members":["\#(me)","\#(friend)"]}]}
        """#)
        box.answer("/content/recent", #"{"envelopes":[]}"#)
        box.answer("/reactions", #"{"context":"c","reactions":[]}"#)
        box.answer("/messages/recent", MessageList(messages: []).encoded())
        box.answer("/groups/\(groupId)/share-recipients", #"""
        {"group_id":"\#(groupId)","devices":[],"metadata_parents":[],"full_parents":[]}
        """#)
        await model.loadGroups()
        model.errorMessage = nil
        return (model, me, try XCTUnwrap(model.groups.first))
    }

    @MainActor
    func testAGroupNeedsANameAndSomeoneInIt() async throws {
        let box = PretendBox()
        let (model, me, _) = try await inAGroup(box)
        await model.createGroup(name: " ", memberPubkeys: [friend])
        await model.createGroup(name: "Cousins", memberPubkeys: [])
        XCTAssertTrue(box.sent.isEmpty)
        box.reply(to: "POST /groups", 200, #"""
        {"group_id":"\#(groupId)","name":"Cousins","creator":"\#(me)","created_at":1,"members":["\#(me)"]}
        """#)
        let before = box.asked.filter { $0 == "/groups" }.count
        await model.createGroup(name: " Cousins ", memberPubkeys: [friend])
        let body = try XCTUnwrap(
            JSONSerialization.jsonObject(with: XCTUnwrap(box.sent.first).body) as? [String: Any])
        XCTAssertEqual(body["name"] as? String, "Cousins")
        XCTAssertEqual(body["members"] as? [String], [friend])
        XCTAssertEqual(box.asked.filter { $0 == "/groups" }.count, before + 1)
        XCTAssertNil(model.errorMessage)
    }

    @MainActor
    func testAGroupMessageIsSealedSentAndReadBack() async throws {
        let box = PretendBox()
        let (model, me, group) = try await inAGroup(box)
        await model.sendGroupMessage(group: group, text: " dinner? ")
        XCTAssertNil(model.errorMessage)
        let message = try XCTUnwrap(submitted(box).first)
        XCTAssertEqual(message.header.groupId?.twHex, groupId)
        XCTAssertNil(message.encoded().range(of: Data("dinner?".utf8)), "the words go out sealed")

        box.answer("/messages/recent", MessageList(messages: [message]).encoded())
        await model.loadGroupThread(group: group)
        XCTAssertEqual(model.selectedGroupId, groupId)
        XCTAssertEqual(model.groupThread.map(\.text), ["dinner?"])
        XCTAssertEqual(model.groupThread.map(\.senderHex), [me])
        XCTAssertEqual(model.groupThread.first?.isMine, true)
    }

    @MainActor
    func testARetiredKeyAsksForSendAgain() async throws {
        let box = PretendBox()
        let (model, _, group) = try await inAGroup(box)
        box.reply(to: "POST /messages/submit", 403, #"""
        {"error":"Session retired by a membership change; rotate the session"}
        """#)
        await model.sendGroupMessage(group: group, text: "hi")
        XCTAssertEqual(model.errorMessage, "group keys rotated — press Send again")
        XCTAssertEqual(try submitted(box).count, 1, "never sent again by itself")
    }

    @MainActor
    func testLeavingAGroupClosesItsRoom() async throws {
        let box = PretendBox()
        let (model, me, group) = try await inAGroup(box)
        await model.selectGroup(group)
        XCTAssertEqual(model.selectedGroupId, groupId)
        model.housePath = [.livingRoom, .group(groupId)]
        model.chatPath = [.group(groupId)]
        for member in [friend, me] {
            box.reply(to: "DELETE /groups/\(groupId)/members/\(member)", 200, #"""
            {"group_id":"\#(groupId)","name":"Cousins","creator":"\#(me)","created_at":1,"members":[]}
            """#)
        }
        await model.removeGroupMember(groupId: groupId, memberPubkey: friend)
        XCTAssertEqual(model.housePath.count, 2, "someone else leaving keeps it open")
        XCTAssertEqual(model.selectedGroupId, groupId)
        await model.removeGroupMember(groupId: groupId, memberPubkey: me)
        XCTAssertNil(model.selectedGroupId)
        XCTAssertTrue(model.groupThread.isEmpty)
        XCTAssertEqual(model.housePath, [.livingRoom])
        XCTAssertTrue(model.chatPath.isEmpty)
    }

    // MARK: Reactions

    @MainActor
    func testTheSameReactionAgainTakesItOff() async throws {
        let box = PretendBox()
        let (model, me) = try await box.phone()
        box.answer("/reactions", #"{"context":"c","reactions":[]}"#)
        await model.toggleReaction(targetId: "t1", context: friend, emoji: "👍")
        let first = try XCTUnwrap(reactions(box).first)
        XCTAssertEqual(first.emoji, "👍")
        XCTAssertFalse(first.removed)
        XCTAssertEqual(first.context, friend)

        box.answer("/reactions", #"""
        {"context":"c","reactions":[{"target_id":"t1","context":"c","emoji":"👍","removed":false,
        "actor_member_pubkey":"\#(me)","updated_at":\#(first.updatedAt)}]}
        """#)
        await model.loadReactions(context: friend)
        XCTAssertEqual(model.myReactionEmoji(for: "t1"), "👍")
        XCTAssertEqual(model.badges(for: "t1").map(\.count), [1])
        XCTAssertTrue(model.badges(for: "t2").isEmpty)
        await model.toggleReaction(targetId: "t1", context: friend, emoji: "👍")
        let second = try XCTUnwrap(reactions(box).last)
        XCTAssertTrue(second.removed)
        XCTAssertGreaterThan(second.updatedAt, first.updatedAt)
    }
}

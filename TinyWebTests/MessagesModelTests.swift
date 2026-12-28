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
        let blank = await model.messages.sendDirectMessage(to: friend, text: "   ").value
        XCTAssertFalse(blank)
        XCTAssertTrue(box.sent.isEmpty)

        // An error left on screen from something else (here, an earlier
        // founding that failed) says nothing about this message: it went,
        // so the composer may empty.
        model.errorMessage = "Not Found"
        let sent = await model.messages.sendDirectMessage(to: friend, text: " hello ", replyTo: "earlier").value
        XCTAssertTrue(sent)
        let message = try XCTUnwrap(submitted(box).first)
        // Its sender is on it too, to read it back.
        XCTAssertEqual(
            message.header.recipientsPubkey.map(\.twHex), [friend, message.header.senderPubkey.twHex])
        box.answer("/messages/conversation", MessageList(messages: [message]).encoded())
        box.answer("/reactions", #"{"context":"c","reactions":[]}"#)
        model.errorMessage = nil
        await model.messages.loadDirectThread(partnerHex: friend)
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.messages.selectedPartnerHex, friend)
        XCTAssertEqual(model.messages.directThread.map(\.text), ["hello"])
        XCTAssertEqual(model.messages.directThread.first?.replyTo, "earlier")
        XCTAssertEqual(model.messages.directThread.first?.isMine, true)

        // A thread that fails to load never shows under another name.
        box.broken = ["/messages/conversation"]
        await model.messages.loadDirectThread(partnerHex: String(repeating: "cc", count: 32))
        XCTAssertNotNil(model.errorMessage)
        XCTAssertEqual(model.messages.selectedPartnerHex, friend)
        XCTAssertEqual(model.messages.directThread.count, 1)
    }

    /// The box answers a chat with everything the two of you were both
    /// on, group posts too. Those are locked with the group's key, so a
    /// chat that showed them said they could not be decrypted.
    @MainActor
    func testGroupPostsStayOutOfAChatWithOnePerson() async throws {
        let box = PretendBox()
        let model = try await box.phone().model
        _ = await model.messages.sendDirectMessage(to: friend, text: "hello").value
        let direct = try XCTUnwrap(submitted(box).first)
        var post = direct
        post.header.groupId = Data(repeating: 7, count: 16)
        post.header.timestamp += 1
        post.sessionId = Data(repeating: 8, count: 16)
        box.answer("/messages/conversation", MessageList(messages: [post, direct]).encoded())
        box.answer("/reactions", #"{"context":"c","reactions":[]}"#)
        await model.messages.loadDirectThread(partnerHex: friend)
        XCTAssertEqual(model.messages.directThread.map(\.text), ["hello"])
    }

    @MainActor
    func testAConversationWithYourselfIsNotListed() async throws {
        let box = PretendBox()
        let (model, me) = try await box.phone()
        box.answer("/messages/conversations", ConversationList(conversations: [
            ConversationSummary(partnerPubkey: try TinyWebHex.decode(me), lastMessageTimestamp: 2),
            ConversationSummary(partnerPubkey: try TinyWebHex.decode(friend), lastMessageTimestamp: 1),
        ], totalCount: 2).encoded())
        await model.messages.loadConversations()
        XCTAssertEqual(model.messages.conversations.map(\.partnerPubkeyHex), [friend])
    }

    @MainActor
    func testOpeningAPersonGoesToTheChatWithThemButNeverWithYourself() async throws {
        let box = PretendBox()
        let (model, me) = try await box.phone()
        await model.messages.selectPerson(try user(me))
        XCTAssertTrue(model.path(in: .chats).isEmpty)
        model.show(.more)
        await model.messages.selectPerson(try user(friend))
        XCTAssertEqual(model.shownTab, .chats)
        XCTAssertEqual(model.path(in: .chats), [.chat(friend)])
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
        await model.messages.loadGroups()
        model.errorMessage = nil
        return (model, me, try XCTUnwrap(model.messages.groups.first))
    }

    @MainActor
    func testAGroupNeedsANameAndSomeoneInIt() async throws {
        let box = PretendBox()
        let (model, me, _) = try await inAGroup(box)
        await model.messages.createGroup(name: " ", memberPubkeys: [friend])
        await model.messages.createGroup(name: "Cousins", memberPubkeys: [])
        XCTAssertTrue(box.sent.isEmpty)
        box.reply(to: "POST /groups", 200, #"""
        {"group_id":"\#(groupId)","name":"Cousins","creator":"\#(me)","created_at":1,"members":["\#(me)"]}
        """#)
        let before = box.asked.filter { $0 == "/groups" }.count
        await model.messages.createGroup(name: " Cousins ", memberPubkeys: [friend])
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
        let sent = await model.messages.sendGroupMessage(group: group, text: " dinner? ").value
        XCTAssertTrue(sent)
        XCTAssertNil(model.errorMessage)
        let message = try XCTUnwrap(submitted(box).first)
        XCTAssertEqual(message.header.groupId?.twHex, groupId)
        XCTAssertNil(message.encoded().range(of: Data("dinner?".utf8)), "the words go out sealed")

        box.answer("/messages/recent", MessageList(messages: [message]).encoded())
        await model.messages.loadGroupThread(group: group)
        XCTAssertEqual(model.messages.selectedGroupId, groupId)
        XCTAssertEqual(model.messages.groupThread.map(\.text), ["dinner?"])
        XCTAssertEqual(model.messages.groupThread.map(\.senderHex), [me])
        XCTAssertEqual(model.messages.groupThread.first?.isMine, true)
    }

    /// "No messages" is only said once the box has said so.
    @MainActor
    func testABoardThatCouldNotLoadIsNotAnEmptyOne() async throws {
        let box = PretendBox()
        let (model, _, group) = try await inAGroup(box)
        XCTAssertEqual(model.messages.groupThreadLoad(for: groupId), .loading)

        box.broken = ["/messages/recent"]
        await model.messages.loadGroupThread(group: group)
        guard case .failed(let reason) = model.messages.groupThreadLoad(for: groupId) else {
            return XCTFail("a failed load must say so")
        }
        XCTAssertFalse(reason.isEmpty)

        box.broken = []
        await model.messages.retryGroupThread(group: group)
        XCTAssertEqual(model.messages.groupThreadLoad(for: groupId), .loaded)
        XCTAssertTrue(model.messages.groupThread(for: groupId).isEmpty)
    }

    /// Leaving the board stops its reading, which is no failure.
    @MainActor
    func testLeavingABoardWhileItLoadsIsNoFailure() async throws {
        let box = PretendBox()
        let (model, _, group) = try await inAGroup(box)
        let hold = box.hold("/messages/recent")
        box.broken = ["/messages/recent"]
        let load = Task { await model.messages.loadGroupThread(group: group) }
        await hold.reached()
        load.cancel()
        hold.letGo()
        await load.value
        XCTAssertEqual(model.messages.groupThreadLoad(for: groupId), .loading)
        XCTAssertNil(model.errorMessage)
    }

    /// Nor does any other list: "Can't reach the family box" followed
    /// people from screen to screen with the box answering.
    @MainActor
    func testLeavingAScreenWhileItLoadsShowsNoError() async throws {
        let box = PretendBox()
        let (model, _, _) = try await inAGroup(box)
        box.broken = ["/groups"]
        let hold = box.hold("/groups")
        let load = Task { await model.messages.loadGroups() }
        await hold.reached()
        load.cancel()
        hold.letGo()
        await load.value
        XCTAssertNil(model.errorMessage)

        await model.messages.loadGroups()
        XCTAssertNotNil(model.errorMessage, "one that was waited for still says so")
    }

    @MainActor
    func testABoardNeverShowsAnotherGroupsMessages() async throws {
        let box = PretendBox()
        let (model, _, group) = try await inAGroup(box)
        let sent = await model.messages.sendGroupMessage(group: group, text: "dinner?").value
        XCTAssertTrue(sent)
        box.answer("/messages/recent", MessageList(messages: [try XCTUnwrap(submitted(box).first)]).encoded())
        await model.messages.loadGroupThread(group: group)
        XCTAssertEqual(model.messages.groupThread(for: groupId).map(\.text), ["dinner?"])
        XCTAssertTrue(model.messages.groupThread(for: "another").isEmpty)
    }

    @MainActor
    func testARetiredKeyAsksForSendAgain() async throws {
        let box = PretendBox()
        let (model, _, group) = try await inAGroup(box)
        box.reply(to: "POST /messages/submit", 403, #"""
        {"error":"Session retired by a membership change; rotate the session"}
        """#)
        let sent = await model.messages.sendGroupMessage(group: group, text: "hi").value
        XCTAssertFalse(sent)
        XCTAssertEqual(
            Array(model.messages.sendStatuses(inGroup: groupId).values),
            [.notDelivered("The people in this group changed. Try again.")])
        XCTAssertEqual(try submitted(box).count, 1, "never sent again by itself")
    }

    @MainActor
    func testLeavingAGroupClosesItsChat() async throws {
        let box = PretendBox()
        let (model, me, group) = try await inAGroup(box)
        await model.messages.selectGroup(group)
        XCTAssertEqual(model.messages.selectedGroupId, groupId)
        model.paths = [.chats: [.group(groupId)], .more: [.settings]]
        for member in [friend, me] {
            box.reply(to: "DELETE /groups/\(groupId)/members/\(member)", 200, #"""
            {"group_id":"\#(groupId)","name":"Cousins","creator":"\#(me)","created_at":1,"members":[]}
            """#)
        }
        await model.messages.removeGroupMember(groupId: groupId, memberPubkey: friend)
        XCTAssertEqual(model.path(in: .chats), [.group(groupId)], "someone else leaving keeps it open")
        XCTAssertEqual(model.messages.selectedGroupId, groupId)
        await model.messages.removeGroupMember(groupId: groupId, memberPubkey: me)
        XCTAssertNil(model.messages.selectedGroupId)
        XCTAssertTrue(model.messages.groupThread.isEmpty)
        XCTAssertTrue(model.path(in: .chats).isEmpty)
        XCTAssertEqual(model.path(in: .more), [.settings])
    }

    @MainActor
    func testANewGroupSaysWhichItIs() async throws {
        let box = PretendBox()
        let (model, me, _) = try await inAGroup(box)
        box.reply(to: "POST /groups", 200, #"""
        {"group_id":"\#(groupId)","name":"Cousins","creator":"\#(me)","created_at":1,"members":["\#(me)"]}
        """#)
        let made = await model.messages.createGroup(name: " Cousins ", memberPubkeys: [friend])
        XCTAssertEqual(made, groupId)
        let unnamed = await model.messages.createGroup(name: " ", memberPubkeys: [friend])
        XCTAssertNil(unnamed)
        box.reply(to: "POST /groups", 500, #"{"error":"broken"}"#)
        let refused = await model.messages.createGroup(name: "Again", memberPubkeys: [friend])
        XCTAssertNil(refused)
        XCTAssertNotNil(model.errorMessage)
    }

    // MARK: Reactions

    @MainActor
    func testTheSameReactionAgainTakesItOff() async throws {
        let box = PretendBox()
        let (model, me) = try await box.phone()
        box.answer("/reactions", #"{"context":"c","reactions":[]}"#)
        await model.messages.toggleReaction(targetId: "t1", context: friend, emoji: "👍")
        let first = try XCTUnwrap(reactions(box).first)
        XCTAssertEqual(first.emoji, "👍")
        XCTAssertFalse(first.removed)
        XCTAssertEqual(first.context, friend)

        box.answer("/reactions", #"""
        {"context":"c","reactions":[{"target_id":"t1","context":"c","emoji":"👍","removed":false,
        "actor_member_pubkey":"\#(me)","updated_at":\#(first.updatedAt)}]}
        """#)
        await model.messages.loadReactions(context: friend)
        XCTAssertEqual(model.messages.myReactionEmoji(for: "t1"), "👍")
        XCTAssertEqual(model.messages.badges(for: "t1").map(\.count), [1])
        XCTAssertTrue(model.messages.badges(for: "t2").isEmpty)
        await model.messages.toggleReaction(targetId: "t1", context: friend, emoji: "👍")
        let second = try XCTUnwrap(reactions(box).last)
        XCTAssertTrue(second.removed)
        XCTAssertGreaterThan(second.updatedAt, first.updatedAt)
    }
}

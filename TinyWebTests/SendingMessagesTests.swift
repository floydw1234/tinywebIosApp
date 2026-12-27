import XCTest
@testable import TinyWeb

/// Sending as iOS Messages does it: the message stands in the chat at
/// once, with "Delivered" or "Not Delivered" below it, and never twice.
@MainActor
final class SendingMessagesTests: XCTestCase {
    private let groupId = String(repeating: "0a", count: 16)
    private var friend = ""

    override func setUp() async throws {
        SodiumKit.initialize()
        friend = try SodiumKit.generateSignKeyPair().publicKey.twHex
    }

    private func submitted(_ box: PretendBox) -> [Data] {
        box.sent.filter { $0.what == "POST /messages/submit" }.map(\.body)
    }

    /// The box now has these messages.
    private func keep(_ bodies: [Data], on box: PretendBox) throws {
        let list = MessageList(messages: try bodies.map { try Message(decoding: $0) }).encoded()
        box.answer("/messages/conversation", list)
        box.answer("/messages/recent", list)
    }

    private func texts(_ model: AppModel) -> [String?] { model.messages.directThread(with: friend).map(\.text) }

    /// What stands under each message, top to bottom.
    private func statuses(_ model: AppModel) -> [SendStatus?] {
        let shown = model.messages.sendStatuses(inChatWith: friend)
        return model.messages.directThread(with: friend).map { shown[$0.id] }
    }

    private func inAChat(_ box: PretendBox) async throws -> AppModel {
        let model = try await box.phone().model
        box.answer("/reactions", #"{"context":"c","reactions":[]}"#)
        try keep([], on: box)
        await model.messages.loadDirectThread(partnerHex: friend)
        return model
    }

    private func inAGroup(_ box: PretendBox) async throws -> (AppModel, NodeGroup) {
        let (model, me) = try await box.phone()
        box.answer("/groups", #"""
        {"groups":[{"group_id":"\#(groupId)","name":"Cousins","creator":"\#(me)",
        "created_at":1,"members":["\#(me)","\#(friend)"]}]}
        """#)
        box.answer("/content/recent", #"{"envelopes":[]}"#)
        box.answer("/reactions", #"{"context":"c","reactions":[]}"#)
        box.answer("/groups/\(groupId)/share-recipients", #"""
        {"group_id":"\#(groupId)","devices":[],"metadata_parents":[],"full_parents":[]}
        """#)
        try keep([], on: box)
        await model.messages.loadGroups()
        let group = try XCTUnwrap(model.messages.groups.first)
        await model.messages.loadGroupThread(group: group)
        return (model, group)
    }

    /// The composer empties at the tap, so a second tap has no words.
    func testTwoQuickTapsSendOneMessageShownAtOnce() async throws {
        let box = PretendBox()
        let model = try await inAChat(box)
        let hold = box.hold("/messages/submit")
        var draft = "hello"
        func tap() -> Task<Bool, Never> {
            defer { draft = "" }
            return model.messages.sendDirectMessage(to: friend, text: draft)
        }
        let first = tap(), second = tap()
        XCTAssertEqual(texts(model), ["hello"])
        await hold.reached()
        XCTAssertEqual(statuses(model), [.sending], "never Delivered before the box has answered")
        try keep(submitted(box), on: box)
        hold.letGo()
        let taken = await (first.value, second.value)
        XCTAssertTrue(taken.0)
        XCTAssertFalse(taken.1)
        XCTAssertEqual(submitted(box).count, 1)
        XCTAssertEqual(texts(model), ["hello"], "the box's own takes its place")
        XCTAssertEqual(model.messages.directThread.count, 1)
        XCTAssertEqual(statuses(model), [.delivered])
    }

    func testDeliveredMovesToTheNewestAndOrderHolds() async throws {
        let box = PretendBox()
        let model = try await inAChat(box)
        // The box takes them, but the chat cannot be read back yet.
        box.broken = ["/messages/conversation"]
        // Written faster than one a second.
        let sends = ["one", "two", "three"].map { model.messages.sendDirectMessage(to: friend, text: $0) }
        XCTAssertEqual(texts(model), ["one", "two", "three"])
        for send in sends { _ = await send.value }
        XCTAssertEqual(statuses(model), [nil, nil, .delivered])
        box.broken = []
        model.errorMessage = nil
        // The box answers newest first.
        try keep(submitted(box).reversed(), on: box)
        await model.messages.loadDirectThread(partnerHex: friend)
        XCTAssertEqual(texts(model), ["one", "two", "three"])
        XCTAssertEqual(Set(model.messages.directThread.map(\.id)).count, 3)
        XCTAssertEqual(statuses(model), [nil, nil, .delivered])

        box.reply(to: "POST /messages/submit", 500, #"{"error":"Store error"}"#)
        _ = await model.messages.sendDirectMessage(to: friend, text: "four").value
        XCTAssertEqual(texts(model).last, "four")
        XCTAssertEqual(statuses(model)[2], .delivered)
        guard case .notDelivered = statuses(model)[3] else { return XCTFail("the failed one says so") }
        XCTAssertNil(model.errorMessage, "it says so under the message")
    }

    func testAFailedMessageStaysAndTryingAgainSendsTheSameOne() async throws {
        let box = PretendBox()
        let model = try await inAChat(box)
        box.reply(to: "POST /messages/submit", 500, #"{"error":"Store error"}"#)
        _ = await model.messages.sendDirectMessage(to: friend, text: "hello").value

        // Away to another chat and back.
        await model.messages.loadDirectThread(partnerHex: String(repeating: "cc", count: 32))
        XCTAssertTrue(model.messages.directThread(with: String(repeating: "cc", count: 32)).isEmpty)
        await model.messages.loadDirectThread(partnerHex: friend)
        XCTAssertEqual(texts(model), ["hello"])
        guard case .notDelivered = statuses(model)[0] else { return XCTFail("it still says so") }

        box.reply(to: "POST /messages/submit", 202, #"{"status":"duplicate"}"#)
        let id = try XCTUnwrap(model.messages.directThread(with: friend).first?.id)
        try keep([XCTUnwrap(submitted(box).first)], on: box)
        let again = [model.messages.trySendingAgain(id), model.messages.trySendingAgain(id)]
        for send in again { _ = await send.value }
        let sent = submitted(box)
        XCTAssertEqual(sent.count, 2, "tapping Try Again twice tries once")
        XCTAssertEqual(sent[0], sent[1], "the same bytes: the box keeps them once")
        XCTAssertEqual(texts(model), ["hello"])
        XCTAssertEqual(statuses(model), [.delivered])
    }

    /// The box had it and only the answer was lost: reading the chat
    /// shows it once, without the person doing anything.
    func testAMessageWhoseAnswerWasLostTurnsIntoTheDeliveredOne() async throws {
        let box = PretendBox()
        let model = try await inAChat(box)
        box.reply(to: "POST /messages/submit", 502, "")
        _ = await model.messages.sendDirectMessage(to: friend, text: "hello").value
        try keep(submitted(box), on: box)
        await model.messages.loadDirectThread(partnerHex: friend)
        XCTAssertEqual(texts(model), ["hello"])
        XCTAssertEqual(statuses(model), [.delivered])
    }

    /// The box refuses anything over a minute old, even what it has.
    func testTryingAgainLateLooksForTheMessageBeforeSealingItAnew() async throws {
        let box = PretendBox()
        let model = try await inAChat(box)
        box.reply(to: "POST /messages/submit", 502, "")
        _ = await model.messages.sendDirectMessage(to: friend, text: "hello").value
        let id = try XCTUnwrap(model.messages.directThread(with: friend).first?.id)
        box.reply(to: "POST /messages/submit", 400, #"{"error":"Message expired (outside 60s window)"}"#)

        // It never got there: a new one is made, once.
        _ = await model.messages.trySendingAgain(id).value
        var sent = submitted(box)
        XCTAssertEqual(sent.count, 3)
        XCTAssertEqual(sent[0], sent[1])
        XCTAssertNotEqual(sent[1], sent[2])
        XCTAssertEqual(texts(model), ["hello"])

        // That one did, and its answer was lost: nothing more is made.
        try keep([sent[2]], on: box)
        let taken = await model.messages.trySendingAgain(id).value
        sent = submitted(box)
        XCTAssertTrue(taken)
        XCTAssertEqual(sent.count, 4)
        XCTAssertEqual(sent[2], sent[3])
        XCTAssertEqual(texts(model), ["hello"])
        XCTAssertEqual(statuses(model), [.delivered])
    }

    func testAnOldReadDoesNotTakeAMessageAway() async throws {
        let box = PretendBox()
        let model = try await inAChat(box)
        let hold = box.hold("/messages/conversation")
        let old = Task { await model.messages.loadDirectThread(partnerHex: friend) }
        await hold.reached()
        let send = model.messages.sendDirectMessage(to: friend, text: "hello")
        let release = box.hold("/messages/submit")
        await release.reached()
        try keep(submitted(box), on: box)
        release.letGo()
        _ = await send.value
        hold.letGo()
        await old.value
        XCTAssertEqual(texts(model), ["hello"])
    }

    /// Family and neighborhood group chats are this same one.
    func testAGroupShowsTheSame() async throws {
        let box = PretendBox()
        let (model, group) = try await inAGroup(box)
        func shown() -> [SendStatus?] {
            let all = model.messages.sendStatuses(inGroup: groupId)
            return model.messages.groupThread(for: groupId).map { all[$0.id] }
        }
        box.reply(to: "POST /messages/submit", 502, "")
        let blank = await model.messages.sendGroupMessage(group: group, text: "").value
        XCTAssertFalse(blank)
        let send = model.messages.sendGroupMessage(group: group, text: "dinner?")
        XCTAssertEqual(model.messages.groupThread(for: groupId).map(\.text), ["dinner?"])
        XCTAssertEqual(shown(), [.sending])
        XCTAssertTrue(model.messages.groupThread(for: "another").isEmpty)
        _ = await send.value
        guard case .notDelivered = shown().first else { return XCTFail("the failed one says so") }

        box.reply(to: "POST /messages/submit", 202, #"{"status":"accepted"}"#)
        try keep([XCTUnwrap(submitted(box).first)], on: box)
        let id = try XCTUnwrap(model.messages.groupThread(for: groupId).first?.id)
        _ = await model.messages.trySendingAgain(id).value
        XCTAssertEqual(submitted(box).count, 2)
        XCTAssertEqual(submitted(box)[0], submitted(box)[1])
        XCTAssertEqual(model.messages.groupThread(for: groupId).map(\.text), ["dinner?"])
        XCTAssertEqual(shown(), [.delivered])
    }

    /// A key the box retired is replaced when the person tries again.
    func testTryingAgainAfterTheGroupChangedUsesANewKey() async throws {
        let box = PretendBox()
        let (model, group) = try await inAGroup(box)
        box.reply(to: "POST /messages/submit", 403, #"{"error":"Session retired by a membership change; rotate the session"}"#)
        _ = await model.messages.sendGroupMessage(group: group, text: "hi").value
        XCTAssertEqual(submitted(box).count, 1, "never sent again by itself")
        let id = try XCTUnwrap(model.messages.groupThread(for: groupId).first?.id)
        _ = await model.messages.trySendingAgain(id).value
        let sent = try submitted(box).map { try Message(decoding: $0) }
        XCTAssertEqual(sent.count, 3)
        XCTAssertNotEqual(sent[0].sessionId, sent[2].sessionId)
        XCTAssertEqual(model.messages.groupThread(for: groupId).map(\.text), ["hi"])
    }
}

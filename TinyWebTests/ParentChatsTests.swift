import XCTest
@testable import TinyWeb

/// One-on-one messages a monitored kid's parents read as well: who is
/// told, who can open what, and that nothing goes to someone new before
/// the person writing has seen who (Will, Dec 28).
@MainActor
final class ParentChatsTests: XCTestCase {
    private var emma: TWSignKeyPair!
    private var leo: TWSignKeyPair!
    private var mom: TWSignKeyPair!
    private var dad: TWSignKeyPair!

    override func setUp() async throws {
        SodiumKit.initialize()
        emma = try SodiumKit.generateSignKeyPair()
        leo = try SodiumKit.generateSignKeyPair()
        mom = try SodiumKit.generateSignKeyPair()
        dad = try SodiumKit.generateSignKeyPair()
    }

    private func readers(_ people: TWSignKeyPair...) -> ChatReaders {
        ChatReaders(readers: people.map { .init(pubkey: $0.publicKey) })
    }

    private func message(_ text: String, readers: ChatReaders = ChatReaders()) throws -> Message {
        let sent = try Messaging.makeDirectMessage(
            recipientPubkey: leo.publicKey, text: text,
            identity: TinyWebIdentity(member: emma, device: emma), timestamp: 100, readers: readers)
        return try Message(decoding: sent.encoded())
    }

    // MARK: What is sent

    func testEachParentOpensItAndTheTwoInItStillDo() throws {
        let sent = try message("see you at five", readers: readers(mom, dad))
        XCTAssertEqual(Set(sent.header.recipientsPubkey), [emma.publicKey, leo.publicKey], "the parents are not recipients")
        XCTAssertEqual(Set(sent.keywraps.map(\.recipientPubkey)), [emma.publicKey, leo.publicKey])
        XCTAssertEqual(Messaging.decryptText(of: sent, ourKeyPair: emma), "see you at five")
        XCTAssertEqual(Messaging.decryptText(of: sent, ourKeyPair: leo), "see you at five")
        let copies = try XCTUnwrap(sent.oversight)
        XCTAssertEqual(copies.map(\.recipientPubkey), [mom.publicKey, dad.publicKey])
        XCTAssertEqual(Messaging.decryptText(of: sent, copy: copies[0], ourKeyPair: mom), "see you at five")
        XCTAssertEqual(Messaging.decryptText(of: sent, copy: copies[1], ourKeyPair: dad), "see you at five")
        XCTAssertNil(Messaging.decryptText(of: sent, copy: copies[0], ourKeyPair: dad), "someone else's copy opens nothing")
    }

    /// An app that knows about readers always says who, even nobody.
    func testWithNobodyMonitoredItSaysSo() throws {
        XCTAssertEqual(try message("hi").oversight, [])
        var passedOn = try message("hi")
        passedOn.oversight = nil
        XCTAssertNil(try Message(decoding: passedOn.encoded()).oversight)
    }

    // MARK: What the chat says

    func testTheBoxSaysWhoReadsAChat() throws {
        let said = ChatReaders(
            readers: [.init(pubkey: mom.publicKey), .init(pubkey: dad.publicKey, isBox: true)], monitored: [emma.publicKey])
        XCTAssertEqual(try MessageList(decoding: MessageList(messages: [], readers: said).encoded()).readers, said)
        XCTAssertNil(try MessageList(decoding: Data()).readers, "an older box says nothing")
    }

    func testTheNoteNamesWhoeverReads() {
        let names = [mom.publicKey.twHex: "Mom", dad.publicKey.twHex: "Dad"]
        let box = ChatReaders.Reader(pubkey: leo.publicKey, isBox: true)
        XCTAssertNil(ChatReaders().note { names[$0] })
        XCTAssertEqual(readers(mom).note { names[$0] }, "Mom can also read this chat.")
        XCTAssertEqual(readers(mom, dad).note { names[$0] }, "Mom and Dad can also read this chat.")
        XCTAssertEqual(readers(mom, dad, emma).note { names[$0] }, "Mom, Dad and a family helper can also read this chat.")
        XCTAssertEqual(ChatReaders(readers: [box]).note { names[$0] }, "The family box checks this chat for safety.")
        XCTAssertEqual(
            ChatReaders(readers: readers(mom).readers + [box]).note { names[$0] },
            "Mom can also read this chat. The family box checks it for safety.")
    }

    // MARK: Sending when it changes

    /// A box that takes a message only when it is sealed for exactly who
    /// reads the chat, as the real one does.
    private func say(_ readers: ChatReaders, _ box: PretendBox) {
        box.answer("/messages/conversation", MessageList(messages: [], readers: readers).encoded())
    }

    private func submitted(_ box: PretendBox) throws -> [Message] {
        try box.sent.filter { $0.what == "POST /messages/submit" }.map { try Message(decoding: $0.body) }
    }

    private func inTheChat(_ box: PretendBox, _ readers: ChatReaders) async throws -> AppModel {
        let model = try await box.phone().model
        box.answer("/reactions", #"{"context":"c","reactions":[]}"#)
        say(readers, box)
        await model.messages.loadDirectThread(partnerHex: leo.publicKey.twHex)
        return model
    }

    func testAMessageIsSealedForWhoeverTheChatSaysReadsIt() async throws {
        let box = PretendBox()
        let model = try await inTheChat(box, readers(mom, dad))
        XCTAssertEqual(model.messages.readers(ofChatWith: leo.publicKey.twHex), readers(mom, dad))
        let taken = await model.messages.sendDirectMessage(to: leo.publicKey.twHex, text: "hello").value
        XCTAssertTrue(taken)
        XCTAssertEqual(try submitted(box).map { $0.oversight?.map(\.recipientPubkey) }, [[mom.publicKey, dad.publicKey]])
    }

    func testSomeoneNewReadsItOnlyAfterThePersonTriesAgain() async throws {
        let box = PretendBox()
        let model = try await inTheChat(box, ChatReaders())
        let friend = leo.publicKey.twHex
        box.reply(to: "POST /messages/submit", 409, #"{"error":"Who can read this chat has changed"}"#)
        say(readers(mom), box)
        let taken = await model.messages.sendDirectMessage(to: friend, text: "secret").value
        XCTAssertFalse(taken)
        XCTAssertEqual(try submitted(box).count, 1, "not sent again on its own")
        XCTAssertEqual(model.messages.readers(ofChatWith: friend), readers(mom), "the chat now says who")
        let line = try XCTUnwrap(model.messages.directThread(with: friend).first)
        XCTAssertEqual(line.text, "secret")
        XCTAssertEqual(
            model.messages.sendStatuses(inChatWith: friend)[line.id], .notDelivered(ChatReadersChanged.plainMessage))

        box.reply(to: "POST /messages/submit", 202, #"{"status":"accepted"}"#)
        _ = await model.messages.trySendingAgain(line.id).value
        XCTAssertEqual(try submitted(box).last?.oversight?.map(\.recipientPubkey), [mom.publicKey])
    }

    /// Fewer people than the person knew of: nothing to ask. The box here
    /// refuses the second one too, so the phone tries just once more.
    func testWhenFewerReadItItIsSealedAgainOnItsOwn() async throws {
        let box = PretendBox()
        let model = try await inTheChat(box, readers(mom, dad))
        box.reply(to: "POST /messages/submit", 409, #"{"error":"Who can read this chat has changed"}"#)
        say(ChatReaders(), box)
        _ = await model.messages.sendDirectMessage(to: leo.publicKey.twHex, text: "hello").value
        XCTAssertEqual(
            try submitted(box).map { $0.oversight?.map(\.recipientPubkey) }, [[mom.publicKey, dad.publicKey], []])
    }

    // MARK: What a parent sees

    /// As the box writes them.
    func testOneOnOneChatsAndTheirRecordsDecode() throws {
        let kid = emma.publicKey.twHex, friend = leo.publicKey.twHex
        let list = try JSONDecoder().decode(MonitoringConversationsResponse.self, from: Data("""
        {"member_pubkey": "\(kid)", "level": "full", "conversations": [
          {"group_id": "11", "kind": "group", "counterparties": ["\(friend)"], "last_activity": 100, "message_count": 2}],
         "direct": [{"last_activity": 200, "message_count": 4, "with": "\(friend)"}]}
        """.utf8))
        XCTAssertEqual(list.chats.map(\.chat), [.direct(friend), .group("11")])
        XCTAssertEqual(list.chats[0].people, [friend])

        func record(_ id: Int, copy: String) -> String {
            """
            {"id": \(id), "message_id": "\(String(repeating: "c", count: 64))", "group_id": null, "with": "\(friend)",
             "reader_copy": \(copy), "sender_member_pubkey": "\(kid)", "sender_device_pubkey": null, "timestamp": 1,
             "envelope": {"version": 1, "timestamp": 1, "sender_pubkey": "\(kid)", "recipients_pubkey": ["\(friend)"],
               "group_id": null, "payload_nonce": "00", "ephemeral_pubkey": "00", "payload_ciphertext": "00",
               "keywraps": [], "signature": "00", "session_id": null, "message_index": 0}}
            """
        }
        let thread = try JSONDecoder().decode(MonitoringThreadResponse.self, from: Data("""
        {"member_pubkey": "\(kid)", "group_id": null, "with": "\(friend)", "level": "full", "messages": [
          \(record(9, copy: #"{"key_nonce": "0a", "wrapped_key": "0b"}"#)), \(record(8, copy: "null"))]}
        """.utf8))
        XCTAssertNil(thread.groupId)
        XCTAssertEqual(thread.messages.map(\.chat), [.direct(friend), .direct(friend)])
        XCTAssertEqual(thread.messages[0].readerCopy, .init(key_nonce: "0a", wrapped_key: "0b"))
        XCTAssertNil(thread.messages[1].readerCopy, "nobody made one")
        XCTAssertEqual(MonitoringLogic.newestRecordByChat(in: thread.messages)[.direct(friend)]?.id, 9)
    }
}

import SwiftUI
import XCTest
@testable import TinyWeb

/// Chats that are kept for good: read back page by page, with the keys of
/// groups for as long, on a phone that has them, one that lost its file
/// and one that is new.
final class KeptChatsTests: XCTestCase {
    private let group = String(repeating: "0a", count: 16)

    override func setUp() {
        super.setUp()
        SodiumKit.initialize()
    }

    // MARK: The pages of a chat

    private struct Row: Identifiable, Equatable {
        var id: Int
        var text = ""
    }

    private func rows(_ ids: ClosedRange<Int>) -> [Row] { ids.map { Row(id: $0) } }

    func testOlderPagesStayOnTopOfTheNewestOne() {
        var chat = ChatHistory<Row>()
        chat.lay(newest: rows(201...300), older: "b")
        XCTAssertTrue(chat.add(olderPage: rows(101...200), before: "b", older: "a"))
        XCTAssertEqual(chat.rows, rows(101...300))
        XCTAssertEqual(chat.older, "a")
        XCTAssertEqual(chat.addedOnTop, 100)

        // Three came in: the newest page begins three later.
        chat.lay(newest: rows(204...303), older: "b2")
        XCTAssertEqual(chat.rows, rows(101...303))
        XCTAssertEqual(chat.older, "a", "it still goes on where it did")
        XCTAssertEqual(chat.rows.count - chat.addedOnTop, 103)

        XCTAssertTrue(chat.add(olderPage: rows(1...100), before: "a", older: ""))
        XCTAssertEqual(chat.rows, rows(1...303))
        XCTAssertEqual(chat.older, "")
    }

    func testAPageThatComesTooLateIsNotAdded() {
        var chat = ChatHistory<Row>()
        chat.lay(newest: rows(201...300), older: "b")
        XCTAssertFalse(chat.add(olderPage: rows(1...100), before: "a", older: ""))
        chat.add(olderPage: rows(101...200), before: "b", older: "a")
        XCTAssertFalse(chat.add(olderPage: rows(101...200), before: "b", older: "a"), "asked for twice")
        XCTAssertEqual(chat.rows, rows(101...300))
    }

    /// After a week away with more than a page written, the pages from
    /// before don't join up with the newest one.
    func testAGapIsNeverShownAsIfNothingWereMissing() {
        var chat = ChatHistory<Row>()
        chat.lay(newest: rows(201...300), older: "b")
        chat.add(olderPage: rows(101...200), before: "b", older: "a")
        chat.lay(newest: rows(401...500), older: "d")
        XCTAssertEqual(chat.rows, rows(401...500))
        XCTAssertEqual(chat.older, "d")
        XCTAssertEqual(chat.addedOnTop, 0)
    }

    func testAChatOpensWithItsNewestPageAfterALongLookBack() {
        var chat = ChatHistory<Row>()
        chat.lay(newest: rows(201...300), older: "b")
        chat.add(olderPage: rows(101...200), before: "b", older: "a")
        chat.startOver()
        XCTAssertEqual(chat.rows, rows(201...300))
        XCTAssertEqual(chat.older, "", "not known until the box says so")
        chat.lay(newest: rows(203...302), older: "b2")
        XCTAssertEqual(chat.rows, rows(203...302))
        XCTAssertEqual(chat.older, "b2")
    }

    func testReactionsAreAskedForOnceAndThenOnlyWhatIsNew() {
        func reaction(_ target: String, _ emoji: String, at: UInt64, removed: Bool = false) -> NodeReaction {
            NodeReaction(
                target_id: target, context: "c", emoji: emoji, removed: removed,
                actor_member_pubkey: "me", updated_at: at)
        }
        var log = ReactionLog()
        XCTAssertEqual(log.ask("c", backTo: 50_000), 50_000)
        XCTAssertTrue(log.take([reaction("new", "👍", at: 60_000)], of: "c", since: 50_000))
        XCTAssertEqual(log.ask("c", backTo: 50_000), 56_400, "an hour of overlap")
        XCTAssertEqual(log.ask("c", backTo: nil), 56_400)
        XCTAssertEqual(log.ask("c", backTo: 0), 0, "further back than before")
        XCTAssertTrue(log.take([reaction("old", "❤️", at: 9), reaction("new", "👍", at: 60_000)], of: "c", since: 0))
        XCTAssertEqual(log.resolved.map(\.target_id), ["new", "old"])
        XCTAssertEqual(log.ask("c", backTo: 0), 56_400, "once is enough")
        XCTAssertTrue(log.take([reaction("new", "", at: 60_001, removed: true)], of: "c", since: 56_400))
        XCTAssertEqual(log.resolved.map(\.target_id), ["old"], "taken away again")
        XCTAssertEqual(log.ask("other", backTo: 7), 7)
        XCTAssertFalse(log.take([reaction("old", "❤️", at: 9)], of: "c", since: 0), "another chat is open now")
    }

    func testARunWithoutKeysIsOneLine() {
        func item(_ id: String, lacking: Bool) -> GroupThreadItem {
            var item = GroupThreadItem(
                id: id, text: lacking ? nil : id, error: lacking ? "no key" : nil, isMine: false, senderHex: "", timestamp: 0)
            item.lacksKey = lacking
            return item
        }
        let items = [item("1", lacking: true), item("2", lacking: true), item("3", lacking: false), item("4", lacking: true)]
        XCTAssertEqual(GroupThreadItem.withoutRunsLackingKeys(items).map(\.id), ["2", "3", "4"])
        let more = [item("0", lacking: true)] + items
        XCTAssertEqual(
            GroupThreadItem.withoutRunsLackingKeys(more).map(\.id), ["2", "3", "4"], "a page on top changes no row")
    }

    // MARK: Keys

    private func identity(_ member: UInt8, _ device: UInt8) throws -> TinyWebIdentity {
        TinyWebIdentity(
            member: try SodiumKit.signKeyPair(seed: twFill(member, 32)),
            device: try SodiumKit.signKeyPair(seed: twFill(device, 32)))
    }

    private func phone(_ identity: TinyWebIdentity, _ file: URL? = nil) -> GroupSessionManager {
        GroupSessionManager(identityProvider: { identity }, stateFileURL: file ?? temporaryFile())
    }

    private func temporaryFile() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("tw-kept-\(UUID().uuidString).json")
    }

    private func write(_ texts: [String], from sender: GroupSessionManager) throws -> [Message] {
        try texts.map {
            try sender.encryptGroupMessage(groupIdHex: group, membersHex: [], text: $0, now: 1_700_000_000).send.message
        }
    }

    func testAChainOpensAnyMessageInAnyOrder() throws {
        let root = twFill(0x42, 32)
        var walked = root
        var expected: [Data] = []
        for _ in 0..<200 {
            expected.append(Ratchet.messageKey(chainKey: walked))
            walked = Ratchet.nextChainKey(chainKey: walked)
        }
        var chain = try XCTUnwrap(GroupKeyChain(chainKey: root, first: 5))
        for index in [199, 0, 63, 64, 65, 128, 1, 199] {
            XCTAssertEqual(chain.messageKey(at: UInt64(index + 5)), expected[index])
        }
        XCTAssertNil(chain.messageKey(at: 4))
        XCTAssertNil(chain.messageKey(at: .max))
        XCTAssertNil(GroupKeyChain(chainKey: Data([1]), first: 0))
    }

    /// The oldest page is read last, over a thousand messages before the
    /// newest, and again after the app was closed.
    func testAnOldMessageOpensAfterANewOneAndAfterARestart() throws {
        let bob = try identity(3, 4)
        let writer = phone(try identity(1, 2)), file = temporaryFile()
        let started = try writer.startSession(
            groupIdHex: group,
            devices: [ShareRecipientDevice(member_pubkey: bob.memberPubkeyHex, device_pubkey: bob.devicePubkeyHex)])
        let messages = try write((0..<1200).map(String.init), from: writer)
        let reader = phone(bob, file)
        XCTAssertTrue(try reader.acceptShare(envelope: Envelope(decoding: started.envelopes[0])))
        XCTAssertEqual(reader.decryptGroupMessage(messages[1199]).text, "1199")
        XCTAssertEqual(reader.decryptGroupMessage(messages[0]).text, "0")
        let restarted = phone(bob, file)
        XCTAssertEqual(restarted.decryptGroupMessage(messages[700]).text, "700")
        XCTAssertEqual(restarted.decryptGroupMessage(messages[1]).text, "1")
        XCTAssertEqual(writer.decryptGroupMessage(messages[3]).text, "3", "one's own")

        let state = try XCTUnwrap(GroupSessionFile.read(file, keys: [GroupSessionFile.key(deviceSeed: bob.device.seed)])).state
        XCTAssertTrue(state.plaintextCache.isEmpty, "no text is kept on the phone")
        XCTAssertTrue(state.sessions.values.allSatisfy { $0.skipped.isEmpty && $0.sentKeys.isEmpty })
    }

    /// A file as the app before this one left it: it read up to message
    /// two, and sent two itself.
    private func olderFile(
        _ url: URL, of me: TinyWebIdentity, received: (root: Data, session: String, sender: TinyWebIdentity)
    ) throws -> Data {
        let own = twFill(0x77, 32)
        let next = { Ratchet.nextChainKey(chainKey: $0) }
        var file = GroupSessionStoreFile()
        file.sessions[received.session] = StoredGroupSession(
            sessionId: received.session, groupId: group,
            senderMember: received.sender.memberPubkeyHex, senderDevice: received.sender.devicePubkeyHex,
            direction: "received", chainKey: next(next(received.root)).twHex, nextIndex: 2, createdAt: 1)
        file.plaintextCache["\(received.session):\(received.sender.memberPubkeyHex):0"] = "read before the update"
        let mine = String(repeating: "cc", count: 16)
        file.sessions[mine] = StoredGroupSession(
            sessionId: mine, groupId: group, senderMember: me.memberPubkeyHex, senderDevice: me.devicePubkeyHex,
            direction: "own", chainKey: next(next(own)).twHex, nextIndex: 2,
            sentKeys: ["0": Ratchet.messageKey(chainKey: own).twHex, "1": Ratchet.messageKey(chainKey: next(own)).twHex],
            createdAt: 2)
        file.groupState[group] = GroupMembershipState(ownSessionId: mine)
        try GroupSessionFile.write(file, to: url, key: GroupSessionFile.key(deviceSeed: me.device.seed))
        return own
    }

    /// Everything the phones of a family sent, handed out as the box does.
    private final class KeyBox: @unchecked Sendable {
        private let lock = NSLock()
        private var _envelopes: [Data] = []
        var knowsSavedKeys = true
        private(set) var asked: [String] = []
        var envelopes: [Data] { lock.withLock { _envelopes } }
        func keep(_ envelope: Data) { lock.withLock { _envelopes.append(envelope) } }

        func answer(_ request: URLRequest) -> (Int, Data) {
            let path = String((request.url?.path ?? "").dropFirst("/api".count))
            let query = request.url?.query ?? ""
            func json(_ value: Any) -> Data { (try? JSONSerialization.data(withJSONObject: value)) ?? Data() }
            func kept(_ type: UInt32) -> [(session: String, hex: String, to: String)] {
                envelopes.compactMap {
                    guard let envelope = try? Envelope(decoding: $0), envelope.header.contentType == type,
                          // Both records have the session second.
                          let session = try? GroupKeyShare(decoding: envelope.payloadCiphertext).sessionId.twHex
                    else { return nil }
                    return (session, $0.twHex, envelope.header.recipientsPubkey[0].twHex)
                }
            }
            lock.withLock { asked.append("\(request.httpMethod ?? "GET") \(path)") }
            switch path {
            case "/content/submit":
                let body = request.httpBody ?? Data()
                if let envelope = try? Envelope(decoding: body), !knowsSavedKeys,
                   envelope.header.contentType == TinyWebContentType.savedGroupKey {
                    return (400, json(["error": "Unknown content type"]))
                }
                keep(body)
                return (202, json(["status": "accepted"]))
            case "/content/recent":
                let rows = kept(TinyWebContentType.groupKeyShare).filter {
                    query.contains("for=\($0.to)&") && (!query.contains("sessions=") || query.contains($0.session))
                }
                return (200, json(["envelopes": rows.map {
                    ["content_type": 25, "timestamp": 1, "envelope": $0.hex] as [String: Any]
                }]))
            case "/groups/keys" where knowsSavedKeys:
                let rows = kept(TinyWebContentType.savedGroupKey).filter { query.contains($0.session) }
                return (200, json(["keys": rows.map { ["session_id": $0.session, "envelope": $0.hex] }]))
            default:
                return (404, json(["error": "Not Found"]))
            }
        }

        func client(_ identity: TinyWebIdentity) -> TinyWebClient {
            TinyWebClient(
                configuration: TinyWebClientConfiguration(baseURL: URL(string: "https://node.test/api")!, apiKey: "k"),
                identity: identity,
                transport: { request in
                    let (status, body) = self.answer(request)
                    return (body, HTTPURLResponse(
                        url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                        headerFields: ["Content-Type": "application/json"])!)
                })
        }
    }

    func testAPhoneFromBeforeTheUpdateGetsTheFirstKeysBack() async throws {
        let alice = try identity(1, 2), bob = try identity(3, 4)
        let writer = phone(alice), box = KeyBox(), file = temporaryFile()
        let started = try writer.startSession(
            groupIdHex: group,
            devices: [ShareRecipientDevice(member_pubkey: bob.memberPubkeyHex, device_pubkey: bob.devicePubkeyHex)])
        started.envelopes.forEach(box.keep)
        let messages = try write(["zero", "one", "two", "three"], from: writer)
        let share = try Envelope(decoding: started.envelopes[0])
        let root = try SodiumKit.unwrapKey(
            wrappedKey: share.keywraps[0].wrappedKey, keyNonce: share.keywraps[0].keyNonce,
            ephemeralPubkey: share.ephemeralPubkey, ourKeyPair: bob.device)
        _ = try olderFile(file, of: bob, received: (root, started.sessionId, alice))

        let reader = phone(bob, file)
        XCTAssertEqual(reader.decryptGroupMessage(messages[3]).text, "three")
        XCTAssertEqual(reader.decryptGroupMessage(messages[2]).text, "two")
        XCTAssertEqual(reader.decryptGroupMessage(messages[0]).text, "read before the update")
        XCTAssertTrue(reader.decryptGroupMessage(messages[1]).lacksKey)
        await reader.fetchKeys(of: [started.sessionId], using: box.client(bob))
        XCTAssertEqual(reader.decryptGroupMessage(messages[1]).text, "one")
        XCTAssertEqual(reader.decryptGroupMessage(messages[0]).text, "zero", "from the message itself now")
    }

    func testANewPhoneReadsTheGroupsFromTheKeysTheOldOneSaved() async throws {
        let alice = try identity(1, 2), bob = try identity(3, 4), bobsNext = try identity(3, 5)
        let writer = phone(alice), box = KeyBox(), file = temporaryFile()
        let started = try writer.startSession(
            groupIdHex: group,
            devices: [ShareRecipientDevice(member_pubkey: bob.memberPubkeyHex, device_pubkey: bob.devicePubkeyHex)])
        started.envelopes.forEach(box.keep)
        let fromAlice = try write(["zero", "one", "two"], from: writer)
        let share = try Envelope(decoding: started.envelopes[0])
        let root = try SodiumKit.unwrapKey(
            wrappedKey: share.keywraps[0].wrappedKey, keyNonce: share.keywraps[0].keyNonce,
            ephemeralPubkey: share.ephemeralPubkey, ourKeyPair: bob.device)
        _ = try olderFile(file, of: bob, received: (root, started.sessionId, alice))
        let old = phone(bob, file)
        // Sent before the update under the same session: two, by hand.
        let fromBob = try write(["third"], from: old)

        await old.saveKeys(using: box.client(bob))
        let saved = try box.envelopes.map { try Envelope(decoding: $0) }
            .filter { $0.header.contentType == TinyWebContentType.savedGroupKey }
        XCTAssertEqual(saved.count, 2)
        XCTAssertTrue(saved.allSatisfy { $0.header.recipientsPubkey == [bob.member.publicKey] })
        let starts = try saved.map { try SavedGroupKey(decoding: $0.payloadCiphertext).startIndex }.sorted()
        XCTAssertEqual(starts, [0, 2], "the one it was given from the first message on, its own from where it was")
        await old.saveKeys(using: box.client(bob))
        XCTAssertEqual(box.envelopes.count, 3, "each once")

        let new = phone(bobsNext)
        XCTAssertTrue(new.decryptGroupMessage(fromAlice[0]).lacksKey)
        let sessions = (fromAlice + fromBob).map { $0.sessionId.twHex }
        await new.fetchKeys(of: sessions, using: box.client(bobsNext))
        XCTAssertEqual(fromAlice.map { new.decryptGroupMessage($0).text }, ["zero", "one", "two"])
        XCTAssertEqual(new.decryptGroupMessage(fromBob[0]).text, "third")
        XCTAssertNil(new.currentOwnSessionId(groupIdHex: group), "never sent under again")

        // Someone else's phone, even with the same envelopes, opens nothing.
        let other = phone(try identity(6, 7))
        await other.fetchKeys(of: sessions, using: box.client(try identity(6, 7)))
        XCTAssertTrue(other.decryptGroupMessage(fromAlice[0]).lacksKey)
    }

    func testTheKeysOfMessagesSentBeforeTheUpdateAreSavedToo() throws {
        let keys = [twFill(1, 32), Data(repeating: 0, count: 32), twFill(3, 32)]
        let chain = twFill(9, 32)
        let sealed = try EarlierGroupKeys.seal(keys, under: chain)
        XCTAssertEqual(sealed.count, 24 + 16 + 96, "what the box expects")
        XCTAssertEqual(try EarlierGroupKeys.open(sealed, under: chain), [0: keys[0], 2: keys[2]])
        XCTAssertThrowsError(try EarlierGroupKeys.open(sealed, under: twFill(8, 32)))
        XCTAssertEqual(try EarlierGroupKeys.seal([], under: chain), Data())
    }

    /// Made by hand from the design; the Android app opens the same one.
    func testASavedKeyFromAnotherAppOpens() throws {
        let bob = try identity(3, 4), session = String(repeating: "07", count: 16)
        let saved = [
            "0a63080110ba0118012080e2cfaa062a20ed4928c628d1c2c6eae90338905995612959273a5c63f93636c14614ac8737d132",
            "20ed4928c628d1c2c6eae90338905995612959273a5c63f93636c14614ac8737d13a100a0a0a0a0a0a0a0a0a0a0a0a0a0a0a",
            "0a12180000000000000000000000000000000000000000000000001a2057db4b359f23ae5e146e4e2512056704722506348c",
            "150c14753d0c933d04d4212297020a100a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a121007070707070707070707070707070707",
            "1a20111111111111111111111111111111111111111111111111111111111111111122201212121212121212121212121212",
            "121212121212121212121212121212121212280332880102020202020202020202020202020202020202020202020280745c",
            "d684ca81713b4e9e7deb992a675675a8cdd4f7ef1efb6c55c96ff84637a62bb7cbd85cfa24a40987fb389a09b8dcf3e79295",
            "837218b2204d5ec3ea909b72219463c0ff79ba10c0a0a5d1d0e44d9e379104b375dc94977f2893a7f869fd4fc2aca6f3d212",
            "53b8f02df6f4a2771d3a2007818adc9bbe2aea6a0f8d6fcc417585e1cb8e9405d37f67e8afe46e912a51412a6e0a20ed4928",
            "c628d1c2c6eae90338905995612959273a5c63f93636c14614ac8737d1121801010101010101010101010101010101010101",
            "01010101011a3031aee6bb7240964b86a98184a5015346a5f8a6970535984ae38be86ad6349bfa8c02abb9a6a6c16df5e6a8",
            "17a385674f3240bca41db98667b3424511307f430352618dbda4f3af647568705931c82218b55496c2655960d43044b4b42d",
            "6a26d2ce7102056573ccdca7ce9273ee0995e48a0e",
        ].joined()
        let mine = phone(bob)
        XCTAssertTrue(try mine.acceptSaved(envelope: Envelope(decoding: twData(hex: saved)), wanted: [session]))
        let expected: [UInt64: String] = [
            0: "597e7780820ec5e9875ae5943254f4a6199d1178ea0bf0a3c70f38b82bcd7c2c",
            2: "38baafeb3aceb284cfa4926d2b6a9a3dea2d1aa6cdb7de7fe7cac47fe2ab9d6f",
            70: "1586ea121ae35b887ed0f7e577c3fe12083b1f5b7bae24088a1f33a4b8b88d95",
        ]
        for (index, key) in expected {
            XCTAssertEqual(mine.messageKey(session: session, index: index)?.twHex, key)
        }
        XCTAssertNil(mine.messageKey(session: session, index: 1))
    }

    func testASavedKeyMustBeSignedByThePersonAndFitWhatThePhoneHas() async throws {
        let bob = try identity(3, 4), mallory = try identity(8, 9)
        let mine = phone(bob)
        let session = try mine.startSession(groupIdHex: group, devices: []).sessionId
        let stored = StoredGroupSession(
            sessionId: session, groupId: group, senderMember: bob.memberPubkeyHex, senderDevice: bob.devicePubkeyHex,
            direction: "received", chainKey: twFill(0x31, 32).twHex, nextIndex: 0, createdAt: 1)
        let forged = try Envelope(decoding: phone(mallory).savedKeyEnvelope(stored))
        let new = phone(bob)
        XCTAssertThrowsError(try new.acceptSaved(envelope: forged, wanted: [session]))
        var real = try Envelope(decoding: mine.savedKeyEnvelope(stored))
        XCTAssertThrowsError(try new.acceptSaved(envelope: real, wanted: []), "nobody asked for it")
        real.keywraps[0].wrappedKey = Data(real.keywraps[0].wrappedKey.reversed())
        XCTAssertThrowsError(try new.acceptSaved(envelope: real, wanted: [session]))
        // The phone has this session, with another key: that one stays.
        XCTAssertFalse(try mine.acceptSaved(envelope: Envelope(decoding: mine.savedKeyEnvelope(stored)), wanted: [session]))
    }

    func testAnOlderBoxIsNotAskedToSaveKeysAgainAndAgain() async throws {
        let bob = try identity(3, 4), box = KeyBox()
        box.knowsSavedKeys = false
        let mine = phone(bob)
        _ = try mine.startSession(groupIdHex: group, devices: [])
        _ = try mine.startSession(groupIdHex: String(repeating: "0b", count: 16), devices: [])
        await mine.saveKeys(using: box.client(bob))
        await mine.saveKeys(using: box.client(bob))
        XCTAssertEqual(box.asked.filter { $0 == "POST /content/submit" }.count, 1)
    }

    // MARK: The app

    private func reactionsAnswer(_ box: PretendBox) {
        box.answer("/reactions", #"{"context":"c","reactions":[]}"#)
    }

    @MainActor
    func testScrollingUpReadsAChatToItsBeginning() async throws {
        let box = PretendBox()
        reactionsAnswer(box)
        let (model, me) = try await box.phone()
        let theirs = try identity(0x51, 0x52), mine = try model.activeIdentity()
        let friend = theirs.memberPubkeyHex
        // Two in each second, one from each of us.
        let messages = try (0..<6).map { (index: Int) -> Message in
            let sender = index % 2 == 0 ? theirs : mine, receiver = index % 2 == 0 ? mine : theirs
            return try Messaging.makeDirectMessage(
                recipientPubkey: receiver.member.publicKey, text: "\(index)", identity: sender,
                timestamp: 1_700_000_000 + UInt64(index / 2))
        }
        let path = "/messages/conversation", who = "user=\(me)&with=\(friend)"
        box.answer(path, MessageList(messages: [messages[5], messages[4]], older: "5.4").encoded())
        box.answer("\(path)?\(who)&before=5.4", MessageList(messages: [messages[3], messages[2]], older: "3.2").encoded())
        box.answer("\(path)?\(who)&before=3.2", MessageList(messages: [messages[1], messages[0]]).encoded())
        func shown() -> [String?] { model.messages.directThread(with: friend).map(\.text) }

        await model.messages.loadDirectThread(partnerHex: friend)
        XCTAssertEqual(shown(), ["4", "5"], "those of one second in the box's order")
        let atEnd = model.messages.rowsAtEnd(ofChatWith: friend)
        await model.messages.loadOlderMessages(withPartner: friend)
        XCTAssertEqual(shown(), ["2", "3", "4", "5"])
        XCTAssertEqual(model.messages.rowsAtEnd(ofChatWith: friend), atEnd, "nothing new, so nothing to scroll to")
        await model.messages.loadDirectThread(partnerHex: friend)
        XCTAssertEqual(shown(), ["2", "3", "4", "5"], "the refresh every few seconds leaves them")

        box.broken = [path]
        await model.messages.loadOlderMessages(withPartner: friend)
        XCTAssertEqual(model.messages.olderLoad, .failed)
        XCTAssertNil(model.errorMessage, "the row on top says so")
        box.broken = []
        await model.messages.loadOlderMessages(withPartner: friend)
        XCTAssertEqual(shown(), ["0", "1", "2", "3", "4", "5"])
        XCTAssertEqual(model.messages.olderLoad, .idle)
        XCTAssertEqual(model.messages.olderMessages(inChatWith: friend), "")
        let asked = box.asked.count
        await model.messages.loadOlderMessages(withPartner: friend)
        XCTAssertEqual(box.asked.count, asked, "nothing before the first message")
        model.messages.startOver()
        XCTAssertTrue(model.messages.directThread(with: "another").isEmpty)
    }

    @MainActor
    func testAGroupIsReadBackFromItsOwnPagesOrAsBeforeFromAnOlderBox() async throws {
        let box = PretendBox()
        reactionsAnswer(box)
        box.answer("/content/recent", #"{"envelopes":[]}"#)
        let (model, me) = try await box.phone()
        let group = NodeGroup(group_id: self.group, name: "Cousins", creator: me, created_at: 1, members: [me])
        _ = try model.groupSessions.startSession(groupIdHex: group.group_id, devices: [])
        let messages = try ["one", "two", "three"].enumerated().map { index, text in
            try model.groupSessions.encryptGroupMessage(
                groupIdHex: group.group_id, membersHex: [me], text: text, now: 1_700_000_000 + UInt64(index)).send.message
        }
        func shown() -> [String?] { model.messages.groupThread(for: group.group_id).map(\.text) }

        // An older box: 404 for pages of a group.
        box.answer("/messages/recent", MessageList(messages: [messages[2]]).encoded())
        await model.messages.loadGroupThread(group: group)
        XCTAssertEqual(shown(), ["three"])
        XCTAssertEqual(model.messages.olderMessages(inGroup: group.group_id), "")
        await model.messages.loadGroupThread(group: group)
        XCTAssertEqual(box.asked.filter { $0.hasPrefix("/messages/group") }.count, 1, "asked once")

    }

    @MainActor
    func testScrollingUpReadsAGroupToItsBeginning() async throws {
        let box = PretendBox()
        reactionsAnswer(box)
        box.answer("/content/recent", #"{"envelopes":[]}"#)
        let (model, me) = try await box.phone()
        let group = NodeGroup(group_id: self.group, name: "Cousins", creator: me, created_at: 1, members: [me])
        _ = try model.groupSessions.startSession(groupIdHex: group.group_id, devices: [])
        var messages = try ["one", "two", "three", "four"].enumerated().map { index, text in
            try model.groupSessions.encryptGroupMessage(
                groupIdHex: group.group_id, membersHex: [me], text: text, now: 1_700_000_000 + UInt64(index)).send.message
        }
        // The first two were locked under a key nobody saved.
        messages[0].sessionId = twFill(0x99, 16)
        messages[1].sessionId = twFill(0x99, 16)
        box.answer("/messages/group", MessageList(messages: [messages[3]], older: "9.9").encoded())
        box.answer(
            "/messages/group?user=\(me)&group=\(group.group_id)&before=9.9",
            MessageList(messages: [messages[2], messages[1], messages[0]]).encoded())
        func shown() -> [String?] { model.messages.groupThread(for: group.group_id).map(\.text) }

        await model.messages.loadGroupThread(group: group)
        XCTAssertEqual(shown(), ["four"])
        let atEnd = model.messages.rowsAtEnd(ofGroup: group.group_id)
        await model.messages.loadOlderMessages(inGroup: group.group_id)
        XCTAssertEqual(shown(), [nil, "three", "four"], "one line for the two")
        XCTAssertEqual(model.messages.rowsAtEnd(ofGroup: group.group_id), atEnd)
        XCTAssertTrue(box.asked.contains { $0.contains("sessions=\(String(repeating: "99", count: 16))") })
    }

    // MARK: The place on screen

    /// Rows of uneven height in a real scroll view, at an ordinary and at
    /// the largest text size: what is on screen stays where it is.
    @MainActor
    func testOlderMessagesOnTopMoveNothingOnScreen() async throws {
        for size in [DynamicTypeSize.large, .accessibility5] {
            let chat = ShownChat(rows: Array(200..<260))
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 700))
            let host = UIHostingController(rootView: ShownChatView(chat: chat).environment(\.dynamicTypeSize, size))
            window.rootViewController = host
            window.makeKeyAndVisible()
            await settle(host)
            let scroll = try XCTUnwrap(scrollView(in: host.view))
            XCTAssertEqual(
                scroll.contentOffset.y + scroll.bounds.height, scroll.contentSize.height + scroll.adjustedContentInset.bottom,
                accuracy: 2, "opens at the newest")

            // Until then a chat holds on to its newest message.
            try await Task.sleep(nanoseconds: 1_200_000_000)
            scroll.contentOffset.y = scroll.contentSize.height / 3
            await settle(host)
            let height = scroll.contentSize.height
            let toEnd = height - scroll.contentOffset.y
            chat.rows = Array(100..<200) + chat.rows
            chat.onTop += 100
            await settle(host)
            XCTAssertGreaterThan(scroll.contentSize.height, height + 1000)
            XCTAssertEqual(scroll.contentSize.height - scroll.contentOffset.y, toEnd, accuracy: 2, "\(size)")
            window.isHidden = true
        }
    }

    @MainActor
    private func settle(_ host: UIViewController) async {
        for _ in 0..<5 {
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    @MainActor
    private func scrollView(in view: UIView) -> UIScrollView? {
        if let found = view as? UIScrollView { return found }
        return view.subviews.lazy.compactMap { self.scrollView(in: $0) }.first
    }

    /// The news of the rows and the new size come in either order.
    @MainActor
    func testTheKeeperWorksWhicheverComesFirst() {
        for rowsFirst in [true, false] {
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 300, height: 500))
            let scroll = UIScrollView(frame: window.bounds)
            let keeper = ChatPlaceKeeperView()
            scroll.addSubview(keeper)
            window.addSubview(scroll)
            scroll.contentSize = CGSize(width: 300, height: 2000)
            scroll.contentOffset.y = 400
            if rowsFirst { keeper.rowsOnTop = 100 }
            scroll.contentSize.height = 5000
            if !rowsFirst { keeper.rowsOnTop = 100 }
            XCTAssertEqual(scroll.contentOffset.y, 3400, "rows first: \(rowsFirst)")
        }
    }
}

@MainActor
private final class ShownChat: ObservableObject {
    @Published var rows: [Int]
    @Published var onTop = 0
    init(rows: [Int]) { self.rows = rows }
}

private struct ShownChatView: View {
    @ObservedObject var chat: ShownChat

    var body: some View {
        ScrollView {
            VStack(spacing: 8) {
                ForEach(chat.rows, id: \.self) { row in
                    Text(String(repeating: "message \(row) ", count: row % 7 + 1))
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding()
            .background(ChatPlaceKeeper(rowsOnTop: chat.onTop))
        }
        .modifier(OpensAtNewest())
    }
}

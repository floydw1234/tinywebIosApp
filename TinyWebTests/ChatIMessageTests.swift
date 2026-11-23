import XCTest
import CryptoKit
@testable import TinyWeb

/// iMessage-feel chat: payload v2 replies, tapback reactions
/// (record, digest, envelope, newest-wins) and composer state.
final class ChatIMessageTests: XCTestCase {

    override func setUp() {
        super.setUp()
        SodiumKit.initialize()
    }

    // MARK: Payload v2 + v1 compatibility

    func testPayloadV2RoundTrip() {
        let encoded = MessagePayload.encode(text: "hello back", replyTo: "abc:def:0:123")
        let decoded = MessagePayload.decode(encoded)
        XCTAssertEqual(decoded.text, "hello back")
        XCTAssertEqual(decoded.replyTo, "abc:def:0:123")
        // v2 wire shape is exactly the JSON contract.
        let object = try? JSONSerialization.jsonObject(with: Data(encoded.utf8)) as? [String: Any]
        XCTAssertEqual(object?["v"] as? Int, 2)
        XCTAssertEqual(object?["reply_to"] as? String, "abc:def:0:123")
    }

    func testPayloadPlainSendStaysV1() {
        XCTAssertEqual(MessagePayload.encode(text: "plain text", replyTo: nil), "plain text")
        XCTAssertEqual(MessagePayload.encode(text: "plain text", replyTo: ""), "plain text")
        let decoded = MessagePayload.decode("plain text")
        XCTAssertEqual(decoded.text, "plain text")
        XCTAssertNil(decoded.replyTo)
    }

    func testPayloadV1DecodesForever() {
        // v1 payloads are raw text, including text that merely
        // looks like JSON but is not a v2 envelope.
        for raw in ["hello", "{\"v\":1,\"text\":\"x\"}", "{\"text\":\"x\"}", "{not json", ""] {
            let decoded = MessagePayload.decode(raw)
            XCTAssertEqual(decoded.text, raw, "raw: \(raw)")
            XCTAssertNil(decoded.replyTo)
        }
        // v2 without reply_to decodes with no reply target.
        let decoded = MessagePayload.decode("{\"v\":2,\"text\":\"hi\"}")
        XCTAssertEqual(decoded.text, "hi")
        XCTAssertNil(decoded.replyTo)
    }

    func testDirectMessageReplyPayloadEndToEnd() throws {
        let alice = try SodiumKit.signKeyPair(seed: twFill(0x61, 32))
        let bob = try SodiumKit.signKeyPair(seed: twFill(0x62, 32))
        let identity = TinyWebIdentity(member: alice, device: alice)
        let reply = try Messaging.makeDirectMessage(
            recipientPubkey: bob.publicKey, text: "got it", identity: identity,
            timestamp: 1_700_000_100, replyTo: "target-1"
        )
        XCTAssertEqual(Messaging.decryptText(of: reply, ourKeyPair: bob).map { MessagePayload.decode($0).replyTo }, "target-1")
        let plain = try Messaging.makeDirectMessage(
            recipientPubkey: bob.publicKey, text: "got it", identity: identity, timestamp: 1_700_000_101
        )
        XCTAssertEqual(Messaging.decryptText(of: plain, ourKeyPair: bob), "got it")
        // decodeDirect surfaces display text + reply target.
        let decoded = Messaging.decodeDirect(messages: [reply], ourKeyPair: bob)
        XCTAssertEqual(decoded.first?.text, "got it")
        XCTAssertEqual(decoded.first?.replyTo, "target-1")
        XCTAssertEqual(decoded.first?.id, reply.threadItemId)
    }

    // MARK: Thread-item id construction

    func testThreadItemIdMatchesGroupConstruction() {
        let message = Message(
            header: MessageHeader(version: 1, timestamp: 42, senderPubkey: twFill(0x0A, 32), recipientsPubkey: [], groupId: nil),
            payloadNonce: Data(), ephemeralPubkey: Data(), payloadCiphertext: Data(),
            keywraps: [], signature: Data(), sessionId: twFill(0x0B, 16), messageIndex: 7
        )
        XCTAssertEqual(message.threadItemId, "\(twFill(0x0B, 16).twHex):\(twFill(0x0A, 32).twHex):7:42")
        // Direct messages use the same fields (empty session, 0 index).
        var direct = message
        direct.sessionId = Data()
        direct.messageIndex = 0
        XCTAssertEqual(direct.threadItemId, ":\(twFill(0x0A, 32).twHex):0:42")
    }

    // MARK: Reaction record + digest + envelope

    func testReactionRecordRoundTrip() throws {
        let record = MessageReaction(
            targetId: "sess:sender:3:99", context: "group-1", emoji: "❤️",
            removed: false, updatedAt: 1_700_000_000,
            actorMemberPubkey: twFill(0x21, 32), actorDevicePubkey: twFill(0x22, 32),
            signature: twFill(0x23, 64)
        )
        XCTAssertEqual(try MessageReaction(decoding: record.encoded()), record)
        let removed = MessageReaction(
            targetId: "t", context: "c", emoji: "", removed: true, updatedAt: 5,
            actorMemberPubkey: twFill(0x21, 32), actorDevicePubkey: twFill(0x22, 32), signature: Data()
        )
        XCTAssertEqual(try MessageReaction(decoding: removed.encoded()), removed)
    }

    func testReactionDigestHandComputed() throws {
        let member = twFill(0x31, 32)
        let device = twFill(0x32, 32)
        var input = Data("TWREACT\0".utf8)
        func lp(_ s: String) {
            var len = UInt32(s.utf8.count).littleEndian
            input.append(Data(bytes: &len, count: 4))
            input.append(Data(s.utf8))
        }
        lp("target-1"); lp("ctx-1"); lp("👍")
        input.append(Data([0]))
        var ts = UInt64(1_700_000_000).littleEndian
        input.append(Data(bytes: &ts, count: 8))
        input.append(member); input.append(device)
        let expected = Data(SHA256.hash(data: input))
        XCTAssertEqual(
            try Digests.reactionDigest(targetId: "target-1", context: "ctx-1", emoji: "👍", removed: false, updatedAt: 1_700_000_000, actorMemberPubkey: member, actorDevicePubkey: device),
            expected
        )
    }

    func testReactionEnvelopeContract() throws {
        let member = try SodiumKit.signKeyPair(seed: twFill(0x41, 32))
        let device = try SodiumKit.signKeyPair(seed: twFill(0x42, 32))
        let identity = TinyWebIdentity(member: member, device: device)
        let bytes = try Reactions.buildReactionEnvelope(
            targetId: "t-1", context: "partner-hex", emoji: "😂", removed: false,
            identity: identity, now: 1_700_000_500
        )
        let envelope = try Envelope(decoding: bytes)
        XCTAssertEqual(envelope.header.contentType, 163)
        XCTAssertEqual(envelope.header.version, 1)
        XCTAssertEqual(envelope.header.schemaVersion, 1)
        XCTAssertEqual(envelope.header.timestamp, 1_700_000_500)
        XCTAssertEqual(envelope.header.senderPubkey, device.publicKey)
        XCTAssertTrue(envelope.header.recipientsPubkey.isEmpty)
        XCTAssertEqual(envelope.payloadNonce, Data(repeating: 0, count: 24))
        XCTAssertEqual(envelope.ephemeralPubkey, device.publicKey)
        XCTAssertTrue(envelope.keywraps.isEmpty)
        // Envelope signature verifies under the device key.
        let envDigest = try Digests.envelopeDigest(header: envelope.header, ciphertext: envelope.payloadCiphertext)
        XCTAssertTrue(SodiumKit.verifyDetached(signature: envelope.signature, message: envDigest, publicKey: device.publicKey))
        // Record round-trips and its TWREACT signature verifies.
        let record = try Reactions.reaction(inEnvelopeBytes: bytes)
        XCTAssertEqual(record.targetId, "t-1")
        XCTAssertEqual(record.emoji, "😂")
        XCTAssertFalse(record.removed)
        XCTAssertEqual(record.actorMemberPubkey, member.publicKey)
        XCTAssertEqual(record.actorDevicePubkey, device.publicKey)
        XCTAssertTrue(SodiumKit.verifyDetached(
            signature: record.signature, message: try Digests.reactionDigest(reaction: record), publicKey: device.publicKey
        ))
        // Removal carries empty emoji + removed=true.
        let removal = try Reactions.buildReactionEnvelope(
            targetId: "t-1", context: "partner-hex", emoji: "😂", removed: true,
            identity: identity, now: 1_700_000_600
        )
        let removedRecord = try Reactions.reaction(inEnvelopeBytes: removal)
        XCTAssertTrue(removedRecord.removed)
        XCTAssertEqual(removedRecord.emoji, "")
    }

    // MARK: Newest-wins resolution + badges

    private func reaction(_ target: String, _ actor: String, _ emoji: String, _ removed: Bool = false, _ at: UInt64) -> NodeReaction {
        NodeReaction(target_id: target, context: "ctx", emoji: emoji, removed: removed, actor_member_pubkey: actor, updated_at: at)
    }

    func testNewestWinsResolution() {
        let resolved = Reactions.resolve([
            reaction("t1", "alice", "👍", false, 100),
            reaction("t1", "alice", "❤️", false, 200), // newer wins
            reaction("t1", "bob", "👍", false, 150),
            reaction("t2", "alice", "👍", false, 100),
            reaction("t2", "alice", "", true, 300), // removal is newest
        ])
        XCTAssertEqual(resolved.count, 2)
        XCTAssertEqual(resolved.first { $0.target_id == "t1" && $0.actor_member_pubkey == "alice" }?.emoji, "❤️")
        XCTAssertNil(resolved.first { $0.target_id == "t2" })
        // Removed visible only when requested.
        let withRemoved = Reactions.resolve([
            reaction("t2", "alice", "👍", false, 100),
            reaction("t2", "alice", "", true, 300),
        ], includeRemoved: true)
        XCTAssertEqual(withRemoved.count, 1)
        XCTAssertTrue(withRemoved[0].removed)
        // Out-of-order arrival still resolves to the newest.
        let shuffled = Reactions.resolve([
            reaction("t1", "alice", "❤️", false, 200),
            reaction("t1", "alice", "👍", false, 100),
        ])
        XCTAssertEqual(shuffled.first?.emoji, "❤️")
    }

    func testBadgesGroupByEmojiWithCounts() {
        let resolved = Reactions.resolve([
            reaction("t1", "alice", "❤️", false, 100),
            reaction("t1", "bob", "❤️", false, 110),
            reaction("t1", "carol", "👍", false, 120),
            reaction("t2", "alice", "👎", false, 100),
        ])
        let badges = Reactions.badges(for: "t1", in: resolved, myMemberHex: "alice")
        XCTAssertEqual(badges.map(\.emoji), ["❤️", "👍"])
        XCTAssertEqual(badges.map(\.count), [2, 1])
        XCTAssertEqual(badges.first?.includesMine, true)
        XCTAssertEqual(badges.last?.includesMine, false)
        XCTAssertEqual(Reactions.myEmoji(for: "t1", in: resolved, myMemberHex: "bob"), "❤️")
        XCTAssertNil(Reactions.myEmoji(for: "t1", in: resolved, myMemberHex: "dave"))
        XCTAssertEqual(Reactions.pickerEmojis, ["❤️", "👍", "👎", "😂", "‼️", "❓"])
    }

    // MARK: Reaction picker layout (iMessage pill placement)

    func testPickerPillSitsAboveBubbleWithRoom() {
        let container = CGSize(width: 390, height: 700)
        let bubble = CGRect(x: 200, y: 300, width: 150, height: 50)
        let pill = ReactionPickerLayout.pillFrame(bubbleFrame: bubble, containerSize: container, isMine: true)
        XCTAssertEqual(pill.maxY, bubble.minY - ReactionPickerLayout.spacing)
        XCTAssertEqual(pill.maxX, bubble.maxX) // right-aligned for mine
        XCTAssertEqual(pill.width, ReactionPickerLayout.pillSize.width)
        XCTAssertFalse(ReactionPickerLayout.pillIsBelow(bubbleFrame: bubble))
    }

    func testPickerPillDropsBelowTopmostBubble() {
        let container = CGSize(width: 390, height: 700)
        let bubble = CGRect(x: 16, y: 20, width: 150, height: 50)
        XCTAssertTrue(ReactionPickerLayout.pillIsBelow(bubbleFrame: bubble))
        let pill = ReactionPickerLayout.pillFrame(bubbleFrame: bubble, containerSize: container, isMine: false)
        XCTAssertEqual(pill.minY, bubble.maxY + ReactionPickerLayout.spacing)
        XCTAssertEqual(pill.minX, bubble.minX) // left-aligned for theirs
        // Menu then sits below the (dropped) pill, not on top of it.
        let menu = ReactionPickerLayout.menuFrame(bubbleFrame: bubble, containerSize: container, isMine: false)
        XCTAssertEqual(menu.minY, pill.maxY + ReactionPickerLayout.spacing)
    }

    func testPickerMenuSitsBelowBubbleWhenPillAbove() {
        let container = CGSize(width: 390, height: 700)
        let bubble = CGRect(x: 200, y: 300, width: 150, height: 50)
        let menu = ReactionPickerLayout.menuFrame(bubbleFrame: bubble, containerSize: container, isMine: true)
        XCTAssertEqual(menu.minY, bubble.maxY + ReactionPickerLayout.spacing)
        XCTAssertEqual(menu.maxX, bubble.maxX)
    }

    func testPickerKeepsPillAndMenuWithinScreenMargins() {
        let container = CGSize(width: 390, height: 700)
        // Long bubble spanning almost the full width.
        let bubble = CGRect(x: 8, y: 300, width: 374, height: 80)
        for isMine in [true, false] {
            let pill = ReactionPickerLayout.pillFrame(bubbleFrame: bubble, containerSize: container, isMine: isMine)
            XCTAssertGreaterThanOrEqual(pill.minX, ReactionPickerLayout.horizontalMargin)
            XCTAssertLessThanOrEqual(pill.maxX, container.width - ReactionPickerLayout.horizontalMargin)
            let menu = ReactionPickerLayout.menuFrame(bubbleFrame: bubble, containerSize: container, isMine: isMine)
            XCTAssertGreaterThanOrEqual(menu.minX, ReactionPickerLayout.horizontalMargin)
            XCTAssertLessThanOrEqual(menu.maxX, container.width - ReactionPickerLayout.horizontalMargin)
        }
        // Mine bubble flush right / theirs flush left also clamp.
        let right = ReactionPickerLayout.pillFrame(
            bubbleFrame: CGRect(x: 240, y: 300, width: 150, height: 50), containerSize: container, isMine: true)
        XCTAssertLessThanOrEqual(right.maxX, container.width - ReactionPickerLayout.horizontalMargin)
        let left = ReactionPickerLayout.pillFrame(
            bubbleFrame: CGRect(x: 0, y: 300, width: 120, height: 50), containerSize: container, isMine: false)
        XCTAssertGreaterThanOrEqual(left.minX, ReactionPickerLayout.horizontalMargin)
    }

    // MARK: Composer reply state

    func testComposerReplyState() {
        var state = ComposerReplyState()
        XCTAssertFalse(state.isReplying)
        XCTAssertNil(state.replyToId)
        state.beginReply(to: "item-1", preview: "original text")
        XCTAssertTrue(state.isReplying)
        XCTAssertEqual(state.replyToId, "item-1")
        XCTAssertEqual(state.replyPreview, "original text")
        // Beginning a second reply replaces the first.
        state.beginReply(to: "item-2", preview: "other")
        XCTAssertEqual(state.replyToId, "item-2")
        state.cancelReply()
        XCTAssertFalse(state.isReplying)
        XCTAssertNil(state.replyPreview)
        state.beginReply(to: "item-3", preview: "third")
        state.clearAfterSend()
        XCTAssertFalse(state.isReplying)
        XCTAssertNil(state.replyToId)
    }
}

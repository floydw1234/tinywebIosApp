import XCTest
@testable import TinyWeb

/// Brief A2: decoder fixtures for all four monitoring replies,
/// the flag→record mapping, and the metadata-level rules.
final class MonitoringTests: XCTestCase {
    private let kid = String(repeating: "a", count: 64)
    private let peer = String(repeating: "b", count: 64)
    private let digest = String(repeating: "c", count: 64)
    private let groupHex = "abcd"

    private func recordJSON(id: Int, messageId: String, session: String?) -> String {
        let sessionField = session.map { "\"session_id\": \"\($0)\"," } ?? "\"session_id\": null,"
        return """
        {"id": \(id), "message_id": "\(messageId)", "group_id": "\(groupHex)",
         "sender_member_pubkey": "\(kid)", "sender_device_pubkey": null,
         "timestamp": 1764800000,
         "envelope": {"version": 1, "timestamp": 1764800000,
           "sender_pubkey": "\(kid)", "recipients_pubkey": ["\(peer)"],
           "group_id": "\(groupHex)", "payload_nonce": "00", "ephemeral_pubkey": "00",
           "payload_ciphertext": "00",
           "keywraps": [{"recipient_pubkey": "\(peer)", "key_nonce": "00", "wrapped_key": "00"}],
           "signature": "00", \(sessionField) "message_index": 0}}
        """
    }

    func testConversationsDecodesAndSorts() throws {
        let json = """
        {"member_pubkey": "\(kid)", "level": "recipients_and_times", "conversations": [
          {"group_id": "11", "kind": "dm", "counterparties": ["\(peer)"], "last_activity": 100, "message_count": 2},
          {"group_id": "22", "kind": "group", "counterparties": ["\(peer)"], "last_activity": 300, "message_count": 5}]}
        """
        let reply = try JSONDecoder().decode(MonitoringConversationsResponse.self, from: Data(json.utf8))
        XCTAssertEqual(reply.level, .recipientsTimes)
        XCTAssertEqual(reply.chats.map(\.chat), [.group("22"), .group("11")])
        XCTAssertEqual(reply.conversations[0].kind, .dm)
    }

    func testThreadDecodesNullSessionAndDevice() throws {
        let json = """
        {"member_pubkey": "\(kid)", "group_id": "\(groupHex)", "level": "full",
         "messages": [\(recordJSON(id: 7, messageId: digest, session: nil))]}
        """
        let reply = try JSONDecoder().decode(MonitoringThreadResponse.self, from: Data(json.utf8))
        XCTAssertEqual(reply.messages.count, 1)
        XCTAssertNil(reply.messages[0].envelope.sessionId)
        XCTAssertNil(reply.messages[0].senderDevicePubkey)
        XCTAssertEqual(reply.messages[0].messageId, digest)
        // Envelope converts to the existing Message wire type.
        let message = try reply.messages[0].envelope.makeMessage()
        XCTAssertTrue(message.sessionId.isEmpty)
        XCTAssertEqual(message.header.senderPubkey.twHex, kid)
    }

    func testMessagesFeedDecodesNewestFirst() throws {
        let json = """
        {"member_pubkey": "\(kid)", "level": "full", "messages": [
          \(recordJSON(id: 9, messageId: digest, session: "ee")),
          \(recordJSON(id: 8, messageId: digest, session: "ee"))]}
        """
        let reply = try JSONDecoder().decode(MonitoringMessagesResponse.self, from: Data(json.utf8))
        XCTAssertEqual(reply.messages.map(\.id), [9, 8])
        XCTAssertEqual(MonitoringLogic.newestRecordByChat(in: reply.messages)[.group(groupHex)]?.id, 9)
    }

    func testFlagsDecodeNumericAndHexMessageIds() throws {
        let json = """
        {"member_pubkey": "\(kid)", "level": "full", "flags": [
          {"flag_id": 17, "child_member": "\(kid)", "group_id": "\(groupHex)",
           "message_id": "\(digest)", "sender_member": "\(peer)",
           "category": "meet_up", "score": 0.42, "created_at": 1764800000},
          {"flag_id": "18", "child_member": "\(kid)", "group_id": null,
           "message_id": 12345, "sender_member": null,
           "category": "bullying", "score": 0.5, "created_at": 1764800001}]}
        """
        let reply = try JSONDecoder().decode(MonitoringFlagsResponse.self, from: Data(json.utf8))
        XCTAssertEqual(reply.flags.count, 2)
        XCTAssertTrue(reply.flags[0].canJumpToMessage)
        XCTAssertEqual(reply.flags[0].categoryDisplayName, "Meeting up")
        XCTAssertFalse(reply.flags[1].canJumpToMessage)
        XCTAssertEqual(reply.flags[1].messageId.stringValue, "12345")
    }

    func testFlagTargetFoundByMessageId() throws {
        let threadJSON = """
        {"member_pubkey": "\(kid)", "group_id": "\(groupHex)", "level": "full",
         "messages": [\(recordJSON(id: 7, messageId: digest, session: "ee"))]}
        """
        let thread = try JSONDecoder().decode(MonitoringThreadResponse.self, from: Data(threadJSON.utf8))
        let flag = MonitoringFlag(
            flagId: .number(17), childMember: kid, groupId: groupHex,
            messageId: .string(digest), senderMember: peer,
            category: "bullying", score: 0.42, createdAt: 1764800000)
        XCTAssertEqual(MonitoringLogic.targetRecord(for: flag, in: thread.messages)?.id, 7)
        let numericFlag = MonitoringFlag(
            flagId: .number(18), childMember: kid, groupId: groupHex,
            messageId: .number(999), senderMember: nil,
            category: "bullying", score: 0.5, createdAt: 1764800001)
        XCTAssertNil(MonitoringLogic.targetRecord(for: numericFlag, in: thread.messages))
    }

    func testMetadataLevelShowsNoContents() {
        XCTAssertFalse(MonitoringLogic.showsContents(at: .recipientsTimes))
        XCTAssertTrue(MonitoringLogic.showsContents(at: .full))
        XCTAssertEqual(MonitoringLogic.searchIndexLimit, 500)
    }

    func testSearchMatchesDecryptedTextOnly() throws {
        let json = """
        {"member_pubkey": "\(kid)", "level": "full", "messages": [
          \(recordJSON(id: 9, messageId: digest, session: "ee"))]}
        """
        let reply = try JSONDecoder().decode(MonitoringMessagesResponse.self, from: Data(json.utf8))
        XCTAssertEqual(MonitoringLogic.search(query: "hello", in: reply.messages, texts: [9: "Hello there"]).count, 1)
        XCTAssertTrue(MonitoringLogic.search(query: "hello", in: reply.messages, texts: [:]).isEmpty)
    }
}

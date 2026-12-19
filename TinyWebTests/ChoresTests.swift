import Foundation
import XCTest
@testable import TinyWeb

/// Chore chart (content types 181/182): payload JSON shapes,
/// the signed envelopes, and the `GET /chores` reply contract —
/// field names exactly as the box sends them, `chore_id` a
/// string in both the update payload and the reply.
final class ChoresTests: XCTestCase {

    override func setUp() {
        super.setUp()
        SodiumKit.initialize()
    }

    private func makeIdentity() throws -> TinyWebIdentity {
        let member = try SodiumKit.signKeyPair(seed: Data(repeating: 0x41, count: 32))
        let device = try SodiumKit.signKeyPair(seed: Data(repeating: 0x42, count: 32))
        return TinyWebIdentity(member: member, device: device)
    }

    // MARK: GET /chores reply decoding

    func testGetChoresDecodesExactFieldNames() async throws {
        let identity = try makeIdentity()
        let kid = String(repeating: "ab", count: 32)
        let creator = String(repeating: "cd", count: 32)
        var capturedPath: String?
        let client = TinyWebClient(
            configuration: TinyWebClientConfiguration(
                baseURL: URL(string: "https://node.test/api")!,
                apiKey: "unit-test-key"
            ),
            identity: identity,
            transport: { request in
                capturedPath = request.url?.path
                let json = "{\"chores\":[{\"chore_id\":\"7\",\"title\":\"Take out trash\","
                    + "\"kid_pubkey\":\"\(kid)\",\"repeat\":\"weekly\",\"state\":\"open\","
                    + "\"created_at\":1700000000,\"creator_pubkey\":\"\(creator)\"}],\"count\":1}"
                let body = Data(json.utf8)
                let response = HTTPURLResponse(
                    url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"]
                )!
                return (body, response)
            },
            now: { Date(timeIntervalSince1970: 1_700_000_000) }
        )
        let chores = try await client.getChores().rows
        XCTAssertTrue(capturedPath?.hasSuffix("/chores") == true)
        XCTAssertEqual(chores.count, 1)
        let chore = chores[0]
        // The id arrives as a string and stays one.
        XCTAssertEqual(chore.chore_id, "7")
        XCTAssertEqual(chore.title, "Take out trash")
        XCTAssertEqual(chore.kid_pubkey, kid)
        XCTAssertEqual(chore.repeatValue, "weekly")
        XCTAssertEqual(chore.repeatKind, .weekly)
        XCTAssertEqual(chore.state, "open")
        XCTAssertEqual(chore.stateLabel, "to do")
        XCTAssertEqual(chore.created_at, 1_700_000_000)
        XCTAssertEqual(chore.creator_pubkey, creator)
        XCTAssertEqual(chore.id, "7")
    }

    func testChoreReplyRejectsNumericChoreId() throws {
        // `chore_id` is a string on the wire; a number must not
        // quietly decode as one.
        let json = Data(
            #"{"chore_id":7,"title":"Take out trash","kid_pubkey":"ab","repeat":"none","state":"open","created_at":1,"creator_pubkey":"cd"}"#.utf8
        )
        XCTAssertThrowsError(try JSONDecoder().decode(NodeChore.self, from: json))
    }

    func testChoreStateLabelsArePlainWords() {
        func chore(state: String) -> NodeChore {
            NodeChore(
                chore_id: "1", title: "Tidy", kid_pubkey: "ab",
                repeatValue: "none", state: state)
        }
        XCTAssertEqual(chore(state: "open").stateLabel, "to do")
        XCTAssertEqual(
            chore(state: "awaiting_confirmation").stateLabel,
            "waiting for a parent to check")
        XCTAssertEqual(chore(state: "done").stateLabel, "done")
    }

    // MARK: Payload shapes

    func testDefinitionPayloadShape() throws {
        let kid = String(repeating: "AB", count: 32)
        let data = try Chores.encodeDefinitionPayload(
            title: "Take out trash", kidPubkeyHex: kid, repeatKind: .daily)
        XCTAssertEqual(
            String(data: data, encoding: .utf8),
            #"{"kid":"\#(kid.lowercased())","repeat":"daily","title":"Take out trash"}"#
        )
        let decoded = try Chores.decodeDefinitionPayload(data)
        XCTAssertEqual(decoded.title, "Take out trash")
        XCTAssertEqual(decoded.kid, kid.lowercased())
        XCTAssertEqual(decoded.repeatValue, "daily")
    }

    func testDefinitionPayloadRepeatSpellings() throws {
        let kid = String(repeating: "ab", count: 32)
        for (kind, wire) in [(ChoreRepeat.none, "none"), (.daily, "daily"), (.weekly, "weekly")] {
            let data = try Chores.encodeDefinitionPayload(
                title: "Tidy", kidPubkeyHex: kid, repeatKind: kind)
            let decoded = try Chores.decodeDefinitionPayload(data)
            XCTAssertEqual(decoded.repeatValue, wire)
        }
    }

    func testUpdatePayloadShapeHasStringChoreId() throws {
        let data = try Chores.encodeUpdatePayload(choreId: "42", action: .markDone)
        let json = String(data: data, encoding: .utf8)
        XCTAssertEqual(json, #"{"action":"mark_done","chore":"42"}"#)
        // The id is a JSON string, never a bare number.
        XCTAssertTrue(json?.contains(#""chore":"42""#) == true)
        XCTAssertFalse(json?.contains(#""chore":42"#) == true)
        let decoded = try Chores.decodeUpdatePayload(data)
        XCTAssertEqual(decoded.chore, "42")
        XCTAssertEqual(decoded.action, "mark_done")
    }

    func testUpdatePayloadActionSpellings() throws {
        let spellings: [(ChoreUpdateAction, String)] = [
            (.markDone, "mark_done"),
            (.confirm, "confirm"),
            (.reopen, "reopen"),
            (.delete, "delete"),
        ]
        for (action, wire) in spellings {
            let data = try Chores.encodeUpdatePayload(choreId: "3", action: action)
            let decoded = try Chores.decodeUpdatePayload(data)
            XCTAssertEqual(decoded.action, wire)
            XCTAssertEqual(decoded.chore, "3")
        }
    }

    // MARK: Envelopes

    func testDefinitionEnvelopeCarriesJsonPayloadAndType181() throws {
        let identity = try makeIdentity()
        let kid = String(repeating: "cd", count: 32)
        let bytes = try Chores.buildDefinitionEnvelope(
            title: "Feed the cat", kidPubkeyHex: kid, repeatKind: .weekly,
            identity: identity, now: 1_700_000_000)
        let envelope = try Envelope(decoding: bytes)
        XCTAssertEqual(envelope.header.contentType, TinyWebContentType.choreDefinition)
        XCTAssertEqual(envelope.header.contentType, 181)
        XCTAssertEqual(envelope.header.timestamp, 1_700_000_000)
        XCTAssertEqual(envelope.header.senderPubkey, identity.device.publicKey)
        XCTAssertTrue(envelope.header.recipientsPubkey.isEmpty)
        XCTAssertNil(envelope.header.groupId)
        XCTAssertTrue(envelope.keywraps.isEmpty)
        let payload = try Chores.definitionPayload(inEnvelopeBytes: bytes)
        XCTAssertEqual(payload.title, "Feed the cat")
        XCTAssertEqual(payload.kid, kid)
        XCTAssertEqual(payload.repeatValue, "weekly")
        XCTAssertTrue(Chores.verifyEnvelope(envelope))
    }

    func testUpdateEnvelopeCarriesJsonPayloadAndType182() throws {
        let identity = try makeIdentity()
        let bytes = try Chores.buildUpdateEnvelope(
            choreId: "9", action: .confirm,
            identity: identity, now: 1_700_000_000)
        let envelope = try Envelope(decoding: bytes)
        XCTAssertEqual(envelope.header.contentType, TinyWebContentType.choreUpdate)
        XCTAssertEqual(envelope.header.contentType, 182)
        XCTAssertEqual(envelope.header.senderPubkey, identity.device.publicKey)
        let payload = try Chores.updatePayload(inEnvelopeBytes: bytes)
        XCTAssertEqual(payload.chore, "9")
        XCTAssertEqual(payload.action, "confirm")
        XCTAssertTrue(Chores.verifyEnvelope(envelope))
        var tampered = envelope
        tampered.payloadCiphertext = Data("forged".utf8)
        XCTAssertFalse(Chores.verifyEnvelope(tampered))
    }
}

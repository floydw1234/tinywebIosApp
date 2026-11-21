import Foundation
import XCTest
@testable import TinyWeb

/// Game-room voice lobby (177/178): JSON payloads and client paths.
final class LobbyTests: XCTestCase {

    override func setUp() {
        super.setUp()
        SodiumKit.initialize()
    }

    func testPresencePayloadEncoding() throws {
        let data = try LobbyRecords.encodePayload(
            LobbyPresencePayload(room: "game-room", action: "join", ts: 1_700_000_000))
        XCTAssertEqual(
            String(data: data, encoding: .utf8),
            #"{"action":"join","room":"game-room","ts":1700000000}"#
        )
    }

    func testSignalPayloadEncoding() throws {
        let to = String(repeating: "aa", count: 32)
        let data = try LobbyRecords.encodePayload(
            LobbySignalPayload(room: "game-room", to: to, kind: "offer", data: "v=0", ts: 1))
        XCTAssertTrue(String(data: data, encoding: .utf8)?.contains(#""kind":"offer"#) == true)
    }

    func testPresenceEnvelopeIsType177() throws {
        let member = try SodiumKit.signKeyPair(seed: Data(repeating: 0x41, count: 32))
        let device = try SodiumKit.signKeyPair(seed: Data(repeating: 0x42, count: 32))
        let identity = TinyWebIdentity(member: member, device: device)
        let bytes = try LobbyRecords.buildPresenceEnvelope(action: "heartbeat", identity: identity)
        XCTAssertEqual(try Envelope(decoding: bytes).header.contentType, TinyWebContentType.lobbyPresence)
    }

    func testOffererByDeviceHex() {
        XCTAssertTrue(LobbyPairing.isOfferer(myDeviceHex: "aa", peerDeviceHex: "bb"))
        XCTAssertFalse(LobbyPairing.isOfferer(myDeviceHex: "cc", peerDeviceHex: "bb"))
    }

    func testLobbyPresenceClientPath() async throws {
        let member = try SodiumKit.signKeyPair(seed: Data(repeating: 0x11, count: 32))
        let device = try SodiumKit.signKeyPair(seed: Data(repeating: 0x22, count: 32))
        let identity = TinyWebIdentity(member: member, device: device)
        var captured: String?
        let client = TinyWebClient(
            configuration: TinyWebClientConfiguration(
                baseURL: URL(string: "https://node.test/api")!,
                apiKey: "unit-test-key"
            ),
            identity: identity,
            transport: { request in
                captured = request.url?.path
                let body = Data(
                    #"{"occupants":[{"member_pubkey":"mm","device_pubkey":"dd","joined_at":1,"last_seen":2}],"count":1}"#.utf8
                )
                let response = HTTPURLResponse(
                    url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"]
                )!
                return (body, response)
            },
            now: { Date(timeIntervalSince1970: 1_700_000_000) }
        )
        let occupants = try await client.getLobbyPresence()
        XCTAssertTrue(captured?.hasSuffix("/lobby/presence") == true)
        XCTAssertEqual(occupants.count, 1)
        XCTAssertEqual(occupants[0].member_pubkey, "mm")
    }
}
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
        let member = String(repeating: "11", count: 32)
        let device = String(repeating: "22", count: 32)
        let signature = String(repeating: "ab", count: 64)
        let data = try LobbyRecords.encodePayload(
            LobbyPresencePayload(
                room: "game-room", action: "join", ts: 1_700_000_000,
                actor_member_pubkey: member, actor_device_pubkey: device,
                signature: signature))
        XCTAssertEqual(
            String(data: data, encoding: .utf8),
            "{\"action\":\"join\",\"actor_device_pubkey\":\"\(device)\",\"actor_member_pubkey\":\"\(member)\",\"room\":\"game-room\",\"signature\":\"\(signature)\",\"ts\":1700000000}"
        )
    }

    func testSignalPayloadEncoding() throws {
        let to = String(repeating: "aa", count: 32)
        let fromMember = String(repeating: "11", count: 32)
        let fromDevice = String(repeating: "22", count: 32)
        let toMember = String(repeating: "33", count: 32)
        let signature = String(repeating: "cd", count: 64)
        let data = try LobbyRecords.encodePayload(
            LobbySignalPayload(
                room: "game-room", to: to, kind: "offer", data: "v=0", ts: 1,
                from_member_pubkey: fromMember, from_device_pubkey: fromDevice,
                to_member_pubkey: toMember, signature: signature))
        XCTAssertEqual(
            String(data: data, encoding: .utf8),
            "{\"data\":\"v=0\",\"from_device_pubkey\":\"\(fromDevice)\",\"from_member_pubkey\":\"\(fromMember)\",\"kind\":\"offer\",\"room\":\"game-room\",\"signature\":\"\(signature)\",\"to\":\"\(to)\",\"to_member_pubkey\":\"\(toMember)\",\"ts\":1}"
        )
    }

    // MARK: Digest known-answer vectors
    //
    // No hex vectors exist in lobby.rs's tests (they build with
    // random keys), so these are computed strictly from the
    // lobby.rs digest spec: SHA256(domain || lp(room) || ... )
    // with lp = u32le length + UTF-8 bytes.

    func testLobbyPresenceDigestKnownAnswer() throws {
        let digest = try Digests.lobbyPresenceDigest(
            room: "game-room", action: "join", ts: 1_700_000_000,
            actorMemberPubkey: Data(repeating: 0x11, count: 32),
            actorDevicePubkey: Data(repeating: 0x22, count: 32))
        XCTAssertEqual(digest.twHex, "8a7be75959098662438ebcdd95ff45b3d28c4eb947f79656b98f83c00de47a71")
    }

    func testLobbySignalDigestKnownAnswer() throws {
        let digest = try Digests.lobbySignalDigest(
            room: "game-room",
            toDevicePubkey: Data(repeating: 0x33, count: 32),
            toMemberPubkey: Data(repeating: 0x44, count: 32),
            kind: "offer", data: "v=0", ts: 1_700_000_001,
            fromMemberPubkey: Data(repeating: 0x11, count: 32),
            fromDevicePubkey: Data(repeating: 0x22, count: 32))
        XCTAssertEqual(digest.twHex, "6ba2171a5399d44c3d145c3d0d9b9ddf0e11f147422be64c2f5c183d87c79e20")
    }

    func testLobbySignalDigestEmptyDataKnownAnswer() throws {
        let digest = try Digests.lobbySignalDigest(
            room: "game-room",
            toDevicePubkey: Data(repeating: 0xAA, count: 32),
            toMemberPubkey: Data(repeating: 0xBB, count: 32),
            kind: "ice", data: "", ts: 42,
            fromMemberPubkey: Data(repeating: 0xCC, count: 32),
            fromDevicePubkey: Data(repeating: 0xDD, count: 32))
        XCTAssertEqual(digest.twHex, "50c649d06e71549b227275c8b9fc116e374ff06e639fa7c64e8029eaeb5f7e94")
    }

    func testLobbyDigestsRejectShortPubkeys() {
        XCTAssertThrowsError(try Digests.lobbyPresenceDigest(
            room: "game-room", action: "join", ts: 1,
            actorMemberPubkey: Data(repeating: 0x11, count: 31),
            actorDevicePubkey: Data(repeating: 0x22, count: 32)))
        XCTAssertThrowsError(try Digests.lobbySignalDigest(
            room: "game-room",
            toDevicePubkey: Data(repeating: 0x33, count: 32),
            toMemberPubkey: Data(repeating: 0x44, count: 16),
            kind: "offer", data: "", ts: 1,
            fromMemberPubkey: Data(repeating: 0x11, count: 32),
            fromDevicePubkey: Data(repeating: 0x22, count: 32)))
    }

    func testBuiltPresenceEnvelopeHasExactlySixPayloadFields() throws {
        let member = try SodiumKit.signKeyPair(seed: Data(repeating: 0x41, count: 32))
        let device = try SodiumKit.signKeyPair(seed: Data(repeating: 0x42, count: 32))
        let identity = TinyWebIdentity(member: member, device: device)
        let now: UInt64 = 1_700_000_000
        let bytes = try LobbyRecords.buildPresenceEnvelope(
            action: "join", identity: identity, now: now)
        let envelope = try Envelope(decoding: bytes)
        XCTAssertEqual(envelope.header.contentType, TinyWebContentType.lobbyPresence)
        XCTAssertEqual(envelope.header.senderPubkey, device.publicKey)
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: envelope.payloadCiphertext) as? [String: Any])
        XCTAssertEqual(
            Set(object.keys),
            ["room", "action", "ts", "actor_member_pubkey", "actor_device_pubkey", "signature"])
        let payload = try LobbyRecords.presencePayload(inEnvelopeBytes: bytes)
        XCTAssertEqual(payload.room, "game-room")
        XCTAssertEqual(payload.action, "join")
        XCTAssertEqual(payload.ts, now)
        XCTAssertEqual(payload.actor_member_pubkey, identity.memberPubkeyHex)
        XCTAssertEqual(payload.actor_device_pubkey, identity.devicePubkeyHex)
        XCTAssertEqual(payload.actor_member_pubkey.count, 64)
        XCTAssertEqual(payload.signature.count, 128)
        let digest = try Digests.lobbyPresenceDigest(
            room: payload.room, action: payload.action, ts: payload.ts,
            actorMemberPubkey: try TinyWebHex.decode(payload.actor_member_pubkey),
            actorDevicePubkey: try TinyWebHex.decode(payload.actor_device_pubkey))
        XCTAssertTrue(SodiumKit.verifyDetached(
            signature: try TinyWebHex.decode(payload.signature),
            message: digest, publicKey: device.publicKey))
    }

    func testBuiltSignalEnvelopeHasExactlyNinePayloadFields() throws {
        let member = try SodiumKit.signKeyPair(seed: Data(repeating: 0x41, count: 32))
        let device = try SodiumKit.signKeyPair(seed: Data(repeating: 0x42, count: 32))
        let identity = TinyWebIdentity(member: member, device: device)
        let toDevice = String(repeating: "33", count: 32)
        let toMember = String(repeating: "44", count: 32)
        let now: UInt64 = 1_700_000_001
        let bytes = try LobbyRecords.buildSignalEnvelope(
            toDeviceHex: toDevice, toMemberHex: toMember,
            kind: "offer", data: "v=0", identity: identity, now: now)
        let envelope = try Envelope(decoding: bytes)
        XCTAssertEqual(envelope.header.contentType, TinyWebContentType.lobbySignal)
        XCTAssertEqual(envelope.header.senderPubkey, device.publicKey)
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: envelope.payloadCiphertext) as? [String: Any])
        XCTAssertEqual(
            Set(object.keys),
            ["room", "to", "kind", "data", "ts", "from_member_pubkey", "from_device_pubkey", "to_member_pubkey", "signature"])
        let payload = try LobbyRecords.signalPayload(inEnvelopeBytes: bytes)
        XCTAssertEqual(payload.room, "game-room")
        XCTAssertEqual(payload.to, toDevice)
        XCTAssertEqual(payload.kind, "offer")
        XCTAssertEqual(payload.data, "v=0")
        XCTAssertEqual(payload.ts, now)
        XCTAssertEqual(payload.from_member_pubkey, identity.memberPubkeyHex)
        XCTAssertEqual(payload.from_device_pubkey, identity.devicePubkeyHex)
        XCTAssertEqual(payload.to_member_pubkey, toMember)
        XCTAssertEqual(payload.signature.count, 128)
        let digest = try Digests.lobbySignalDigest(
            room: payload.room,
            toDevicePubkey: try TinyWebHex.decode(payload.to),
            toMemberPubkey: try TinyWebHex.decode(payload.to_member_pubkey),
            kind: payload.kind, data: payload.data, ts: payload.ts,
            fromMemberPubkey: try TinyWebHex.decode(payload.from_member_pubkey),
            fromDevicePubkey: try TinyWebHex.decode(payload.from_device_pubkey))
        XCTAssertTrue(SodiumKit.verifyDetached(
            signature: try TinyWebHex.decode(payload.signature),
            message: digest, publicKey: device.publicKey))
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
                // Box shape: handle_lobby_presence returns
                // {"room":…,"members":[{member_pubkey,device_pubkey,action,ts}],"count":…}.
                let body = Data(
                    #"{"room":"game-room","members":[{"member_pubkey":"mm","device_pubkey":"dd","action":"join","ts":1700000002}],"count":1}"#.utf8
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
        XCTAssertEqual(occupants[0].action, "join")
        XCTAssertEqual(occupants[0].last_seen, 1_700_000_002)
    }

    // MARK: Lobby audio session (speaker default, lobby-only)

    func testLobbyAudioSessionConfigDefaultsToSpeaker() {
        let config = CallAudioSessionConfig.forLobby()
        XCTAssertEqual(config.category, .playAndRecord)
        XCTAssertEqual(config.mode, .voiceChat)
        XCTAssertTrue(config.options.contains(.allowBluetooth))
        XCTAssertTrue(config.options.contains(.defaultToSpeaker))
    }

    func testLobbyAudioSessionConfigDoesNotChangeVoiceCallDefault() {
        // The lobby speaker default must not leak into 1:1 calls:
        // a voice call keeps the handset default, video keeps
        // its existing speaker default.
        let voice = CallAudioSessionConfig.forCall(video: false)
        XCTAssertFalse(voice.options.contains(.defaultToSpeaker))
        XCTAssertFalse(CallAudioSessionConfig.forLobby() == voice)
        let video = CallAudioSessionConfig.forCall(video: true)
        XCTAssertTrue(video.options.contains(.defaultToSpeaker))
        XCTAssertEqual(CallAudioSessionConfig.forLobby().mode, .voiceChat)
        XCTAssertNotEqual(CallAudioSessionConfig.forLobby().mode, video.mode)
    }

    func testLobbyOccupantMapsBoxTsToLastSeen() throws {
        let occupant = try JSONDecoder().decode(NodeLobbyOccupant.self, from: Data(#"{"member_pubkey":"mm","device_pubkey":"dd","action":"heartbeat","ts":42}"#.utf8))
        XCTAssertEqual(occupant.last_seen, 42)
        XCTAssertEqual(occupant.action, "heartbeat")
    }
}
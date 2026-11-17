import XCTest
import CryptoKit
@testable import TinyWeb

/// Watch Together (types 169-171): TWTV/TWSEAT/TWCHAT digests
/// byte-for-byte, record round-trips, envelope contracts, live
/// position, remote-holder/drift helpers, shared stamper, and
/// client fetch/submit shapes with stub transport only.
final class TVTests: XCTestCase {

    override func setUp() {
        super.setUp()
        SodiumKit.initialize()
    }

    private func identity() throws -> (identity: TinyWebIdentity, member: TWSignKeyPair, device: TWSignKeyPair) {
        let member = try SodiumKit.signKeyPair(seed: twFill(0x81, 32))
        let device = try SodiumKit.signKeyPair(seed: twFill(0x82, 32))
        return (TinyWebIdentity(member: member, device: device), member, device)
    }

    private func lp(_ bytes: Data) -> Data {
        var out = Data()
        var len = UInt32(bytes.count).littleEndian
        out.append(Data(bytes: &len, count: 4))
        out.append(bytes)
        return out
    }

    private func u64(_ v: UInt64) -> Data {
        var x = v.littleEndian
        return Data(bytes: &x, count: 8)
    }

    // MARK: Digests (hand-computed independently)

    func testTVStateDigestHandComputed() {
        let item = twFill(0x11, 16), session = twFill(0x22, 16)
        let rm = twFill(0x31, 32), rd = twFill(0x32, 32)
        let am = twFill(0x41, 32), ad = twFill(0x42, 32)
        var input = Data("TWTV".utf8); input.append(0)
        input.append(item)
        input.append(lp(Data("playing".utf8)))
        input.append(u64(120)); input.append(u64(1_700_000_000))
        input.append(rm); input.append(rd); input.append(session)
        input.append(u64(1_700_000_100)); input.append(am); input.append(ad)
        let expected = Data(SHA256.hash(data: input))
        XCTAssertEqual(Digests.tvStateDigest(
            itemId: item, status: "playing", positionSeconds: 120, stampedAt: 1_700_000_000,
            remoteMemberPubkey: rm, remoteDevicePubkey: rd, sessionId: session,
            updatedAt: 1_700_000_100, actorMemberPubkey: am, actorDevicePubkey: ad), expected)
        // Off state: empty item still digests (zero raw bytes for item/session fields kept as given).
        var off = Data("TWTV".utf8); off.append(0)
        off.append(Data()); off.append(lp(Data("off".utf8)))
        off.append(u64(0)); off.append(u64(0)); off.append(Data()); off.append(Data()); off.append(Data())
        off.append(u64(5)); off.append(am); off.append(ad)
        XCTAssertEqual(Digests.tvStateDigest(
            itemId: Data(), status: "off", positionSeconds: 0, stampedAt: 0,
            remoteMemberPubkey: Data(), remoteDevicePubkey: Data(), sessionId: Data(),
            updatedAt: 5, actorMemberPubkey: am, actorDevicePubkey: ad),
            Data(SHA256.hash(data: off)))
    }

    func testCouchSeatDigestHandComputed() {
        let session = twFill(0x22, 16), m = twFill(0x41, 32), d = twFill(0x42, 32)
        var input = Data("TWSEAT".utf8); input.append(0)
        input.append(session); input.append(Data([1])); input.append(u64(99)); input.append(m); input.append(d)
        XCTAssertEqual(Digests.couchSeatDigest(sessionId: session, seated: true, updatedAt: 99, actorMemberPubkey: m, actorDevicePubkey: d),
                       Data(SHA256.hash(data: input)))
        var off = input; off[7 + 16] = 0 // domain(7) + session(16) -> seated byte
        XCTAssertEqual(Digests.couchSeatDigest(sessionId: session, seated: false, updatedAt: 99, actorMemberPubkey: m, actorDevicePubkey: d),
                       Data(SHA256.hash(data: off)))
    }

    func testCouchChatDigestHandComputed() {
        let session = twFill(0x22, 16), msg = twFill(0x33, 16)
        let m = twFill(0x41, 32), d = twFill(0x42, 32)
        var input = Data("TWCHAT".utf8); input.append(0)
        input.append(session); input.append(msg)
        input.append(lp(Data("text".utf8))); input.append(lp(Data("hello couch".utf8)))
        input.append(u64(123)); input.append(m); input.append(d)
        XCTAssertEqual(Digests.couchChatDigest(sessionId: session, messageId: msg, kind: "text", text: "hello couch", createdAt: 123, actorMemberPubkey: m, actorDevicePubkey: d),
                       Data(SHA256.hash(data: input)))
    }

    // MARK: Record round-trips

    func testTVRecordsRoundTrip() throws {
        let state = TvState(itemId: twFill(0x11, 16), status: "paused", positionSeconds: 42, stampedAt: 100,
                            remoteMemberPubkey: twFill(0x31, 32), remoteDevicePubkey: twFill(0x32, 32),
                            sessionId: twFill(0x22, 16), updatedAt: 101,
                            actorMemberPubkey: twFill(0x41, 32), actorDevicePubkey: twFill(0x42, 32), signature: twFill(0x55, 64))
        XCTAssertEqual(try TvState(decoding: state.encoded()), state)
        let off = TvState(status: "off")
        XCTAssertEqual(try TvState(decoding: off.encoded()), off)
        let seat = CouchSeat(sessionId: twFill(0x22, 16), seated: true, updatedAt: 7,
                             actorMemberPubkey: twFill(0x41, 32), actorDevicePubkey: twFill(0x42, 32), signature: twFill(0x55, 64))
        XCTAssertEqual(try CouchSeat(decoding: seat.encoded()), seat)
        let chat = CouchChat(sessionId: twFill(0x22, 16), messageId: twFill(0x33, 16), kind: "remote_request",
                             text: "", createdAt: 9, actorMemberPubkey: twFill(0x41, 32),
                             actorDevicePubkey: twFill(0x42, 32), signature: twFill(0x55, 64))
        XCTAssertEqual(try CouchChat(decoding: chat.encoded()), chat)
    }

    // MARK: Envelopes

    func testTVEnvelopesContractAndSignatures() throws {
        let (identity, member, device) = try identity()
        let stateBytes = try TV.buildTVStateEnvelope(
            itemId: twFill(0x11, 16), status: "playing", positionSeconds: 10, stampedAt: 1000,
            remoteMemberPubkey: member.publicKey, remoteDevicePubkey: device.publicKey,
            sessionId: twFill(0x22, 16), identity: identity, updatedAt: 1001)
        let env = try Envelope(decoding: stateBytes)
        XCTAssertEqual(env.header.contentType, 169)
        XCTAssertEqual(env.header.timestamp, 1001)
        XCTAssertEqual(env.header.senderPubkey, device.publicKey)
        XCTAssertEqual(env.payloadNonce, Data(repeating: 0, count: 24))
        XCTAssertEqual(env.ephemeralPubkey, device.publicKey)
        let record = try TV.state(inEnvelopeBytes: stateBytes)
        XCTAssertEqual(record.status, "playing")
        XCTAssertTrue(SodiumKit.verifyDetached(signature: record.signature, message: Digests.tvStateDigest(state: record), publicKey: device.publicKey))

        let seatBytes = try TV.buildSeatEnvelope(sessionId: twFill(0x22, 16), seated: true, identity: identity, updatedAt: 1002)
        XCTAssertEqual(try Envelope(decoding: seatBytes).header.contentType, 170)
        XCTAssertEqual(try Envelope(decoding: seatBytes).header.timestamp, 1002)
        let seat = try TV.seat(inEnvelopeBytes: seatBytes)
        XCTAssertTrue(seat.seated)
        XCTAssertTrue(SodiumKit.verifyDetached(signature: seat.signature, message: Digests.couchSeatDigest(seat: seat), publicKey: device.publicKey))

        let chatBytes = try TV.buildChatEnvelope(sessionId: twFill(0x22, 16), messageId: twFill(0x33, 16),
                                                 kind: "text", text: "hi", identity: identity, createdAt: 1003)
        XCTAssertEqual(try Envelope(decoding: chatBytes).header.contentType, 171)
        XCTAssertEqual(try Envelope(decoding: chatBytes).header.timestamp, 1003)
        let chat = try TV.chat(inEnvelopeBytes: chatBytes)
        XCTAssertEqual(chat.text, "hi")
        XCTAssertTrue(SodiumKit.verifyDetached(signature: chat.signature, message: Digests.couchChatDigest(chat: chat), publicKey: device.publicKey))
        // 500-char cap
        let long = try TV.chat(inEnvelopeBytes: TV.buildChatEnvelope(
            sessionId: twFill(0x22, 16), messageId: twFill(0x33, 16), kind: "text",
            text: String(repeating: "a", count: 600), identity: identity, createdAt: 1004))
        XCTAssertEqual(long.text.count, 500)
    }

    // MARK: Live position

    func testLivePosition() {
        let playing = NodeTVState(item_id: "aa", status: "playing", position_seconds: 100, stamped_at: 1000, session_id: "s", updated_at: 1000)
        XCTAssertEqual(TV.livePositionSeconds(state: playing, now: 1000), 100)
        XCTAssertEqual(TV.livePositionSeconds(state: playing, now: 1065), 165)
        XCTAssertEqual(TV.livePositionSeconds(state: playing, now: 900), 100) // skew clamps
        var paused = playing; paused.status = "paused"
        XCTAssertEqual(TV.livePositionSeconds(state: paused, now: 2000), 100)
        var off = playing; off.status = "off"; off.position_seconds = 0
        XCTAssertEqual(TV.livePositionSeconds(state: off, now: 2000), 0)
        XCTAssertEqual(TV.livePositionSeconds(status: "playing", positionSeconds: 5, stampedAt: 10, now: 25), 20)
    }

    func testRemoteHolderAndDriftHelpers() {
        let state = NodeTVState(item_id: "aa", status: "playing", remote_member_pubkey: "mm", remote_device_pubkey: "dd", session_id: "s", updated_at: 5)
        XCTAssertTrue(TV.holdsRemote(state: state, memberHex: "mm", deviceHex: "dd"))
        XCTAssertFalse(TV.holdsRemote(state: state, memberHex: "mm", deviceHex: "xx"))
        XCTAssertFalse(TV.holdsRemote(state: state, memberHex: "xx", deviceHex: "dd"))
        XCTAssertFalse(TV.holdsRemote(state: nil, memberHex: "mm", deviceHex: "dd"))
        XCTAssertTrue(TV.isOff(nil)); XCTAssertTrue(TV.isOff(.off))
        XCTAssertFalse(TV.isOff(state))
        XCTAssertTrue(TV.isNewerVersion(state, than: nil))
        XCTAssertFalse(TV.isNewerVersion(state, than: state))
        var newer = state; newer.updated_at = 6
        XCTAssertTrue(TV.isNewerVersion(newer, than: state))
        XCTAssertFalse(TV.driftExceedsTolerance(playerSeconds: 100, liveSeconds: 102))
        XCTAssertTrue(TV.driftExceedsTolerance(playerSeconds: 100, liveSeconds: 103))
        XCTAssertTrue(TV.driftExceedsTolerance(playerSeconds: .nan, liveSeconds: 1))
        XCTAssertEqual(TV.chatDisplayText(kind: "remote_request", text: "", senderName: "Sam"), "Sam asked for the remote")
        XCTAssertEqual(TV.chatDisplayText(kind: "text", text: "hi", senderName: "Sam"), "hi")
    }

    func testMonotonicStamperSharedAcrossTypes() {
        var s = MonotonicStamper()
        XCTAssertEqual(s.next(now: 100), 100)
        XCTAssertEqual(s.next(now: 100), 101)
        XCTAssertEqual(s.next(now: 50), 102)
        var alias = WatchProgressStamper()
        XCTAssertEqual(alias.next(now: 7), 7)
    }

    // MARK: Client contract

    private func stubClient(handler: @escaping (URLRequest) -> (Int, Data)) -> TinyWebClient {
        TinyWebClient(
            configuration: TinyWebClientConfiguration(baseURL: URL(string: "https://node.test/api")!, apiKey: "k"),
            transport: { request in
                let (status, body) = handler(request)
                return (body, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!)
            },
            now: { Date(timeIntervalSince1970: 1_700_000_000) }
        )
    }

    func testGetTVStateCouchAndChatParse() async throws {
        let (identity, _, _) = try identity()
        var paths: [String] = []
        let client = stubClient { req in
            paths.append((req.url?.path ?? "") + "?" + (req.url?.query ?? ""))
            switch req.url?.path {
            case "/api/watch/tv":
                return (200, Data(#"{"item_id":"aa11","status":"playing","position_seconds":100,"stamped_at":1000,"remote_member_pubkey":"mm","remote_device_pubkey":"dd","session_id":"ss","updated_at":1001,"actor_member_pubkey":"mm","actor_device_pubkey":"dd"}"#.utf8))
            case "/api/watch/couch":
                return (200, Data(#"{"seats":[{"member_pubkey":"mm","updated_at":99}],"count":1}"#.utf8))
            case "/api/watch/chat":
                return (200, Data(#"{"lines":[{"message_id":"m1","member_pubkey":"mm","kind":"text","text":"hi","created_at":5}],"count":1}"#.utf8))
            default: return (404, Data(#"{"error":"no"}"#.utf8))
            }
        }.withIdentity(identity)
        let state = try await client.getTVState()
        XCTAssertEqual(state.status, "playing"); XCTAssertEqual(state.item_id, "aa11")
        XCTAssertEqual(TV.livePositionSeconds(state: state, now: 1010), 110)
        let seats = try await client.getCouch()
        XCTAssertEqual(seats, [NodeCouchSeat(member_pubkey: "mm", updated_at: 99)])
        let lines = try await client.getCouchChat(session: "ss", since: 4)
        XCTAssertEqual(lines, [NodeCouchChatLine(message_id: "m1", member_pubkey: "mm", kind: "text", text: "hi", created_at: 5)])
        XCTAssertEqual(paths, ["/api/watch/tv?", "/api/watch/couch?", "/api/watch/chat?session=ss&since=4"])
    }

    func testGetTVStateOffDefaults() async throws {
        let (identity, _, _) = try identity()
        let client = stubClient { _ in (200, Data(#"{"item_id":"","status":"off","position_seconds":0,"stamped_at":0,"remote_member_pubkey":"","remote_device_pubkey":"","session_id":"","updated_at":0}"#.utf8)) }.withIdentity(identity)
        let state = try await client.getTVState()
        XCTAssertTrue(TV.isOff(state))
    }

    func testSubmitTVTypesGoToContentSubmit() async throws {
        let (identity, _, _) = try identity()
        var types: [UInt32] = []
        let client = stubClient { req in
            if let body = req.httpBody, let env = try? Envelope(decoding: body) { types.append(env.header.contentType) }
            return (200, Data("ok".utf8))
        }.withIdentity(identity)
        _ = try await client.submitTVState(TV.buildTVStateEnvelope(itemId: twFill(0x11, 16), status: "playing", positionSeconds: 0, stampedAt: 1, remoteMemberPubkey: twFill(0x31, 32), remoteDevicePubkey: twFill(0x32, 32), sessionId: twFill(0x22, 16), identity: identity, updatedAt: 2))
        _ = try await client.submitSeat(TV.buildSeatEnvelope(sessionId: twFill(0x22, 16), seated: true, identity: identity, updatedAt: 3))
        _ = try await client.submitChatLine(TV.buildChatEnvelope(sessionId: twFill(0x22, 16), messageId: twFill(0x33, 16), kind: "text", text: "x", identity: identity, createdAt: 4))
        XCTAssertEqual(types, [169, 170, 171])
    }

    func testTVForbiddenSurfacesPlainServerMessage() async throws {
        let (identity, _, _) = try identity()
        let client = stubClient { _ in (403, Data(#"{"error":"not the remote holder"}"#.utf8)) }.withIdentity(identity)
        do {
            _ = try await client.submitTVState(Data())
            XCTFail("expected throw")
        } catch let error as TinyWebClientError {
            XCTAssertEqual(error.status, 403)
            XCTAssertEqual(error.message, "not the remote holder")
        }
    }
}

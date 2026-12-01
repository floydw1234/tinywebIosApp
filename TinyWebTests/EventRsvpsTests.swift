import Foundation
import XCTest
@testable import TinyWeb

/// Event RSVPs (content type 180): payload and envelope contract,
/// `GET /events/rsvps` decoding, and latest-per-member folding.
final class EventRsvpsTests: XCTestCase {

    override func setUp() {
        super.setUp()
        SodiumKit.initialize()
    }

    private let eventHex = String(repeating: "ab", count: 16)
    private let aliceHex = String(repeating: "aa", count: 32)
    private let bobHex = String(repeating: "bb", count: 32)

    func testPayloadEncodingIsExactlyEventAndStatus() throws {
        let data = try EventRsvps.encodePayload(eventIdHex: eventHex.uppercased(), status: "yes")
        XCTAssertEqual(
            String(data: data, encoding: .utf8),
            #"{"event":"\#(eventHex)","status":"yes"}"#
        )
        let decoded = try EventRsvps.decodePayload(data)
        XCTAssertEqual(decoded.event, eventHex)
        XCTAssertEqual(decoded.status, "yes")
    }

    func testEnvelopeCarriesJsonPayloadAndType180() throws {
        let member = try SodiumKit.signKeyPair(seed: Data(repeating: 0x41, count: 32))
        let device = try SodiumKit.signKeyPair(seed: Data(repeating: 0x42, count: 32))
        let identity = TinyWebIdentity(member: member, device: device)
        let bytes = try EventRsvps.buildEnvelope(
            eventIdHex: eventHex, status: "no", identity: identity, now: 1_700_000_000)
        let envelope = try Envelope(decoding: bytes)
        XCTAssertEqual(envelope.header.contentType, TinyWebContentType.eventRsvp)
        XCTAssertEqual(TinyWebContentType.eventRsvp, 180)
        XCTAssertEqual(envelope.header.timestamp, 1_700_000_000)
        XCTAssertEqual(envelope.header.senderPubkey, device.publicKey)
        let payload = try EventRsvps.payload(inEnvelopeBytes: bytes)
        XCTAssertEqual(payload.event, eventHex)
        XCTAssertEqual(payload.status, "no")
    }

    /// Box contract: `GET /events/rsvps?event=<hex>` returns
    /// `{"rsvps":[{"event","status","member_pubkey","device_pubkey","updated_at"}],"count":n}`.
    func testGetEventRsvpsDecodesSampleResponse() async throws {
        let member = try SodiumKit.signKeyPair(seed: Data(repeating: 0x11, count: 32))
        let device = try SodiumKit.signKeyPair(seed: Data(repeating: 0x22, count: 32))
        let identity = TinyWebIdentity(member: member, device: device)
        var capturedPath: String?
        var capturedQuery: String?
        let client = TinyWebClient(
            configuration: TinyWebClientConfiguration(
                baseURL: URL(string: "https://node.test/api")!,
                apiKey: "unit-test-key"
            ),
            identity: identity,
            transport: { request in
                capturedPath = request.url?.path
                capturedQuery = request.url?.query
                let body = Data(
                    #"{"rsvps":[{"event":"\#(self.eventHex)","status":"yes","member_pubkey":"\#(self.aliceHex)","device_pubkey":"\#(self.bobHex)","updated_at":1700000100}],"count":1}"#.utf8
                )
                let response = HTTPURLResponse(
                    url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"]
                )!
                return (body, response)
            },
            now: { Date(timeIntervalSince1970: 1_700_000_000) }
        )
        let rsvps = try await client.getEventRsvps(eventIdHex: eventHex)
        XCTAssertTrue(capturedPath?.hasSuffix("/events/rsvps") == true)
        XCTAssertEqual(capturedQuery, "event=\(eventHex)")
        XCTAssertEqual(rsvps.count, 1)
        XCTAssertEqual(rsvps[0].event, eventHex)
        XCTAssertEqual(rsvps[0].status, "yes")
        XCTAssertEqual(rsvps[0].member_pubkey, aliceHex)
        XCTAssertEqual(rsvps[0].device_pubkey, bobHex)
        XCTAssertEqual(rsvps[0].updated_at, 1_700_000_100)
    }

    func testSubmitEventRsvpPostsEnvelopeToContentSubmit() async throws {
        let member = try SodiumKit.signKeyPair(seed: Data(repeating: 0x31, count: 32))
        let device = try SodiumKit.signKeyPair(seed: Data(repeating: 0x32, count: 32))
        let identity = TinyWebIdentity(member: member, device: device)
        let bytes = try EventRsvps.buildEnvelope(
            eventIdHex: eventHex, status: "yes", identity: identity, now: 1_700_000_000)
        var capturedPath: String?
        var capturedBody: Data?
        let client = TinyWebClient(
            configuration: TinyWebClientConfiguration(
                baseURL: URL(string: "https://node.test/api")!,
                apiKey: "unit-test-key"
            ),
            identity: identity,
            transport: { request in
                capturedPath = request.url?.path
                capturedBody = request.httpBody
                return (Data("ok".utf8), HTTPURLResponse(
                    url: request.url!, statusCode: 202, httpVersion: "HTTP/1.1",
                    headerFields: [:])!)
            },
            now: { Date(timeIntervalSince1970: 1_700_000_000) }
        )
        try await client.submitEventRsvp(bytes)
        XCTAssertTrue(capturedPath?.hasSuffix("/content/submit") == true)
        let posted = try Envelope(decoding: XCTUnwrap(capturedBody))
        XCTAssertEqual(posted.header.contentType, 180)
        let payload = try EventRsvps.payload(inEnvelopeBytes: XCTUnwrap(capturedBody))
        XCTAssertEqual(payload.event, eventHex)
        XCTAssertEqual(payload.status, "yes")
    }

    func testResolveFoldsLatestPerMemberRegardlessOfOrder() {
        // Newest row for Alice comes first; row order must not matter.
        let rows = [
            NodeEventRsvp(event: eventHex, status: "no", member_pubkey: aliceHex, device_pubkey: bobHex, updated_at: 200),
            NodeEventRsvp(event: eventHex, status: "yes", member_pubkey: bobHex, device_pubkey: aliceHex, updated_at: 150),
            NodeEventRsvp(event: eventHex, status: "yes", member_pubkey: aliceHex, device_pubkey: bobHex, updated_at: 100),
        ]
        let resolved = EventRsvps.resolve(rows)
        XCTAssertEqual(resolved.count, 2)
        XCTAssertEqual(EventRsvps.myStatus(in: resolved, myMemberHex: aliceHex), "no")
        XCTAssertEqual(EventRsvps.myStatus(in: resolved, myMemberHex: bobHex), "yes")
        XCTAssertEqual(EventRsvps.going(in: resolved).map(\.member_pubkey), [bobHex])
        XCTAssertEqual(EventRsvps.notGoing(in: resolved).map(\.member_pubkey), [aliceHex])
        XCTAssertNil(EventRsvps.myStatus(in: resolved, myMemberHex: String(repeating: "cc", count: 32)))
    }

    func testResolveKeepsSingleAnswerPerMemberWhenYesThenNo() {
        let rows = [
            NodeEventRsvp(event: eventHex, status: "yes", member_pubkey: aliceHex, device_pubkey: bobHex, updated_at: 100),
            NodeEventRsvp(event: eventHex, status: "no", member_pubkey: aliceHex, device_pubkey: bobHex, updated_at: 200),
        ]
        let resolved = EventRsvps.resolve(rows)
        XCTAssertEqual(resolved.count, 1)
        XCTAssertEqual(resolved[0].status, "no")
        XCTAssertTrue(EventRsvps.going(in: resolved).isEmpty)
    }
}

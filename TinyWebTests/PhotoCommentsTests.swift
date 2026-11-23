import Foundation
import XCTest
@testable import TinyWeb

/// Photo wall comments (content type 176): JSON payload encoding
/// and the signed envelope contract.
final class PhotoCommentsTests: XCTestCase {

    override func setUp() {
        super.setUp()
        SodiumKit.initialize()
    }

    func testPayloadEncodingRoundTrip() throws {
        let photo = String(repeating: "ab", count: 32)
        let text = "Lovely shot."
        let data = try PhotoComments.encodePayload(photoBlobIdHex: photo, text: text)
        XCTAssertEqual(
            String(data: data, encoding: .utf8),
            #"{"photo":"\#(photo.lowercased())","text":"Lovely shot."}"#
        )
        let decoded = try PhotoComments.decodePayload(data)
        XCTAssertEqual(decoded.photo, photo.lowercased())
        XCTAssertEqual(decoded.text, text)
    }

    func testEnvelopeCarriesJsonPayloadAndType176() throws {
        let member = try SodiumKit.signKeyPair(seed: Data(repeating: 0x41, count: 32))
        let device = try SodiumKit.signKeyPair(seed: Data(repeating: 0x42, count: 32))
        let identity = TinyWebIdentity(member: member, device: device)
        let photo = String(repeating: "cd", count: 32)
        let bytes = try PhotoComments.buildEnvelope(
            photoBlobIdHex: photo, text: "Nice.", identity: identity, now: 1_700_000_000)
        let envelope = try Envelope(decoding: bytes)
        XCTAssertEqual(envelope.header.contentType, TinyWebContentType.photoComment)
        XCTAssertEqual(envelope.header.timestamp, 1_700_000_000)
        XCTAssertEqual(envelope.header.senderPubkey, device.publicKey)
        let payload = try PhotoComments.payload(inEnvelopeBytes: bytes)
        XCTAssertEqual(payload.photo, photo)
        XCTAssertEqual(payload.text, "Nice.")
    }

    func testVerifyEnvelopeAndDeviceToMemberResolution() throws {
        let member = try SodiumKit.signKeyPair(seed: Data(repeating: 0x51, count: 32))
        let device = try SodiumKit.signKeyPair(seed: Data(repeating: 0x52, count: 32))
        let identity = TinyWebIdentity(member: member, device: device)
        let photo = String(repeating: "cd", count: 32)
        let bytes = try PhotoComments.buildEnvelope(
            photoBlobIdHex: photo, text: "Nice.", identity: identity, now: 1_700_000_000)
        let envelope = try Envelope(decoding: bytes)
        XCTAssertTrue(PhotoComments.verifyEnvelope(envelope))
        var tampered = envelope
        tampered.payloadCiphertext = Data("forged".utf8)
        XCTAssertFalse(PhotoComments.verifyEnvelope(tampered))
        let members = [HouseholdMember(
            member: member.publicKey.twHex, username: "Mum", parents: [],
            devices: [NodeDevice(
                device_pubkey: device.publicKey.twHex, label: "Phone",
                status: "active", issued_at: 1, expires_at: 0, revoked_at: nil)])]
        XCTAssertEqual(
            PhotoComments.memberHex(forDeviceHex: device.publicKey.twHex, in: members),
            member.publicKey.twHex)
        XCTAssertNil(PhotoComments.memberHex(
            forDeviceHex: String(repeating: "ff", count: 32), in: members),
            "an unmappable device must not be attributed as itself")
    }

    func testGetPhotoCommentsStubPath() async throws {
        let member = try SodiumKit.signKeyPair(seed: Data(repeating: 0x11, count: 32))
        let device = try SodiumKit.signKeyPair(seed: Data(repeating: 0x22, count: 32))
        let identity = TinyWebIdentity(member: member, device: device)
        let photo = String(repeating: "ee", count: 32)
        var capturedPath: String?
        let client = TinyWebClient(
            configuration: TinyWebClientConfiguration(
                baseURL: URL(string: "https://node.test/api")!,
                apiKey: "unit-test-key"
            ),
            identity: identity,
            transport: { request in
                capturedPath = request.url?.path
                let body = Data(
                    #"{"comments":[{"comment_id":"01","member_pubkey":"aa","text":"Hi","created_at":1}],"count":1}"#.utf8
                )
                let response = HTTPURLResponse(
                    url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"]
                )!
                return (body, response)
            },
            now: { Date(timeIntervalSince1970: 1_700_000_000) }
        )
        let lines = try await client.getPhotoComments(photoBlobIdHex: photo)
        XCTAssertTrue(capturedPath?.hasSuffix("/photo-comments") == true)
        XCTAssertEqual(lines.count, 1)
        XCTAssertEqual(lines[0].text, "Hi")
    }
}
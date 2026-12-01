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
        let member = try SodiumKit.signKeyPair(seed: Data(repeating: 0x41, count: 32))
        let device = try SodiumKit.signKeyPair(seed: Data(repeating: 0x42, count: 32))
        let identity = TinyWebIdentity(member: member, device: device)
        let photo = String(repeating: "ab", count: 32)
        let text = "Lovely shot."
        let commentId = Data(repeating: 0x0D, count: 16)
        let data = try PhotoComments.encodePayload(
            photoBlobIdHex: photo, text: text, commentId: commentId,
            identity: identity, createdAt: 1_700_000_000)
        let decoded = try PhotoComments.decodePayload(data)
        XCTAssertEqual(decoded.photo, photo.lowercased())
        XCTAssertEqual(decoded.text, text)
        XCTAssertEqual(decoded.comment_id, commentId.twHex)
        XCTAssertEqual(decoded.actor_member_pubkey, identity.memberPubkeyHex)
        XCTAssertEqual(decoded.actor_device_pubkey, identity.devicePubkeyHex)
        XCTAssertEqual(decoded.created_at, 1_700_000_000)
        XCTAssertEqual(decoded.signature.count, 128)
        let digest = try Digests.photoCommentDigest(
            photoBlobId: try TinyWebHex.decode(decoded.photo),
            commentId: try TinyWebHex.decode(decoded.comment_id),
            actorMemberPubkey: try TinyWebHex.decode(decoded.actor_member_pubkey),
            actorDevicePubkey: try TinyWebHex.decode(decoded.actor_device_pubkey),
            createdAt: decoded.created_at, text: decoded.text)
        XCTAssertTrue(SodiumKit.verifyDetached(
            signature: try TinyWebHex.decode(decoded.signature),
            message: digest, publicKey: device.publicKey))
    }

    // MARK: Digest known-answer vector
    //
    // Computed strictly from the photocomments.rs digest spec:
    // SHA256("TWPHOTO\0" || photo raw 32 || comment_id raw 16 ||
    // actor_member raw 32 || actor_device raw 32 ||
    // u64le(created_at) || lp(text)), lp = u32le length + UTF-8.

    func testPhotoCommentDigestKnownAnswer() throws {
        let digest = try Digests.photoCommentDigest(
            photoBlobId: Data(repeating: 0xAA, count: 32),
            commentId: Data(repeating: 0xBB, count: 16),
            actorMemberPubkey: Data(repeating: 0x11, count: 32),
            actorDevicePubkey: Data(repeating: 0x22, count: 32),
            createdAt: 1_700_000_000,
            text: "Lovely shot.")
        XCTAssertEqual(
            digest.twHex,
            "2a7b5ae62ae9924907bf96a41d66375632f2c541ef3249b3eda20505b92f2c61")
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

    func testBuiltEnvelopePayloadHasExactlySevenFieldsAndValidSignature() throws {
        let member = try SodiumKit.signKeyPair(seed: Data(repeating: 0x41, count: 32))
        let device = try SodiumKit.signKeyPair(seed: Data(repeating: 0x42, count: 32))
        let identity = TinyWebIdentity(member: member, device: device)
        let photo = String(repeating: "cd", count: 32)
        let now: UInt64 = 1_700_000_000
        let bytes = try PhotoComments.buildEnvelope(
            photoBlobIdHex: photo, text: "Nice.", identity: identity, now: now)
        let envelope = try Envelope(decoding: bytes)
        XCTAssertEqual(envelope.header.contentType, TinyWebContentType.photoComment)
        XCTAssertEqual(envelope.header.timestamp, now)
        XCTAssertEqual(envelope.header.senderPubkey, device.publicKey)
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: envelope.payloadCiphertext) as? [String: Any])
        XCTAssertEqual(
            Set(object.keys),
            ["photo", "text", "comment_id", "actor_member_pubkey",
             "actor_device_pubkey", "created_at", "signature"])
        let payload = try PhotoComments.payload(inEnvelopeBytes: bytes)
        XCTAssertEqual(payload.photo, photo)
        XCTAssertEqual(payload.text, "Nice.")
        XCTAssertEqual(payload.comment_id.count, 32)
        XCTAssertEqual(payload.actor_member_pubkey, identity.memberPubkeyHex)
        XCTAssertEqual(payload.actor_member_pubkey.count, 64)
        XCTAssertEqual(payload.actor_device_pubkey, identity.devicePubkeyHex)
        XCTAssertEqual(payload.actor_device_pubkey.count, 64)
        XCTAssertEqual(payload.created_at, now)
        XCTAssertEqual(payload.created_at, envelope.header.timestamp)
        XCTAssertEqual(payload.signature.count, 128)
        let digest = try Digests.photoCommentDigest(
            photoBlobId: try TinyWebHex.decode(payload.photo),
            commentId: try TinyWebHex.decode(payload.comment_id),
            actorMemberPubkey: try TinyWebHex.decode(payload.actor_member_pubkey),
            actorDevicePubkey: try TinyWebHex.decode(payload.actor_device_pubkey),
            createdAt: payload.created_at, text: payload.text)
        XCTAssertTrue(SodiumKit.verifyDetached(
            signature: try TinyWebHex.decode(payload.signature),
            message: digest, publicKey: device.publicKey))
    }

    func testBlobAnnouncementRecordRoundTrip() throws {
        let record = BlobAnnouncementRecord(
            blobId: Data(repeating: 0xAB, count: 32), size: 1234, kind: "photo",
            filename: "cat.jpg",
            senderMemberPubkey: Data(repeating: 0xAA, count: 32),
            senderDevicePubkey: Data(repeating: 0xBB, count: 32),
            createdAt: 1_700_000_000, updatedAt: 1_700_000_100,
            keyWraps: [BlobKeyWrapRecord(
                recipientMemberPubkey: Data(repeating: 0xAA, count: 32),
                recipientDevicePubkey: Data(repeating: 0xBB, count: 32),
                ephemeralPubkey: Data(repeating: 0xCC, count: 32),
                keyNonce: Data(repeating: 0xDD, count: 24),
                wrappedKey: Data(repeating: 0xEE, count: 48))],
            signature: Data(repeating: 0xFF, count: 64),
            actorMemberPubkey: Data(repeating: 0xAA, count: 32),
            actorDevicePubkey: Data(repeating: 0xBB, count: 32))
        XCTAssertEqual(try BlobAnnouncementRecord(decoding: record.encoded()), record)
        XCTAssertEqual(record.wallPhoto?.blob_id, Data(repeating: 0xAB, count: 32).twHex)
        XCTAssertEqual(record.wallPhoto?.size, 1234)
    }

    /// Box contract: `handle_content_recent` returns
    /// `{"for","content_type","envelopes":[{"content_type","timestamp","envelope":hex}],"count"}`
    /// where each envelope's payload is a `BlobAnnouncement`.
    func testPhotoWallBuiltFromContentRecentType165() async throws {
        let member = try SodiumKit.signKeyPair(seed: Data(repeating: 0x11, count: 32))
        let device = try SodiumKit.signKeyPair(seed: Data(repeating: 0x22, count: 32))
        let identity = TinyWebIdentity(member: member, device: device)
        let record = BlobAnnouncementRecord(
            blobId: Data(repeating: 0xAB, count: 32), size: 99, kind: "photo",
            senderMemberPubkey: member.publicKey, senderDevicePubkey: device.publicKey,
            createdAt: 1_700_000_000, updatedAt: 1_700_000_000,
            actorMemberPubkey: member.publicKey, actorDevicePubkey: device.publicKey)
        let envelope = Envelope(
            header: EnvelopeHeader(
                version: 1, contentType: TinyWebContentType.blobAnnouncement,
                schemaVersion: 1, timestamp: 1_700_000_000,
                senderPubkey: device.publicKey, recipientsPubkey: [], groupId: nil),
            payloadNonce: Data(repeating: 0, count: 24),
            ephemeralPubkey: device.publicKey,
            payloadCiphertext: record.encoded(), keywraps: [], signature: Data())
        let envelopeHex = envelope.encoded().twHex
        var capturedQuery: String?
        let client = TinyWebClient(
            configuration: TinyWebClientConfiguration(
                baseURL: URL(string: "https://node.test/api")!, apiKey: "unit-test-key"),
            identity: identity,
            transport: { request in
                capturedQuery = request.url?.query
                let body = Data(
                    ("{\"for\":\"" + identity.memberPubkeyHex + "\",\"content_type\":165,\"envelopes\":[{\"content_type\":165,\"timestamp\":1700000000,\"envelope\":\"" + envelopeHex + "\"}],\"count\":1}").utf8)
                return (body, HTTPURLResponse(
                    url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"])!)
            },
            now: { Date(timeIntervalSince1970: 1_700_000_000) })
        let wall = try await client.getPhotoWall()
        XCTAssertTrue(capturedQuery?.contains("content_type=165") == true)
        XCTAssertEqual(wall.count, 1)
        XCTAssertEqual(wall[0].blob_id, Data(repeating: 0xAB, count: 32).twHex)
        XCTAssertEqual(wall[0].member_pubkey, identity.memberPubkeyHex)
        XCTAssertEqual(wall[0].created_at, 1_700_000_000)
    }

    func testBlobDigestHandComputed() throws {
        let blobId = Data(repeating: 0x01, count: 32)
        let member = Data(repeating: 0x02, count: 32)
        let device = Data(repeating: 0x03, count: 32)
        func lp(_ bytes: Data) -> Data {
            var out = Data()
            var len = UInt32(bytes.count).littleEndian
            out.append(Data(bytes: &len, count: 4)); out.append(bytes); return out
        }
        func u64(_ v: UInt64) -> Data { var x = v.littleEndian; return Data(bytes: &x, count: 8) }
        func u32(_ v: UInt32) -> Data { var x = v.littleEndian; return Data(bytes: &x, count: 4) }
        var input = Data("TWBLOB".utf8); input.append(0)
        input.append(blobId); input.append(u64(7)); input.append(lp(Data("file".utf8)))
        input.append(lp(Data())); input.append(member); input.append(device)
        input.append(u64(10)); input.append(u64(11)); input.append(0)
        input.append(lp(Data())); input.append(lp(Data())); input.append(u32(0))
        input.append(member); input.append(device); input.append(0)
        let record = BlobAnnouncementRecord(
            blobId: blobId, size: 7, kind: "file",
            senderMemberPubkey: member, senderDevicePubkey: device,
            createdAt: 10, updatedAt: 11,
            actorMemberPubkey: member, actorDevicePubkey: device)
        XCTAssertEqual(try Digests.blobDigest(record: record), Digests.sha256(input))
    }

    /// The stub enforces the box rule (`handle_blob_put`): a PUT
    /// before its announcement is 404, a size mismatch is 400.
    func testUploadBlobAnnouncesBeforePut() async throws {
        let member = try SodiumKit.signKeyPair(seed: Data(repeating: 0x11, count: 32))
        let device = try SodiumKit.signKeyPair(seed: Data(repeating: 0x22, count: 32))
        let identity = TinyWebIdentity(member: member, device: device)
        let payload = Data("voice-note-bytes".utf8)
        var announcedSize: UInt64?
        var order: [String] = []
        let client = TinyWebClient(
            configuration: TinyWebClientConfiguration(
                baseURL: URL(string: "https://node.test/api")!, apiKey: "unit-test-key"),
            identity: identity,
            transport: { request in
                let path = request.url?.path ?? ""
                if path.hasSuffix("/content/submit") {
                    order.append("submit")
                    let record = try BlobAnnouncements.record(
                        inEnvelopeBytes: try XCTUnwrap(request.httpBody))
                    announcedSize = record.size
                    XCTAssertEqual(record.blobId, Digests.sha256(payload))
                    XCTAssertTrue(BlobAnnouncements.verify(record))
                    return (Data("ok".utf8), HTTPURLResponse(
                        url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                        headerFields: [:])!)
                }
                if path.contains("/blobs/") {
                    order.append("put")
                    guard announcedSize != nil else {
                        return (Data(#"{"error":"Blob not announced"}"#.utf8), HTTPURLResponse(
                            url: request.url!, statusCode: 404, httpVersion: "HTTP/1.1",
                            headerFields: ["Content-Type": "application/json"])!)
                    }
                    XCTAssertEqual(UInt64(request.httpBody?.count ?? 0), announcedSize)
                    return (Data(#"{"status":"stored"}"#.utf8), HTTPURLResponse(
                        url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                        headerFields: ["Content-Type": "application/json"])!)
                }
                return (Data(#"{"error":"no"}"#.utf8), HTTPURLResponse(
                    url: request.url!, statusCode: 404, httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"])!)
            },
            now: { Date(timeIntervalSince1970: 1_700_000_000) })
        let blobId = try await client.uploadBlob(payload)
        XCTAssertEqual(blobId, Digests.sha256(payload).twHex)
        XCTAssertEqual(order, ["submit", "put"])
        XCTAssertEqual(announcedSize, UInt64(payload.count))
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
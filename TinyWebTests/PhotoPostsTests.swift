import Foundation
import XCTest
@testable import TinyWeb

/// Photo wall posts (content type 184): derived post ids,
/// TWPOST digest vectors, the signed envelope contract,
/// feed decoding, and the local seen-marker badge.
final class PhotoPostsTests: XCTestCase {

    override func setUp() {
        super.setUp()
        SodiumKit.initialize()
    }

    // MARK: Derived post id known-answer vectors
    //
    // Computed strictly from the spec with a separate tool:
    // SHA256("TWPOSTID\0" || blob raw), first 16 bytes.

    func testDerivedPostIdKnownAnswer() {
        XCTAssertEqual(
            Digests.derivedPhotoPostId(blobId: Data(repeating: 0xAA, count: 32)).twHex,
            "ffaca064bc391b900b50abe9f8aab18d")
        XCTAssertEqual(
            Digests.derivedPhotoPostId(blobId: Data((0..<32).map { UInt8($0) })).twHex,
            "1a4429c0da6fa867d0d6be188fb69a79")
    }

    // MARK: Digest known-answer vectors
    //
    // Computed strictly from the spec with a separate tool:
    // SHA256("TWPOST\0" || blob raw || post_id raw ||
    // poster_member raw || poster_device raw ||
    // u64le(created_at) || lp(caption)), lp = u32le + UTF-8.

    func testPhotoPostDigestKnownAnswer() throws {
        let postId = try TinyWebHex.decode("ffaca064bc391b900b50abe9f8aab18d")
        let digest = try Digests.photoPostDigest(
            blobId: Data(repeating: 0xAA, count: 32),
            postId: postId,
            posterMemberPubkey: Data(repeating: 0x11, count: 32),
            posterDevicePubkey: Data(repeating: 0x22, count: 32),
            createdAt: 1_700_000_000,
            caption: "Hello wall!")
        XCTAssertEqual(
            digest.twHex,
            "9f131eaa50e5fc7b8b3517436debe3b5404020fd6cba6b9a20ae283f9967c56e")
        let empty = try Digests.photoPostDigest(
            blobId: Data(repeating: 0xAA, count: 32),
            postId: postId,
            posterMemberPubkey: Data(repeating: 0x11, count: 32),
            posterDevicePubkey: Data(repeating: 0x22, count: 32),
            createdAt: 1_700_000_000,
            caption: "")
        XCTAssertEqual(
            empty.twHex,
            "d4aeb46b0c1e60c7a2e320f5472f622756bd2a4993897fae2bdc1b7effd8a993")
    }

    func testEnvelopeCarriesPayloadAndType184() throws {
        let member = try SodiumKit.signKeyPair(seed: Data(repeating: 0x41, count: 32))
        let device = try SodiumKit.signKeyPair(seed: Data(repeating: 0x42, count: 32))
        let identity = TinyWebIdentity(member: member, device: device)
        let photo = String(repeating: "cd", count: 32)
        let now: UInt64 = 1_700_000_000
        let bytes = try PhotoPosts.buildEnvelope(
            photoBlobIdHex: photo, caption: "Beach day", identity: identity, now: now)
        let envelope = try Envelope(decoding: bytes)
        XCTAssertEqual(envelope.header.contentType, TinyWebContentType.photoPost)
        XCTAssertEqual(envelope.header.contentType, 184)
        XCTAssertEqual(envelope.header.timestamp, now)
        XCTAssertEqual(envelope.header.senderPubkey, device.publicKey)
        XCTAssertTrue(PhotoPosts.verifyEnvelope(envelope))
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: envelope.payloadCiphertext) as? [String: Any])
        XCTAssertEqual(
            Set(object.keys),
            ["post_id", "blob_id", "caption", "poster_member_pubkey",
             "poster_device_pubkey", "created_at", "signature"])
        let payload = try PhotoPosts.payload(inEnvelopeBytes: bytes)
        XCTAssertEqual(payload.blob_id, photo)
        XCTAssertEqual(payload.caption, "Beach day")
        XCTAssertEqual(
            payload.post_id,
            Digests.derivedPhotoPostId(blobId: try TinyWebHex.decode(photo)).twHex)
        XCTAssertEqual(payload.poster_member_pubkey, identity.memberPubkeyHex)
        XCTAssertEqual(payload.poster_device_pubkey, identity.devicePubkeyHex)
        XCTAssertEqual(payload.created_at, now)
        XCTAssertEqual(payload.signature.count, 128)
        let digest = try Digests.photoPostDigest(
            blobId: try TinyWebHex.decode(payload.blob_id),
            postId: try TinyWebHex.decode(payload.post_id),
            posterMemberPubkey: try TinyWebHex.decode(payload.poster_member_pubkey),
            posterDevicePubkey: try TinyWebHex.decode(payload.poster_device_pubkey),
            createdAt: payload.created_at, caption: payload.caption)
        XCTAssertTrue(SodiumKit.verifyDetached(
            signature: try TinyWebHex.decode(payload.signature),
            message: digest, publicKey: device.publicKey))
    }

    func testNodePhotoPostDecoding() throws {
        let blobA = String(repeating: "ab", count: 32)
        let blobB = String(repeating: "ef", count: 32)
        let member = String(repeating: "11", count: 32)
        let device = String(repeating: "22", count: 32)
        let json = """
        [{"post_id":"ffaca064bc391b900b50abe9f8aab18d","blob_id":"\(blobA)","caption":"Beach day","poster_member_pubkey":"\(member)","poster_device_pubkey":"\(device)","created_at":1700000100,"blob_created_at":1700000050,"size":12345,"kind":"photo","filename":"a.jpg","comment_count":3},{"post_id":null,"blob_id":"\(blobB)","caption":"","poster_member_pubkey":"\(member)","poster_device_pubkey":"\(device)","created_at":1700000000,"blob_created_at":1700000000,"size":10,"kind":"photo","filename":"b.jpg","comment_count":0}]
        """
        let posts = try JSONDecoder().decode([NodePhotoPost].self, from: Data(json.utf8))
        XCTAssertEqual(posts.count, 2)
        let captioned = posts[0]
        XCTAssertEqual(captioned.post_id, "ffaca064bc391b900b50abe9f8aab18d")
        XCTAssertEqual(captioned.blob_id, blobA)
        XCTAssertEqual(captioned.caption, "Beach day")
        XCTAssertEqual(captioned.poster_member_pubkey, member)
        XCTAssertEqual(captioned.poster_device_pubkey, device)
        XCTAssertEqual(captioned.created_at, 1_700_000_100)
        XCTAssertEqual(captioned.blob_created_at, 1_700_000_050)
        XCTAssertEqual(captioned.size, 12345)
        XCTAssertEqual(captioned.kind, "photo")
        XCTAssertEqual(captioned.filename, "a.jpg")
        XCTAssertEqual(captioned.comment_count, 3)
        XCTAssertEqual(captioned.id, blobA)
        let legacy = posts[1]
        XCTAssertNil(legacy.post_id)
        XCTAssertEqual(legacy.caption, "")
        XCTAssertEqual(legacy.comment_count, 0)
        XCTAssertEqual(legacy.blob_id, blobB)

        struct Reply: Decodable {
            var posts: [NodePhotoPost]
            var count: Int?
        }
        let wrapper = "{\"posts\":\(json),\"count\":2}"
        let reply = try JSONDecoder().decode(Reply.self, from: Data(wrapper.utf8))
        XCTAssertEqual(reply.count, 2)
        XCTAssertEqual(reply.posts.count, 2)
        XCTAssertEqual(reply.posts[0].blob_id, blobA)
        XCTAssertNil(reply.posts[1].post_id)
    }

    // MARK: Seen-marker badge

    private func makePost(blob: String, poster: String, created: UInt64) -> NodePhotoPost {
        NodePhotoPost(blob_id: blob, poster_member_pubkey: poster, created_at: created)
    }

    private func freshStore() -> (store: PhotoWallSeenStore, defaults: UserDefaults, suite: String) {
        let suite = "PhotoPostsTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        return (PhotoWallSeenStore(defaults: defaults), defaults, suite)
    }

    func testParseMarker() {
        let parsed = PhotoWallSeenStore.parseMarker("1700000100:ABAB")
        XCTAssertEqual(parsed?.createdAt, 1_700_000_100)
        XCTAssertEqual(parsed?.blobId, "abab")
        XCTAssertNil(PhotoWallSeenStore.parseMarker(nil))
        XCTAssertNil(PhotoWallSeenStore.parseMarker("junk"))
        XCTAssertNil(PhotoWallSeenStore.parseMarker("12x:ab"))
        let post = makePost(blob: "ABAB", poster: "cc", created: 42)
        XCTAssertEqual(PhotoWallSeenStore.markerString(for: post), "42:abab")
    }

    func testUnseenCountsOnlyOthersNewerPosts() {
        let myHex = String(repeating: "aa", count: 32)
        let other = String(repeating: "bb", count: 32)
        let blobLow = String(repeating: "11", count: 32)
        let blobMid = String(repeating: "77", count: 32)
        let blobHigh = String(repeating: "ee", count: 32)
        let posts = [
            makePost(blob: blobLow, poster: other, created: 101),
            makePost(blob: blobHigh, poster: other, created: 100),
            makePost(blob: blobLow, poster: other, created: 100),
            makePost(blob: blobMid, poster: other, created: 100),
            makePost(blob: blobHigh, poster: other, created: 99),
            makePost(blob: blobHigh, poster: myHex.uppercased(), created: 200),
        ]
        let marker = "100:\(blobMid)"
        XCTAssertEqual(
            PhotoWallSeenStore.unseenCount(posts: posts, myMemberHex: myHex, marker: marker), 2)
    }

    func testUnseenNilMarkerCountsAllOthersPosts() {
        let myHex = String(repeating: "aa", count: 32)
        let other = String(repeating: "bb", count: 32)
        let blob = String(repeating: "11", count: 32)
        let posts = [
            makePost(blob: blob, poster: other, created: 10),
            makePost(blob: blob, poster: myHex.uppercased(), created: 20),
            makePost(blob: blob, poster: other, created: 30),
        ]
        XCTAssertEqual(
            PhotoWallSeenStore.unseenCount(posts: posts, myMemberHex: myHex, marker: nil), 2)
        XCTAssertEqual(
            PhotoWallSeenStore.unseenCount(posts: posts, myMemberHex: nil, marker: nil), 3)
    }

    func testMarkSeenThenUnseenIsZero() {
        let (store, defaults, suite) = freshStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let myHex = String(repeating: "aa", count: 32)
        let other = String(repeating: "bb", count: 32)
        let newest = makePost(
            blob: String(repeating: "ee", count: 32), poster: other, created: 200)
        let posts = [
            newest,
            makePost(blob: String(repeating: "11", count: 32), poster: other, created: 100),
        ]
        XCTAssertEqual(
            PhotoWallSeenStore.unseenCount(
                posts: posts, myMemberHex: myHex,
                marker: store.marker(familyId: "famA")), 2)
        store.markSeen(
            familyId: "famA", marker: PhotoWallSeenStore.markerString(for: newest))
        XCTAssertEqual(
            store.marker(familyId: "famA"), PhotoWallSeenStore.markerString(for: newest))
        XCTAssertEqual(
            PhotoWallSeenStore.unseenCount(
                posts: posts, myMemberHex: myHex,
                marker: store.marker(familyId: "famA")), 0)
    }

    func testSeenMarkerPerFamilyIsolation() {
        let (store, defaults, suite) = freshStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let myHex = String(repeating: "aa", count: 32)
        let other = String(repeating: "bb", count: 32)
        let newest = makePost(
            blob: String(repeating: "ee", count: 32), poster: other, created: 200)
        let posts = [
            newest,
            makePost(blob: String(repeating: "11", count: 32), poster: other, created: 100),
        ]
        store.markSeen(
            familyId: "famA", marker: PhotoWallSeenStore.markerString(for: newest))
        XCTAssertNil(store.marker(familyId: "famB"))
        XCTAssertEqual(
            PhotoWallSeenStore.unseenCount(
                posts: posts, myMemberHex: myHex,
                marker: store.marker(familyId: "famB")), 2)
        XCTAssertEqual(
            PhotoWallSeenStore.unseenCount(
                posts: posts, myMemberHex: myHex,
                marker: store.marker(familyId: "famA")), 0)
    }
}

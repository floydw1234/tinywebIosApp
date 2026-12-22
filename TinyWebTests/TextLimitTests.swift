import UIKit
import XCTest
@testable import TinyWeb

/// The box alone says how long a text may be. The phone sends what was
/// typed, whole, and shows the box's answer (William, Dec 19, 2026).
final class TextLimitTests: XCTestCase {
    private let photo = String(repeating: "ab", count: 32)
    private let session = String(repeating: "cd", count: 16)
    private let long = String(repeating: "word ", count: 2_000) + "end"

    private func refuse(_ box: PretendBox, _ path: String, _ what: String) {
        box.reply(to: "POST \(path)", 400, #"{"error":"That \#(what) is too long.","code":"too_long"}"#)
    }

    private func sent(_ box: PretendBox) throws -> Data {
        let bodies = box.sent.filter { $0.what == "POST /content/submit" }
        XCTAssertEqual(bodies.count, 1)
        return try XCTUnwrap(bodies.first).body
    }

    @MainActor
    func testAnAnnouncement() async throws {
        let box = PretendBox()
        let model = try await box.phone().model
        refuse(box, "/content/submit", "announcement")
        await model.intercom.postAnnouncement(text: long)
        XCTAssertEqual(try Announcements.decodePayload(
            Envelope(decoding: sent(box)).payloadCiphertext).text, long)
        XCTAssertEqual(model.intercom.intercomNotice, "That announcement is too long.")
    }

    @MainActor
    func testAChoreName() async throws {
        let box = PretendBox()
        let (model, me) = try await box.phone()
        refuse(box, "/content/submit", "chore name")
        await model.choreChart.createChore(title: long, kidPubkeyHex: me, repeatKind: .none)
        _ = try sent(box)
        XCTAssertEqual(model.choreChart.choreNotice, "That chore name is too long.")
    }

    /// A long line used to be cut at 500 characters and sent.
    @MainActor
    func testATVChatLineIsNeverCut() async throws {
        let box = PretendBox()
        let model = try await box.phone().model
        let me = try model.activeIdentity()
        box.answer("/watch/tv", try JSONEncoder().encode(NodeTVState(
            item_id: String(repeating: "f1", count: 16), status: "playing",
            position_seconds: 42, playback_rate: 1, stamped_at: 1_700_000_000,
            remote_member_pubkey: me.memberPubkeyHex,
            remote_device_pubkey: me.device.publicKey.twHex,
            session_id: session, updated_at: 5)))
        box.answer("/watch/couch", #"{"seats":[]}"#)
        await model.tv.loadTV()
        refuse(box, "/content/submit", "message")
        let went = await model.tv.sendCouchChat(text: long)
        XCTAssertFalse(went, "the line stays in the box it was typed in")
        XCTAssertEqual(try TV.chat(inEnvelopeBytes: sent(box)).text, long)
        XCTAssertEqual(model.tv.tvNotice, "That message is too long.")
    }

    @MainActor
    func testAPhotoComment() async throws {
        let box = PretendBox()
        let model = try await box.phone().model
        refuse(box, "/content/submit", "comment")
        let went = await model.photoWall.sendFeedComment(blobIdHex: photo, text: long)
        XCTAssertFalse(went)
        XCTAssertEqual(model.photoWall.feedCommentErrors[photo], "That comment is too long.")
    }

    /// The caption rides the photo-post record (type 184) after
    /// the picture itself; only that record is refused here.
    @MainActor
    func testAPhotoCaption() async throws {
        let box = PretendBox()
        let model = try await box.phone().model
        try box.answer("/photo-posts", "posts", [NodePhotoPost]())
        box.refuseContent(
            type: TinyWebContentType.photoPost, 400,
            #"{"error":"That caption is too long.","code":"too_long"}"#)
        let picture = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8))
            .pngData { context in context.fill(CGRect(x: 0, y: 0, width: 8, height: 8)) }
        let went = await model.photoWall.postWallPhoto(imageData: picture, caption: long)
        XCTAssertFalse(went, "the caption stays in the box it was typed in")
        let bodies = box.sent.filter { $0.what == "POST /content/submit" }
        XCTAssertEqual(bodies.count, 2, "the picture is announced, then its caption is judged")
        XCTAssertEqual(
            try PhotoPosts.payload(inEnvelopeBytes: XCTUnwrap(bodies.last).body).caption, long)
        XCTAssertEqual(model.photoWall.wallPhotoPostError, "That caption is too long.")
    }

    @MainActor
    func testALineBesideAGame() async throws {
        let box = PretendBox()
        let model = try await box.phone().model
        model.gameRoom.openGameIdHex = session
        refuse(box, "/content/submit", "message")
        let went = await model.gameRoom.sendGameChat(text: long)
        XCTAssertFalse(went)
        XCTAssertEqual(model.errorMessage, "That message is too long.")
    }

    @MainActor
    func testAFamilyName() async throws {
        let box = PretendBox()
        let model = try await box.phone().model
        refuse(box, "/household/config", "family name")
        await model.frontDoor.foundNeighborhood(named: "Maple", familyName: long)
        XCTAssertEqual(
            model.frontDoor.foundingError,
            "Could not save your family name: That family name is too long.")
        XCTAssertEqual(box.sent.map(\.what), ["POST /household/config"], "nothing is founded")
    }
}

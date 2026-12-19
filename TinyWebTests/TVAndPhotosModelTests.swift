import UIKit
import XCTest
@testable import TinyWeb

/// The TV and the photo wall on this phone: what they send to the box
/// and show, whichever class holds the code.
final class TVAndPhotosModelTests: XCTestCase {
    private let session = String(repeating: "5a", count: 16)
    private let film = String(repeating: "f1", count: 16)
    private let other = String(repeating: "bb", count: 32)

    // MARK: The TV

    private func tv(
        _ status: String = "playing", heldBy member: String, on device: String
    ) throws -> Data {
        try JSONEncoder().encode(NodeTVState(
            item_id: film, status: status, position_seconds: 42, playback_rate: 1.5,
            stamped_at: 1_700_000_000, remote_member_pubkey: member, remote_device_pubkey: device,
            session_id: session, updated_at: 5))
    }

    private func sentStates(_ box: PretendBox) throws -> [TvState] {
        try box.sent.filter { $0.what == "POST /content/submit" }
            .map { try TV.state(inEnvelopeBytes: $0.body) }
    }

    /// A phone holding the remote while a film plays.
    @MainActor
    private func watching(_ box: PretendBox) async throws -> AppModel {
        let model = try await box.phone().model
        let mine = try model.activeIdentity()
        box.answer("/watch/tv", try tv(
            heldBy: mine.memberPubkeyHex, on: mine.device.publicKey.twHex))
        box.answer("/watch/couch", #"{"seats":[]}"#)
        await model.loadTV()
        XCTAssertTrue(model.iHoldTVRemote)
        return model
    }

    @MainActor
    func testPauseSeekAndSpeedKeepTheRestOfTheShowing() async throws {
        let box = PretendBox()
        let model = try await watching(box)
        await model.setTVPlaying(false, positionSeconds: 50)
        await model.seekTV(to: 90)
        await model.setTVPlaybackRate(2)
        let states = try sentStates(box)
        XCTAssertEqual(states.map(\.status), ["paused", "paused", "paused"])
        XCTAssertEqual(states.map(\.positionSeconds), [50, 90, 90])
        XCTAssertEqual(states.map(\.playbackRate), [1.5, 1.5, 2])
        let me = try model.activeIdentity()
        for state in states {
            XCTAssertEqual(state.itemId.twHex, film)
            XCTAssertEqual(state.sessionId.twHex, session)
            XCTAssertEqual(state.remoteMemberPubkey, me.member.publicKey)
            XCTAssertEqual(state.remoteDevicePubkey, me.device.publicKey)
        }
        await model.setTVPlaybackRate(2)
        XCTAssertEqual(box.sent.count, 3, "the speed it already has is not sent again")
    }

    @MainActor
    func testTurningTheTVOffKeepsTheRemoteAndEmptiesTheChat() async throws {
        let box = PretendBox()
        let model = try await watching(box)
        try box.answer("/watch/chat", "lines", [
            NodeCouchChatLine(message_id: "a1", member_pubkey: other, kind: "text", text: "hi", created_at: 10)])
        await model.loadCouchChat()
        XCTAssertEqual(model.couchChatLines.count, 1)
        await model.turnOffTV()
        let state = try XCTUnwrap(sentStates(box).first)
        XCTAssertEqual(state.status, "off")
        XCTAssertEqual(state.remoteMemberPubkey, try model.activeIdentity().member.publicKey)
        XCTAssertFalse(model.tvIsOn)
        XCTAssertTrue(model.couchChatLines.isEmpty)
    }

    @MainActor
    func testTheRemoteIsNotPassedToSomeoneWithNoPhone() async throws {
        let box = PretendBox()
        let model = try await watching(box)
        await model.passTVRemote(toMemberHex: other)
        XCTAssertEqual(
            model.tvNotice, "Could not find \(model.userName(forPubkeyHex: other))'s device.")
        XCTAssertTrue(box.sent.isEmpty)
    }

    @MainActor
    func testCouchChatComesInOrderWithoutRepeats() async throws {
        let box = PretendBox()
        let model = try await watching(box)
        let first = NodeCouchChatLine(
            message_id: "a1", member_pubkey: other, kind: "text", text: "one", created_at: 10)
        let second = NodeCouchChatLine(
            message_id: "a2", member_pubkey: other, kind: "remote_request", created_at: 20)
        try box.answer("/watch/chat", "lines", [second, first])
        await model.loadCouchChat()
        await model.loadCouchChat()
        XCTAssertEqual(model.couchChatLines.map(\.message_id), ["a1", "a2"])
        XCTAssertEqual(model.pendingRemoteRequest?.message_id, "a2")
        XCTAssertEqual(box.asked.filter { $0.hasPrefix("/watch/chat") }, [
            "/watch/chat?session=\(session)&since=0", "/watch/chat?session=\(session)&since=19"])
        await model.loadCouchChat(reset: true)
        XCTAssertEqual(
            box.asked.last { $0.hasPrefix("/watch/chat") }, "/watch/chat?session=\(session)&since=0")
    }

    @MainActor
    func testCouchChatSaysWhenALineWasNotSent() async throws {
        let box = PretendBox()
        let idle = try await box.phone().model
        let nothingOn = await idle.sendCouchChat(text: "hello")
        XCTAssertFalse(nothingOn)
        XCTAssertEqual(idle.tvNotice, "Nothing is on the TV right now.")

        let model = try await watching(box)
        try box.answer("/watch/chat", "lines", [NodeCouchChatLine]())
        let blank = await model.sendCouchChat(text: "  ")
        XCTAssertFalse(blank)
        XCTAssertTrue(box.sent.isEmpty)
        let sent = await model.sendCouchChat(text: " hello ")
        XCTAssertTrue(sent)
        let line = try TV.chat(inEnvelopeBytes: XCTUnwrap(box.sent.first).body)
        XCTAssertEqual(line.text, "hello")
        XCTAssertNil(model.tvNotice)
        box.broken = ["/content/submit"]
        let refused = await model.sendCouchChat(text: "again")
        XCTAssertFalse(refused)
        XCTAssertNotNil(model.tvNotice)
    }

    @MainActor
    func testASeatOnTheCouchIsForThisShowing() async throws {
        let box = PretendBox()
        let model = try await watching(box)
        await model.setCouchSeat(seated: true)
        let seat = try TV.seat(inEnvelopeBytes: XCTUnwrap(box.sent.first).body)
        XCTAssertEqual(seat.sessionId.twHex, session)
        XCTAssertTrue(seat.seated)
        XCTAssertNil(model.tvNotice)
    }

    @MainActor
    func testAPosterIsFetchedOnce() async throws {
        let box = PretendBox()
        let model = try await box.phone().model
        let picture = Data("poster".utf8)
        let id = Digests.sha256(picture).twHex
        box.answer("/blobs/\(id)", picture)
        let item = NodeWatchItem(item_id: film, title: "Film", kind: "movie", poster_blob_id: id)
        XCTAssertNil(model.cachedPosterData(for: item))
        let fetched = await model.posterData(for: item)
        XCTAssertEqual(fetched, picture)
        box.broken = ["/blobs/\(id)"]
        let again = await model.posterData(for: item)
        XCTAssertEqual(again, picture)
        XCTAssertEqual(model.cachedPosterData(for: item), picture)
        XCTAssertEqual(box.asked.filter { $0.hasPrefix("/blobs") }.count, 1)
    }

    // MARK: The photo wall

    private func post(_ id: String, at created: UInt64, by member: String) -> NodePhotoPost {
        NodePhotoPost(blob_id: id, poster_member_pubkey: member, created_at: created)
    }

    @MainActor
    func testTheWallIsNewestFirstAndOutlivesAnOutage() async throws {
        let box = PretendBox()
        let model = try await box.phone().model
        try box.answer("/photo-posts", "posts", [
            post("aa", at: 10, by: other), post("cc", at: 30, by: other), post("bb", at: 10, by: other)])
        await model.refreshPhotoPosts()
        XCTAssertEqual(model.wallPosts.map(\.blob_id), ["cc", "bb", "aa"])
        XCTAssertNil(model.photoWallError)
        box.broken = ["/photo-posts"]
        await model.refreshPhotoPosts()
        XCTAssertNotNil(model.photoWallError)
        XCTAssertEqual(model.wallPosts.count, 3)
    }

    @MainActor
    func testOnlyOthersNewPhotosCountAsUnseen() async throws {
        let box = PretendBox()
        let (model, me) = try await box.phone()
        try box.answer("/photo-posts", "posts", [post("aa", at: 10, by: other), post("bb", at: 20, by: me)])
        await model.refreshPhotoPosts()
        XCTAssertEqual(model.unseenPhotoCount, 1)
        model.markPhotoWallSeen()
        XCTAssertEqual(model.unseenPhotoCount, 0)
        try box.answer("/photo-posts", "posts", [post("cc", at: 30, by: other), post("aa", at: 10, by: other)])
        await model.refreshPhotoPosts()
        XCTAssertEqual(model.unseenPhotoCount, 1)
    }

    @MainActor
    func testACommentIsTrimmedSentAndReadBack() async throws {
        let box = PretendBox()
        let model = try await box.phone().model
        let photo = String(repeating: "ab", count: 32)
        try box.answer("/photo-comments", "comments", [
            NodePhotoComment(comment_id: "1", member_pubkey: other, text: "Nice", created_at: 5)])
        box.answer("/content/recent", #"{"envelopes":[]}"#)
        let blank = await model.sendFeedComment(blobIdHex: photo, text: "  ")
        XCTAssertFalse(blank)
        XCTAssertTrue(box.sent.isEmpty)
        let sent = await model.sendFeedComment(blobIdHex: photo.uppercased(), text: " Lovely ")
        XCTAssertTrue(sent)
        let envelope = try Envelope(decoding: XCTUnwrap(box.sent.first).body)
        let payload = try PhotoComments.decodePayload(envelope.payloadCiphertext)
        XCTAssertEqual(payload.text, "Lovely")
        XCTAssertEqual(payload.photo, photo)
        XCTAssertEqual(model.feedComments(for: photo).map(\.text), ["Nice"])
        box.broken = ["/photo-comments"]
        await model.loadFeedComments(blobIdHex: photo)
        XCTAssertNotNil(model.feedCommentErrors[photo])
        XCTAssertEqual(model.feedComments(for: photo).count, 1)
    }

    @MainActor
    func testAPictureThatFailedCanBeFetchedAgain() async throws {
        let box = PretendBox()
        let model = try await box.phone().model
        let picture = Data("picture".utf8)
        let id = Digests.sha256(picture).twHex
        let missing = await model.fetchWallPhotoImage(blobIdHex: id)
        XCTAssertNil(missing)
        XCTAssertTrue(model.wallPhotoFailed(id.uppercased()))
        box.answer("/blobs/\(id)", picture)
        let fetched = await model.fetchWallPhotoImage(blobIdHex: id)
        XCTAssertEqual(fetched, picture)
        XCTAssertFalse(model.wallPhotoFailed(id))
    }

    @MainActor
    func testPostingAPhotoSendsThePictureThenItsCaption() async throws {
        let box = PretendBox()
        let model = try await box.phone().model
        try box.answer("/photo-posts", "posts", [NodePhotoPost]())
        await model.postWallPhoto(imageData: Data("not a picture".utf8), caption: "")
        XCTAssertEqual(model.wallPhotoPostError?.hasPrefix("That photo couldn't be posted."), true)
        XCTAssertTrue(box.sent.isEmpty)

        let picture = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).pngData { context in
            context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        }
        await model.postWallPhoto(imageData: picture, caption: " The lake ")
        XCTAssertNil(model.wallPhotoPostError)
        XCTAssertFalse(model.isPostingWallPhoto)
        let sent = box.sent
        XCTAssertEqual(sent.count, 3)
        XCTAssertEqual(sent.first?.what, "POST /content/submit")
        XCTAssertEqual(sent.dropFirst().first?.what.hasPrefix("PUT /blobs/"), true)
        let record = try PhotoPosts.payload(inEnvelopeBytes: XCTUnwrap(sent.last).body)
        XCTAssertEqual(record.caption, "The lake")
    }
}

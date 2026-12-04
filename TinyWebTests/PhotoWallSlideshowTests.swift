import Foundation
import XCTest
@testable import TinyWeb

/// Photo-wall slideshow rotation (`PhotoWallSlideshow`):
/// feed order, wrap-around, pause, and timer reset on
/// manual advance — the slideshow's own logic, tested
/// without a screen. Posts are the feed's `NodePhotoPost`
/// values in the order `GET /photo-posts` returns them
/// (newest first); the slideshow never re-sorts.
final class PhotoWallSlideshowTests: XCTestCase {

    private func posts(_ blobIds: [String]) -> [NodePhotoPost] {
        blobIds.map { NodePhotoPost(blob_id: $0) }
    }

    func testStartsOnFirstFeedPhoto() {
        let wall = PhotoWallSlideshow()
        let feed = posts(["a", "b", "c"])
        XCTAssertEqual(wall.currentIndex, 0)
        XCTAssertFalse(wall.isPaused)
        XCTAssertEqual(wall.currentPost(in: feed)?.blob_id, "a")
    }

    func testAutoAdvanceFollowsFeedOrderAndWrapsToStart() {
        var wall = PhotoWallSlideshow()
        let feed = posts(["newest", "middle", "oldest"])
        wall.tick(count: feed.count)
        XCTAssertEqual(wall.currentPost(in: feed)?.blob_id, "middle")
        wall.tick(count: feed.count)
        XCTAssertEqual(wall.currentPost(in: feed)?.blob_id, "oldest")
        wall.tick(count: feed.count)
        XCTAssertEqual(wall.currentIndex, 0)
        XCTAssertEqual(wall.currentPost(in: feed)?.blob_id, "newest")
    }

    func testAdvanceIntervalIsSixSeconds() {
        XCTAssertEqual(PhotoWallSlideshow.advanceInterval, 6, accuracy: 0.001)
    }

    func testManualAdvanceWrapsAndGoBackWrapsFromFirstToLast() {
        var wall = PhotoWallSlideshow()
        let feed = posts(["a", "b", "c"])
        wall.goBack(count: feed.count)
        XCTAssertEqual(wall.currentPost(in: feed)?.blob_id, "c")
        wall.advance(count: feed.count)
        XCTAssertEqual(wall.currentPost(in: feed)?.blob_id, "a")
        wall.advance(count: feed.count)
        wall.advance(count: feed.count)
        XCTAssertEqual(wall.currentPost(in: feed)?.blob_id, "c")
        wall.goBack(count: feed.count)
        XCTAssertEqual(wall.currentPost(in: feed)?.blob_id, "b")
    }

    func testEmptyAndSinglePhotoWallsAreSafe() {
        var wall = PhotoWallSlideshow()
        XCTAssertNil(wall.currentPost(in: []))
        wall.tick(count: 0)
        wall.advance(count: 0)
        wall.goBack(count: 0)
        XCTAssertEqual(wall.currentIndex, 0)
        let single = posts(["only"])
        wall.tick(count: single.count)
        XCTAssertEqual(wall.currentPost(in: single)?.blob_id, "only")
        wall.advance(count: single.count)
        XCTAssertEqual(wall.currentPost(in: single)?.blob_id, "only")
        wall.goBack(count: single.count)
        XCTAssertEqual(wall.currentPost(in: single)?.blob_id, "only")
    }

    func testPauseBlocksAutoAdvanceAndResumeRestoresIt() {
        var wall = PhotoWallSlideshow()
        let feed = posts(["a", "b", "c"])
        wall.setPaused(true)
        XCTAssertTrue(wall.isPaused)
        wall.tick(count: feed.count)
        wall.tick(count: feed.count)
        XCTAssertEqual(wall.currentPost(in: feed)?.blob_id, "a")
        wall.togglePause()
        XCTAssertFalse(wall.isPaused)
        wall.tick(count: feed.count)
        XCTAssertEqual(wall.currentPost(in: feed)?.blob_id, "b")
        wall.togglePause()
        XCTAssertTrue(wall.isPaused)
        wall.tick(count: feed.count)
        XCTAssertEqual(wall.currentPost(in: feed)?.blob_id, "b")
    }

    func testManualAdvanceMovesWhilePausedAndStaysPaused() {
        var wall = PhotoWallSlideshow()
        let feed = posts(["a", "b", "c"])
        wall.setPaused(true)
        wall.advance(count: feed.count)
        XCTAssertTrue(wall.isPaused)
        XCTAssertEqual(wall.currentPost(in: feed)?.blob_id, "b")
        wall.goBack(count: feed.count)
        XCTAssertTrue(wall.isPaused)
        XCTAssertEqual(wall.currentPost(in: feed)?.blob_id, "a")
    }

    func testManualAdvanceResetsAutoAdvanceTimer() {
        var wall = PhotoWallSlideshow()
        let feed = posts(["a", "b", "c"])
        let startEpoch = wall.timerEpoch
        wall.tick(count: feed.count)
        XCTAssertEqual(wall.timerEpoch, startEpoch,
                       "an auto tick must not reset its own timer")
        wall.advance(count: feed.count)
        XCTAssertEqual(wall.timerEpoch, startEpoch + 1,
                       "manual advance bumps the epoch the view keys its sleep on")
        wall.goBack(count: feed.count)
        XCTAssertEqual(wall.timerEpoch, startEpoch + 2,
                       "manual go-back also resets the timer")
        wall.togglePause()
        wall.togglePause()
        XCTAssertEqual(wall.timerEpoch, startEpoch + 2,
                       "pause alone does not move the photo, so no extra reset")
    }

    func testClampWhenWallShrinks() {
        var wall = PhotoWallSlideshow()
        let feed = posts(["a", "b", "c"])
        wall.advance(count: feed.count)
        wall.advance(count: feed.count)
        XCTAssertEqual(wall.currentIndex, 2)
        wall.clamp(count: 1)
        XCTAssertEqual(wall.currentIndex, 0)
        wall.clamp(count: 0)
        XCTAssertEqual(wall.currentIndex, 0)
        XCTAssertNil(wall.currentPost(in: []))
    }

    /// The slideshow consumes the feed's decode path: a
    /// captured `/photo-posts` payload shape (including a
    /// legacy null-`post_id` row) decoded as `[NodePhotoPost]`
    /// keeps its newest-first order through a full rotation.
    func testSlideshowKeepsDecodedPhotoPostsOrder() throws {
        let blobA = String(repeating: "ab", count: 32)
        let blobB = String(repeating: "ef", count: 32)
        let member = String(repeating: "11", count: 32)
        let device = String(repeating: "22", count: 32)
        let json = """
        [{"post_id":"ffaca064bc391b900b50abe9f8aab18d","blob_id":"\(blobA)","caption":"Beach day","poster_member_pubkey":"\(member)","poster_device_pubkey":"\(device)","created_at":1700000100,"blob_created_at":1700000050,"size":12345,"kind":"photo","filename":"a.jpg","comment_count":3},{"post_id":null,"blob_id":"\(blobB)","caption":"","poster_member_pubkey":"\(member)","poster_device_pubkey":"\(device)","created_at":1700000000,"blob_created_at":1700000000,"size":10,"kind":"photo","filename":"b.jpg","comment_count":0}]
        """
        let decoded = try JSONDecoder().decode([NodePhotoPost].self, from: Data(json.utf8))
        XCTAssertEqual(decoded.count, 2)
        var wall = PhotoWallSlideshow()
        XCTAssertEqual(wall.currentPost(in: decoded)?.blob_id, blobA)
        XCTAssertEqual(wall.currentPost(in: decoded)?.caption, "Beach day")
        XCTAssertEqual(wall.currentPost(in: decoded)?.comment_count, 3)
        wall.tick(count: decoded.count)
        XCTAssertEqual(wall.currentPost(in: decoded)?.blob_id, blobB)
        XCTAssertNil(wall.currentPost(in: decoded)?.post_id)
        wall.tick(count: decoded.count)
        XCTAssertEqual(wall.currentPost(in: decoded)?.blob_id, blobA)
    }
}

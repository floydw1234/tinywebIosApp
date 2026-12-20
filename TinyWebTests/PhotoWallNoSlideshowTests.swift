import Foundation
import XCTest
@testable import TinyWeb

/// Static photo wall wiring after removing the auto-rotating
/// slideshow: no slideshow entry points in app sources, and
/// the feed/detail navigation paths stay intact.
final class PhotoWallNoSlideshowTests: XCTestCase {

  private var repoRoot: URL {
    URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent()
      .deletingLastPathComponent()
  }

  private func appSource(_ relative: String) throws -> String {
    let url = repoRoot.appendingPathComponent(relative)
    return try String(contentsOf: url, encoding: .utf8)
  }

  // MARK: No slideshow in app sources

  func testNoSlideshowRemainsInAppSources() throws {
    for path in [
      "TinyWeb/UI/House.swift",
      "TinyWeb/UI/HouseViews.swift",
      "TinyWeb/UI/PhotoWallViews.swift",
      "TinyWeb/UI/AppModel.swift",
      "TinyWeb/UI/GamesModel.swift",
      "TinyWeb/UI/PhotoWallModel.swift",
    ] {
      let text = try appSource(path)
      XCTAssertFalse(
        text.contains("Slideshow"),
        "\(path) must not mention Slideshow")
      XCTAssertFalse(
        text.lowercased().contains("slideshow"),
        "\(path) must not mention slideshow")
      XCTAssertFalse(
        text.contains("photoWallSlideshow"),
        "\(path) must not mention photoWallSlideshow")
    }
  }

  // MARK: Static wall wiring (mirrors Android PhotosUiTest style)

  func testLivingRoomShowsSinglePhotoWallTile() throws {
    let house = try appSource("TinyWeb/UI/HouseViews.swift")
    let livingStart = try XCTUnwrap(house.range(of: "struct LivingRoomView"))
    let livingEnd = try XCTUnwrap(
      house.range(of: "private var otherGroupsBar", range: livingStart.lowerBound..<house.endIndex))
    let living = String(house[livingStart.lowerBound..<livingEnd.lowerBound])
    XCTAssertTrue(living.contains("FeatureRegistry.isPhotoWallVisible"))
    XCTAssertTrue(living.contains("photoWallTile"))
    XCTAssertFalse(living.contains("photoWallSlideshowTile"))
    XCTAssertTrue(living.contains("Text(\"Photo Wall\")"))
    XCTAssertTrue(living.contains("model.photoWall.unseenPhotoCount"))
    XCTAssertTrue(living.contains("refreshPhotoPosts"))
  }

  func testHouseRoutesPhotoWallNotSlideshow() throws {
    let house = try appSource("TinyWeb/UI/House.swift")
    XCTAssertTrue(house.contains("case photoWall"))
    XCTAssertFalse(house.contains("photoWallSlideshow"))
    let views = try appSource("TinyWeb/UI/HouseViews.swift")
    XCTAssertTrue(views.contains("case .photoWall:"))
    XCTAssertTrue(views.contains("PhotoWallFeedView(model: model)"))
    XCTAssertTrue(views.contains("HouseDestination.photoWall)"))
    XCTAssertTrue(views.contains("case .photo(let blobId):"))
    XCTAssertTrue(views.contains("PhotoDetailView(model: model"))
    XCTAssertFalse(views.contains("PhotoWallSlideshowView"))
  }

  func testPhotoWallFeedWordingRemains() throws {
    let wall = try appSource("TinyWeb/UI/PhotoWallViews.swift")
    XCTAssertTrue(wall.contains("struct PhotoWallFeedView"))
    XCTAssertTrue(wall.contains("struct PhotoDetailView"))
    XCTAssertTrue(wall.contains("\"No photos on the wall yet.\""))
    XCTAssertTrue(wall.contains("Photos couldn't load:"))
    XCTAssertTrue(wall.contains("\"This photo couldn't load.\""))
    XCTAssertTrue(wall.contains("\"Try again\""))
    XCTAssertFalse(wall.contains("isIdleTimerDisabled"))
    XCTAssertFalse(wall.contains("\"Paused\""))
  }

  /// Feed decode order is unchanged; covered here so removing
  /// slideshow rotation tests does not drop this contract.
  func testDecodedPhotoPostsKeepNewestFirstOrder() throws {
    let blobA = String(repeating: "ab", count: 32)
    let blobB = String(repeating: "ef", count: 32)
    let member = String(repeating: "11", count: 32)
    let device = String(repeating: "22", count: 32)
    let json = """
      [{"post_id":"ffaca064bc391b900b50abe9f8aab18d","blob_id":"\(blobA)","caption":"Beach day","poster_member_pubkey":"\(member)","poster_device_pubkey":"\(device)","created_at":1700000100,"blob_created_at":1700000050,"size":12345,"kind":"photo","filename":"a.jpg","comment_count":3},{"post_id":null,"blob_id":"\(blobB)","caption":"","poster_member_pubkey":"\(member)","poster_device_pubkey":"\(device)","created_at":1700000000,"blob_created_at":1700000000,"size":10,"kind":"photo","filename":"b.jpg","comment_count":0}]
      """
    let decoded = try JSONDecoder().decode([NodePhotoPost].self, from: Data(json.utf8))
    XCTAssertEqual(decoded.count, 2)
    XCTAssertEqual(decoded[0].blob_id, blobA)
    XCTAssertEqual(decoded[0].caption, "Beach day")
    XCTAssertEqual(decoded[1].blob_id, blobB)
    XCTAssertNil(decoded[1].post_id)
  }
}
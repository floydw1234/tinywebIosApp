import Foundation
import XCTest
@testable import TinyWeb

/// Group chat as a tile on both home scopes (grouptile slice):
/// the bulletin chat no longer auto-shows in the living room;
/// a tile links to the one `GroupThreadView`. Static probes in
/// the PhotoWallNoSlideshowTests style, plus the pure layout
/// rule the tile keys off. The Mac suite runs these; on Linux
/// `grouptile_probe.py` mirrors the static checks.
final class GroupTileTests: XCTestCase {

  private var repoRoot: URL {
    URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent()
      .deletingLastPathComponent()
  }

  private func appSource(_ relative: String) throws -> String {
    let url = repoRoot.appendingPathComponent(relative)
    return try String(contentsOf: url, encoding: .utf8)
  }

  private func livingRoomSlice(_ house: String) throws -> String {
    let start = try XCTUnwrap(house.range(of: "struct LivingRoomView"))
    let end = try XCTUnwrap(
      house.range(of: "private var otherGroupsBar", range: start.lowerBound..<house.endIndex))
    return String(house[start.lowerBound..<end.lowerBound])
  }

  // MARK: Tile present, auto-shown chat gone (both scopes share this room)

  func testLivingRoomShowsGroupChatTileNotEmbeddedChat() throws {
    let living = try livingRoomSlice(appSource("TinyWeb/UI/HouseViews.swift"))
    XCTAssertTrue(living.contains("groupChatTile(bulletin: bulletin)"))
    XCTAssertTrue(living.contains("private func groupChatTile(bulletin: NodeGroup)"))
    XCTAssertTrue(living.contains("NavigationLink(value: model.destination(.group(bulletin.group_id)))"))
    XCTAssertTrue(living.contains("RoomBadge(count: model.badge(for: .group(bulletin.group_id)))"))
    XCTAssertTrue(living.contains("groupChatTileTitle"))
    XCTAssertFalse(
      living.contains("GroupThreadView(model: model, group: bulletin)"),
      "the bulletin chat must not auto-show embedded in the living room")
  }

  func testTileTitlesCoverBothScopes() throws {
    let living = try livingRoomSlice(appSource("TinyWeb/UI/HouseViews.swift"))
    XCTAssertTrue(living.contains("NeighborhoodPolicy.groupChatTitle : \"Family Chat\""))
    XCTAssertTrue(living.contains("model.isClanFamily"))
    // The no-bulletin empty states stay, one per scope.
    XCTAssertTrue(living.contains("\"No Group Chat Yet\" : \"No Family Chat Yet\""))
  }

  func testBothHomeSurfacesReachTheTileRoom() throws {
    let houseViews = try appSource("TinyWeb/UI/HouseViews.swift")
    // Family home: the Living Room card.
    XCTAssertTrue(houseViews.contains("destination: .livingRoom, room: .livingRoom"))
    XCTAssertTrue(houseViews.contains("case .livingRoom:"))
    XCTAssertTrue(houseViews.contains("LivingRoomView(model: model)"))
    // Neighborhood home: the Bulletin Board card, same room.
    let hoodViews = try appSource("TinyWeb/UI/NeighborhoodViews.swift")
    XCTAssertTrue(hoodViews.contains("destination: .livingRoom"))
    XCTAssertTrue(hoodViews.contains("title: \"Bulletin Board\""))
  }

  // MARK: One chat presentation owner

  func testTileOpensTheOneGroupThreadView() throws {
    let views = try appSource("TinyWeb/UI/HouseViews.swift")
    XCTAssertTrue(views.contains("case .group(let groupId):"))
    XCTAssertTrue(views.contains("GroupThreadView(model: model, group: group)"))
    let chat = try appSource("TinyWeb/UI/ChatViews.swift")
    XCTAssertEqual(chat.components(separatedBy: "struct GroupThreadView").count - 1, 1)
    XCTAssertTrue(chat.contains("GroupThreadView(model: model, group: group)"))
    // No second chat surface was built for the tile.
    XCTAssertFalse(views.contains("struct GroupChatTileView"))
    XCTAssertFalse(chat.contains("struct BulletinChatView"))
  }

  func testGroupRouteCoversTheBulletin() throws {
    let house = try appSource("TinyWeb/UI/House.swift")
    XCTAssertTrue(house.contains("case group(String) // group id hex (any group, bulletin included)"))
    // Neighborhood taps stay in the neighborhood via destination(_:).
    let model = try appSource("TinyWeb/UI/AppModel.swift")
    XCTAssertTrue(model.contains("return .inNeighborhood(neighborhood.hoodBaseURLString, room)"))
  }

  // MARK: Badge clears where the chat is read, not on the hub

  func testBadgeClearsOnChatOpenNotOnLivingRoomHub() throws {
    let views = try appSource("TinyWeb/UI/HouseViews.swift")
    let living = try livingRoomSlice(views)
    XCTAssertFalse(
      living.contains("sawHouseRoom"),
      "entering the hub must no longer clear the badge the tile carries")
    let messages = try appSource("TinyWeb/UI/MessagesModel.swift")
    XCTAssertTrue(messages.contains("host.sawHouseRoom(\n                .group(group.group_id)"))
  }

  // MARK: The layout rule the tile keys off

  func testBulletinGroupIsTheTileTargetInBothScopes() {
    let member = String(repeating: "aa", count: 32)
    let bulletin = NodeGroup(
      group_id: "02", name: "Board", creator: member, created_at: 1,
      members: [member], bulletin: true)
    let other = NodeGroup(
      group_id: "03", name: "Club", creator: member, created_at: 1,
      members: [member])
    XCTAssertEqual(HouseViewModel.bulletinGroup(groups: [other, bulletin])?.group_id, "02")
    XCTAssertEqual(
      HouseViewModel.otherGroups(groups: [other, bulletin], bulletin: bulletin).map(\.group_id),
      ["03"])
    XCTAssertNil(HouseViewModel.bulletinGroup(groups: [other]))
  }
}

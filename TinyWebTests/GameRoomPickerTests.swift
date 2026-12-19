import Foundation
import XCTest
@testable import TinyWeb

/// Game-room wiring after "tapping a game tile does nothing"
/// (Dec 17, 2026): the picker opens as a sheet (inline below the
/// shelf it rendered off-screen), set-out errors are pinned where
/// they can be seen, and no set-out returns quietly when the
/// phone has no signed client.
final class GameRoomPickerTests: XCTestCase {

  private var repoRoot: URL {
    URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent()
      .deletingLastPathComponent()
  }

  private func appSource(_ relative: String) throws -> String {
    try String(contentsOf: repoRoot.appendingPathComponent(relative), encoding: .utf8)
  }

  private func roomBody(_ text: String) throws -> Substring {
    let start = try XCTUnwrap(text.range(of: "struct GameRoomView: View {"))
    let end = try XCTUnwrap(text.range(of: "/// SF Symbol (or the chess glyph)", range: start.upperBound..<text.endIndex))
    return text[start.upperBound..<end.lowerBound]
  }

  func testPickerIsASheetNotAnInlineSection() throws {
    let body = try roomBody(try appSource("TinyWeb/UI/GameViews.swift"))
    XCTAssertTrue(body.contains(".sheet(isPresented: pickerShown)"))
    let stack = try XCTUnwrap(body.range(of: "ScrollView {"))
    let sheet = try XCTUnwrap(body.range(of: ".sheet(isPresented: pickerShown)"))
    let inline = body[stack.lowerBound..<sheet.lowerBound]
    XCTAssertFalse(inline.contains("pickerSection"), "the picker must not sit inline in the room's scroll")
  }

  func testErrorBannerIsPinnedAboveTheScroll() throws {
    let body = try roomBody(try appSource("TinyWeb/UI/GameViews.swift"))
    XCTAssertTrue(body.contains(".safeAreaInset(edge: .top) { ErrorBanner(model: model) }"))
  }

  func testNoSetOutReturnsQuietlyWithoutAClient() throws {
    let text = try appSource("TinyWeb/UI/GamesModel.swift")
    for fn in ["func setOutTournament(", "func setOutTrivia(", "func setOutYahtzee(",
               "func setOutPromptGame(", "func setOutTelephone(", "private func setOut(gameKind"] {
      let start = try XCTUnwrap(text.range(of: fn), fn)
      // This function only: up to its closing brace at member indent.
      let end = try XCTUnwrap(text.range(of: "\n    }\n", range: start.upperBound..<text.endIndex), fn)
      let body = text[start.lowerBound..<end.lowerBound]
      XCTAssertTrue(body.contains("setOutClient(gameName:"), "\(fn) must use setOutClient")
      XCTAssertFalse(body.contains("guard let client = signedClient else { return }"), "\(fn) returns quietly")
    }
  }
}

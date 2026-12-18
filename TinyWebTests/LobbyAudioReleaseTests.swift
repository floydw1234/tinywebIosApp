import Foundation
import XCTest
@testable import TinyWeb

/// call-ios-no-audio (Dec 17, 2026): leaving the voice lobby must
/// really deactivate the OS audio session. Before, release only
/// told WebRTC (`audioSessionDidDeactivate`), the AVAudioSession
/// stayed active, and a later CallKit call could start on it
/// without ever getting didActivate, which leaves CallAudioGate
/// shut. Source check: RTCAudioSession side effects need a
/// device to observe.
final class LobbyAudioReleaseTests: XCTestCase {

  private var repoRoot: URL {
    URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent()
      .deletingLastPathComponent()
  }

  func testReleaseBalancesBothClaimActivationsAndDeactivatesTheOSSession() throws {
    let text = try String(
      contentsOf: repoRoot.appendingPathComponent("TinyWeb/Calls/LobbyAudioEngine.swift"),
      encoding: .utf8)
    let start = try XCTUnwrap(text.range(of: "public static func releaseSession()"))
    let end = try XCTUnwrap(text.range(of: "public func setMuted", range: start.upperBound..<text.endIndex))
    let body = String(text[start.upperBound..<end.lowerBound])
    // The claim activates twice; release balances each in turn.
    let balanceConfig = try XCTUnwrap(body.range(of: "try rtcSession.setActive(false)"))
    let balanceExternal = try XCTUnwrap(body.range(of: "rtcSession.audioSessionDidDeactivate(rtcSession.session)"))
    let osOff = try XCTUnwrap(body.range(of: "rtcSession.session.setActive(false, options: [.notifyOthersOnDeactivation])"))
    XCTAssertLessThan(balanceConfig.lowerBound, balanceExternal.lowerBound)
    XCTAssertLessThan(balanceExternal.lowerBound, osOff.lowerBound)
    // All of it under the configuration lock.
    let unlock = try XCTUnwrap(body.range(of: "rtcSession.unlockForConfiguration()", options: .backwards))
    XCTAssertLessThan(osOff.lowerBound, unlock.lowerBound)
  }
}

import Foundation
import XCTest
@testable import TinyWeb

/// Backgammon on the game foundation: derived dice, the
/// opening, blocked points, hits, the bar, bearing off, and
/// the fold.
final class BackgammonTests: XCTestCase {

    private let p0 = String(repeating: "11", count: 32)
    private let p1 = String(repeating: "33", count: 32)
    private let gameIdData = Data((0..<16).map { UInt8($0) })
    private var gameIdHex: String { gameIdData.twHex }

    private func custom(
        points: [Int], bar: [Int] = [0, 0], off: [Int] = [0, 0],
        diceIndex: Int = 40, remaining: [Int], seatToMove: Int = 0
    ) -> BackgammonState {
        BackgammonState(
            gameId: gameIdData, points: points, bar: bar, off: off,
            diceIndex: diceIndex, remaining: remaining, seatToMove: seatToMove
        )
    }

    private func emptyPoints() -> [Int] { [Int](repeating: 0, count: 24) }

    func testDiceArePinnedAcrossPlatforms() {
        // Reference vector for game id 0..15 — Android must
        // roll the identical stream.
        XCTAssertEqual((0..<10).map { Backgammon.die(gameId: gameIdData, index: $0) },
                       [2, 4, 6, 5, 2, 5, 4, 6, 1, 2])
    }

    func testInitialState() {
        let s = Backgammon.initialState(gameId: gameIdData)
        XCTAssertEqual(s.points[23], 2)
        XCTAssertEqual(s.points[12], 5)
        XCTAssertEqual(s.points[7], 3)
        XCTAssertEqual(s.points[5], 5)
        XCTAssertEqual(s.points[0], -2)
        XCTAssertEqual(s.points[11], -5)
        XCTAssertEqual(s.points[16], -3)
        XCTAssertEqual(s.points[18], -5)
        XCTAssertEqual(s.points.reduce(0) { $0 + max($1, 0) }, 15)
        XCTAssertEqual(s.points.reduce(0) { $0 + max(-$1, 0) }, 15)
        XCTAssertEqual(s.seatToMove, 0)
        XCTAssertEqual(s.remaining, [2, 4]) // pinned dice 0,1
        XCTAssertEqual(s.diceIndex, 2)
    }

    func testOpeningMovesAndTurnHandover() {
        var s = Backgammon.initialState(gameId: gameIdData)
        let legal = Backgammon.legalMoves(state: s)
        XCTAssertTrue(legal.contains(.init(from: 23, to: 21)))
        XCTAssertTrue(legal.contains(.init(from: 5, to: 1)))
        XCTAssertFalse(legal.contains(.init(from: 0, to: 2))) // seat 1's checkers
        s = Backgammon.apply(state: s, move: .init(from: 23, to: 21))!
        XCTAssertEqual(s.points[23], 1)
        XCTAssertEqual(s.points[21], 1)
        XCTAssertEqual(s.remaining, [4])
        XCTAssertEqual(s.seatToMove, 0)
        s = Backgammon.apply(state: s, move: .init(from: 12, to: 8))!
        XCTAssertEqual(s.seatToMove, 1)
        // Handover draws the next pair at once: pinned
        // dice 2,3 are 6 and 5.
        XCTAssertEqual(s.remaining, [6, 5])
        XCTAssertEqual(s.diceIndex, 4)
    }

    func testBlockedPointIsIllegal() {
        var points = emptyPoints()
        points[10] = 1 // seat 0
        points[8] = -2 // seat 1 block
        let s = custom(points: points, remaining: [2])
        XCTAssertFalse(Backgammon.legalMoves(state: s).contains(.init(from: 10, to: 8)))
        XCTAssertNil(Backgammon.apply(state: s, move: .init(from: 10, to: 8)))
    }

    func testHittingABlotSendsItToTheBar() {
        var points = emptyPoints()
        points[10] = 1
        points[8] = -1 // a blot
        var s = custom(points: points, remaining: [2])
        s = Backgammon.apply(state: s, move: .init(from: 10, to: 8))!
        XCTAssertEqual(s.points[8], 1)
        XCTAssertEqual(s.bar[1], 1)
    }

    func testBarCheckersEnterFirst() {
        var points = emptyPoints()
        points[10] = 3 // seat 0 checkers elsewhere
        points[21] = -2 // entry point for a 3 is blocked
        var s = custom(points: points, bar: [1, 0], remaining: [3, 5])
        // Only bar moves, and only the 5 (to 19) can land.
        XCTAssertEqual(Backgammon.legalMoves(state: s), [.init(from: 24, to: 19)])
        s = Backgammon.apply(state: s, move: .init(from: 24, to: 19))!
        XCTAssertEqual(s.bar[0], 0)
        XCTAssertEqual(s.points[19], 1)
        XCTAssertEqual(s.remaining, [3])
        // The leftover 3 now moves a board checker — but the
        // only ones are on 19 and 10: 19→16 and 10→7 exist.
        XCTAssertTrue(Backgammon.canMove(state: s))
    }

    func testBearingOffExactAndOversize() {
        var points = emptyPoints()
        points[2] = 1
        points[0] = 1
        // Exact: the 3 bears off the checker on 2.
        var s = custom(points: points, off: [13, 0], remaining: [3])
        XCTAssertTrue(Backgammon.legalMoves(state: s).contains(.init(from: 2, to: 25)))
        // Oversize may not skip the farther checker on 2.
        XCTAssertFalse(Backgammon.legalMoves(state: s).contains(.init(from: 0, to: 25)))
        // Once 2 is empty, the 3 bears off from 0.
        var points2 = emptyPoints()
        points2[0] = 1
        s = custom(points: points2, off: [14, 0], remaining: [3])
        XCTAssertTrue(Backgammon.legalMoves(state: s).contains(.init(from: 0, to: 25)))
        let after = Backgammon.apply(state: s, move: .init(from: 0, to: 25))!
        XCTAssertEqual(after.off[0], 15)
        XCTAssertEqual(Backgammon.winner(state: after), 0)
    }

    func testBearingOffNeedsEveryoneHome() {
        var points = emptyPoints()
        points[2] = 1
        points[9] = 1 // still outside the home board
        let s = custom(points: points, off: [13, 0], remaining: [3])
        XCTAssertFalse(Backgammon.legalMoves(state: s).contains(.init(from: 2, to: 25)))
    }

    func testEndTurnOnlyWhenStuck() {
        var points = emptyPoints()
        points[10] = 1
        points[4] = -2 // 6 away, blocked
        points[9] = -2
        points[8] = -2
        points[7] = -2
        points[6] = -2
        points[5] = -2 // every landing from 10 with a 6 is fine — use die 6: 10→4 blocked
        var s = custom(points: points, diceIndex: 2, remaining: [6])
        XCTAssertFalse(Backgammon.canMove(state: s))
        let next = Backgammon.endTurn(state: s)!
        XCTAssertEqual(next.seatToMove, 1)
        XCTAssertEqual(next.remaining, [6, 5]) // pinned dice 2,3
        // And while a move exists, ending is refused.
        s = Backgammon.initialState(gameId: gameIdData)
        XCTAssertNil(Backgammon.endTurn(state: s))
    }

    func testDoublesPlayFour() {
        var points = emptyPoints()
        points[10] = 2
        let s = custom(points: points, remaining: [3, 3, 3, 3])
        XCTAssertEqual(Backgammon.legalMoves(state: s), [.init(from: 10, to: 7)])
        let after = Backgammon.apply(state: s, move: .init(from: 10, to: 7))!
        XCTAssertEqual(after.remaining, [3, 3, 3])
    }

    func testMoveEncoding() {
        XCTAssertEqual(Backgammon.encodeMove(.init(from: 24, to: 19)), Data([24, 19]))
        XCTAssertEqual(Backgammon.decodeMove(Data([24, 19])), .init(from: 24, to: 19))
        XCTAssertEqual(Backgammon.decodeMove(Data([3, 25])), .init(from: 3, to: 25))
        XCTAssertNil(Backgammon.decodeMove(Data([25, 3])))
        XCTAssertNil(Backgammon.decodeMove(Data([3, 24])))
        XCTAssertNil(Backgammon.decodeMove(Data([1, 2, 3])))
        XCTAssertTrue(Backgammon.isEndTurn(Backgammon.encodeEndTurn()))
        XCTAssertFalse(Backgammon.isEndTurn(Data([255, 0])))
    }

    // MARK: - Fold

    private func row(
        seq: UInt64, kind: String, actor: String,
        players: [String] = [], payload: String = "", gameKind: String = ""
    ) -> NodeGameRecord {
        NodeGameRecord(
            game_id: gameIdHex, seq: seq, kind: kind, game_kind: gameKind,
            actor_member_pubkey: actor, actor_device_pubkey: actor,
            players: players, payload: payload, created_at: 1_700_000_000 + seq
        )
    }

    func testFoldSetoutAndOpeningMove() {
        let g = GameFold.fold(gameIdHex: gameIdHex, records: [
            row(seq: 0, kind: "setout", actor: p0, players: [p0, p1], gameKind: "backgammon"),
            row(seq: 1, kind: "move", actor: p0,
                payload: Backgammon.encodeMove(.init(from: 23, to: 21)).twHex),
        ])
        XCTAssertEqual(g?.backgammon?.points[21], 1)
        XCTAssertEqual(g?.backgammon?.remaining, [4])
        XCTAssertEqual(g?.seatToMove, 0)
        XCTAssertEqual(g?.lastMoveActorHex, p0)
    }

    func testFoldRefusesEarlyEndTurn() {
        let g = GameFold.fold(gameIdHex: gameIdHex, records: [
            row(seq: 0, kind: "setout", actor: p0, players: [p0, p1], gameKind: "backgammon"),
            row(seq: 1, kind: "move", actor: p0, payload: Backgammon.encodeEndTurn().twHex),
        ])
        XCTAssertEqual(g?.seatToMove, 0) // moves remained, so the turn stayed
        XCTAssertEqual(g?.backgammon?.remaining, [2, 4])
    }
}

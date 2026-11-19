import Foundation
import XCTest
@testable import TinyWeb

/// Dominoes on the game foundation: the derived deal, chain
/// play, draws and passes, blocked games, and the fold.
final class DominoesTests: XCTestCase {

    private let p0 = String(repeating: "11", count: 32)
    private let p1 = String(repeating: "33", count: 32)
    private let gameIdData = Data((0..<16).map { UInt8($0) })
    private var gameIdHex: String { gameIdData.twHex }

    func testFaces() {
        XCTAssertEqual(Dominoes.faces(0).0, 0)
        XCTAssertEqual(Dominoes.faces(0).1, 0)
        XCTAssertEqual(Dominoes.faces(2).0, 1)
        XCTAssertEqual(Dominoes.faces(2).1, 1)
        XCTAssertEqual(Dominoes.faces(27).0, 6)
        XCTAssertEqual(Dominoes.faces(27).1, 6)
        XCTAssertEqual(Dominoes.pipTotal(27), 12)
    }

    func testDealIsDeterministicAndComplete() {
        let a = Dominoes.deal(gameId: gameIdData)
        let b = Dominoes.deal(gameId: gameIdData)
        XCTAssertEqual(a.hand0, b.hand0)
        XCTAssertEqual(a.hand1, b.hand1)
        XCTAssertEqual(a.boneyard, b.boneyard)
        // Pinned cross-platform vector (game id 0..15): the
        // Android module must deal the identical hands.
        XCTAssertEqual(a.hand0, [3, 18, 24, 4, 15, 19, 22])
        XCTAssertEqual(a.hand1, [16, 20, 10, 0, 25, 6, 9])
        XCTAssertEqual(a.boneyard, [1, 14, 27, 8, 23, 26, 17, 11, 2, 13, 5, 7, 12, 21])
        XCTAssertEqual(a.hand0.count, 7)
        XCTAssertEqual(a.hand1.count, 7)
        XCTAssertEqual(a.boneyard.count, 14)
        XCTAssertEqual((a.hand0 + a.hand1 + a.boneyard).sorted(), [Int](0..<28))
        let other = Dominoes.deal(gameId: Data((16..<32).map { UInt8($0) }))
        XCTAssertNotEqual(a.hand0 + a.hand1 + a.boneyard, other.hand0 + other.hand1 + other.boneyard)
    }

    func testMoveEncoding() {
        XCTAssertEqual(Dominoes.encodeMove(.init(action: 5, end: 1)), Data([5, 1]))
        XCTAssertEqual(Dominoes.decodeMove(Data([5, 1])), .init(action: 5, end: 1))
        XCTAssertEqual(Dominoes.decodeMove(Data([28])), .init(action: 28))
        XCTAssertEqual(Dominoes.decodeMove(Data([29])), .init(action: 29))
        XCTAssertNil(Dominoes.decodeMove(Data([28, 0])))
        XCTAssertNil(Dominoes.decodeMove(Data([30])))
        XCTAssertNil(Dominoes.decodeMove(Data([5, 2])))
        XCTAssertNil(Dominoes.decodeMove(Data()))
    }

    /// Tile ids used below: 0=(0,0) 3=(0,2) 6=(0,3) 15=(0,5)
    /// 17=(2,5) 20=(5,5) 27=(6,6).
    private func state(
        hand0: [Int], hand1: [Int], boneyard: [Int] = [], chain: [[Int]] = [], passes: Int = 0
    ) -> DominoState {
        DominoState(hands: [hand0, hand1], boneyard: boneyard, chain: chain, passes: passes)
    }

    func testLeadAndMatchBothEnds() {
        var s = state(hand0: [15, 0], hand1: [17, 27]) // (0,5) and (2,5),(6,6)
        XCTAssertTrue(s.isLegal(.init(action: 15), seat: 0))
        s = s.applying(.init(action: 15), seat: 0)
        XCTAssertEqual(s.chain, [[0, 5]])
        XCTAssertEqual(s.leftOpen, 0)
        XCTAssertEqual(s.rightOpen, 5)
        // Seat 1 plays (2,5) on the right: displayed as-is.
        XCTAssertTrue(s.isLegal(.init(action: 17, end: 1), seat: 1))
        s = s.applying(.init(action: 17, end: 1), seat: 1)
        XCTAssertEqual(s.chain, [[0, 5], [5, 2]])
        XCTAssertEqual(s.rightOpen, 2)
        // (6,6) matches neither 0 nor 2.
        XCTAssertFalse(s.isLegal(.init(action: 27, end: 0), seat: 1))
        XCTAssertFalse(s.isLegal(.init(action: 27, end: 1), seat: 1))
    }

    func testLeftEndOrientation() {
        // Chain (0,5)-(5,2); play (0,3) id 8 on the left end 0:
        // the 0 touches the chain, displayed (3,0).
        var s = state(hand0: [6], hand1: [27], chain: [[0, 5], [5, 2]])
        XCTAssertTrue(s.isLegal(.init(action: 6, end: 0), seat: 0))
        s = s.applying(.init(action: 6, end: 0), seat: 0)
        XCTAssertEqual(s.chain, [[3, 0], [0, 5], [5, 2]])
        XCTAssertEqual(s.leftOpen, 3)
    }

    func testDrawOnlyWhenStuckAndKeepsTheTurn() {
        var s = state(hand0: [27], hand1: [0], boneyard: [3, 8], chain: [[0, 5], [5, 2]])
        // Seat 0 holds (6,6): no match on 0 or 2, so drawing
        // is legal; playing is not.
        XCTAssertTrue(s.isLegal(.init(action: Dominoes.drawAction), seat: 0))
        XCTAssertFalse(s.isLegal(.init(action: Dominoes.passAction), seat: 0))
        s = s.applying(.init(action: Dominoes.drawAction), seat: 0)
        XCTAssertEqual(s.hands[0], [27, 3]) // drew (0,2), front first
        XCTAssertEqual(s.boneyard, [8])
        // Now (0,2) matches the left end: draw no longer legal.
        XCTAssertFalse(s.isLegal(.init(action: Dominoes.drawAction), seat: 0))
        XCTAssertTrue(s.isLegal(.init(action: 3, end: 0), seat: 0))
    }

    func testPassAndBlockedGame() {
        var s = state(hand0: [27], hand1: [20], boneyard: [], chain: [[0, 5], [5, 2]])
        XCTAssertTrue(s.isLegal(.init(action: Dominoes.passAction), seat: 0))
        s = s.applying(.init(action: Dominoes.passAction), seat: 0)
        XCTAssertEqual(s.passes, 1)
        XCTAssertFalse(s.isDecided)
        XCTAssertTrue(s.isLegal(.init(action: Dominoes.passAction), seat: 1))
        s = s.applying(.init(action: Dominoes.passAction), seat: 1)
        XCTAssertTrue(s.isDecided)
        // (5,5) = 10 pips beats (6,6) = 12 pips: seat 1 wins.
        XCTAssertEqual(s.blockedWinner(), 1)
        XCTAssertFalse(s.isBlockedDraw)
    }

    func testBlockedDrawOnEqualPips() {
        let s = state(hand0: [20], hand1: [20], boneyard: [], chain: [[0, 5]], passes: 2)
        XCTAssertNil(s.blockedWinner())
        XCTAssertTrue(s.isBlockedDraw)
    }

    func testEmptyingTheHandWins() {
        var s = state(hand0: [15], hand1: [17, 27])
        s = s.applying(.init(action: 15), seat: 0)
        XCTAssertEqual(s.emptiedWinner, 0)
        XCTAssertTrue(s.isDecided)
        XCTAssertFalse(s.isLegal(.init(action: 17, end: 1), seat: 1))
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

    func testFoldSetoutDealsFromTheGameId() {
        let g = GameFold.fold(gameIdHex: gameIdHex, records: [
            row(seq: 0, kind: "setout", actor: p0, players: [p0, p1], gameKind: "dominoes"),
        ])
        let deal = Dominoes.deal(gameId: gameIdData)
        XCTAssertEqual(g?.domino?.hands[0], deal.hand0)
        XCTAssertEqual(g?.domino?.hands[1], deal.hand1)
        XCTAssertEqual(g?.domino?.boneyard, deal.boneyard)
        XCTAssertEqual(g?.seatToMove, 0)
        XCTAssertNil(g?.board)
        XCTAssertNil(g?.chess)
    }

    func testFoldPlaysTheLeadersFirstTile() {
        let deal = Dominoes.deal(gameId: gameIdData)
        let first = deal.hand0[0]
        let g = GameFold.fold(gameIdHex: gameIdHex, records: [
            row(seq: 0, kind: "setout", actor: p0, players: [p0, p1], gameKind: "dominoes"),
            row(seq: 1, kind: "move", actor: p0, payload: Dominoes.encodeMove(.init(action: first)).twHex),
        ])
        XCTAssertEqual(g?.domino?.chain.count, 1)
        XCTAssertEqual(g?.domino?.hands[0].count, 6)
        XCTAssertEqual(g?.seatToMove, 1)
        XCTAssertEqual(g?.lastMoveActorHex, p0)
    }

    func testFoldSkipsATileNotInHand() {
        let deal = Dominoes.deal(gameId: gameIdData)
        let notMine = deal.hand1[0] // seat 1's tile, played by seat 0
        let g = GameFold.fold(gameIdHex: gameIdHex, records: [
            row(seq: 0, kind: "setout", actor: p0, players: [p0, p1], gameKind: "dominoes"),
            row(seq: 1, kind: "move", actor: p0, payload: Dominoes.encodeMove(.init(action: notMine)).twHex),
        ])
        XCTAssertEqual(g?.domino?.chain.count, 0)
        XCTAssertEqual(g?.seatToMove, 0)
        XCTAssertEqual(g?.lastSeq, 1)
    }
}

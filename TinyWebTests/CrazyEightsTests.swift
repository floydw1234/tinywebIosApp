import Foundation
import XCTest
@testable import TinyWeb

/// Crazy Eights: the commit-reveal deck, play rules, and a
/// full greedy game through the fold.
final class CrazyEightsTests: XCTestCase {

    private let p0 = Data(repeating: 0x11, count: 32)
    private let p1 = Data(repeating: 0x33, count: 32)
    private var p0Hex: String { p0.twHex }
    private var p1Hex: String { p1.twHex }
    private let gameIdData = Data((0..<16).map { UInt8($0) })
    private var gameIdHex: String { gameIdData.twHex }
    private let salt0 = Data(repeating: 0xaa, count: 32)
    private let salt1 = Data(repeating: 0xbb, count: 32)
    private var players: [Data] { [p0, p1] }

    // MARK: - Engine (state applied directly)

    func testSaltCommitmentPin() {
        let c = CrazyEights.saltCommitment(gameId: gameIdData, member: p0, salt: salt0)
        XCTAssertEqual(c.twHex, "fe9aec6b6f56a72fb0e12d0b29acccaf53a394e172b9bcc4cf58bd8f3554ae3c")
    }

    private func dealtState() -> CrazyEightsState {
        var s = CrazyEightsState()
        XCTAssertTrue(s.apply(payload: CrazyEights.encodeCommit(
            CrazyEights.saltCommitment(gameId: gameIdData, member: p0, salt: salt0)),
            seat: 0, gameId: gameIdData, players: players))
        XCTAssertTrue(s.apply(payload: CrazyEights.encodeCommit(
            CrazyEights.saltCommitment(gameId: gameIdData, member: p1, salt: salt1)),
            seat: 1, gameId: gameIdData, players: players))
        XCTAssertTrue(s.apply(payload: CrazyEights.encodeReveal(salt0),
                              seat: 0, gameId: gameIdData, players: players))
        XCTAssertFalse(s.dealt)
        XCTAssertTrue(s.apply(payload: CrazyEights.encodeReveal(salt1),
                              seat: 1, gameId: gameIdData, players: players))
        XCTAssertTrue(s.dealt)
        return s
    }

    func testDealPin() {
        let s = dealtState()
        XCTAssertEqual(s.hands[0], [42, 14, 12, 19, 35, 43, 44])
        XCTAssertEqual(s.hands[1], [25, 0, 34, 26, 48, 24, 1])
        XCTAssertEqual(s.discard, [20])
        XCTAssertEqual(s.stock.count, 37)
        XCTAssertEqual(s.stock.first, 38)
        XCTAssertEqual(s.currentSuit, 1)
        // Every card appears exactly once across hands, stock, discard.
        let all = s.hands[0] + s.hands[1] + s.stock + s.discard
        XCTAssertEqual(Set(all).count, 52)
    }

    func testWrongSaltIsACaughtCheat() {
        var s = CrazyEightsState()
        XCTAssertTrue(s.apply(payload: CrazyEights.encodeCommit(
            CrazyEights.saltCommitment(gameId: gameIdData, member: p0, salt: salt0)),
            seat: 0, gameId: gameIdData, players: players))
        XCTAssertTrue(s.apply(payload: CrazyEights.encodeReveal(Data(repeating: 0x99, count: 32)),
                              seat: 0, gameId: gameIdData, players: players))
        XCTAssertEqual(s.cheatSeat, 0)
    }

    func testPlayRules() {
        var s = dealtState()
        // Starter is card 20: suit 1 (hearts), rank 7 — an 8,
        // but as the starter its printed suit rules.
        // Seat 0 hand: 42 (♣4), 14 (♥2), 12 (♠K), 19 (♥7),
        // 35 (♦10), 43 (♣5), 44 (♣6). Playable: the hearts.
        XCTAssertEqual(Set(s.playableCards(seat: 0)), Set([14, 19]))
        XCTAssertFalse(s.apply(payload: CrazyEights.encodePlay(card: 42, declaredSuit: nil),
                               seat: 0, gameId: gameIdData, players: players))
        // A normal play carrying a declared suit is refused.
        XCTAssertFalse(s.apply(payload: CrazyEights.encodePlay(card: 14, declaredSuit: 0),
                               seat: 0, gameId: gameIdData, players: players))
        // Draw while holding a playable card is refused.
        XCTAssertFalse(s.apply(payload: CrazyEights.encodeDraw(),
                               seat: 0, gameId: gameIdData, players: players))
        // Play the ♥2: suit stays hearts, turn passes.
        XCTAssertTrue(s.apply(payload: CrazyEights.encodePlay(card: 14, declaredSuit: nil),
                              seat: 0, gameId: gameIdData, players: players))
        XCTAssertEqual(s.turnSeat, 1)
        XCTAssertEqual(s.currentSuit, 1)
        XCTAssertEqual(s.topCard, 14)
    }

    func testEightNeedsADeclaredSuit() {
        var s = dealtState()
        s.hands[0] = [7, 30]
        s.discard = [0]   // ♠A on top, suit 0
        s.currentSuit = 0
        s.turnSeat = 0
        XCTAssertFalse(s.apply(payload: CrazyEights.encodePlay(card: 7, declaredSuit: nil),
                               seat: 0, gameId: gameIdData, players: players))
        XCTAssertTrue(s.apply(payload: CrazyEights.encodePlay(card: 7, declaredSuit: 2),
                              seat: 0, gameId: gameIdData, players: players))
        XCTAssertEqual(s.currentSuit, 2)
    }

    func testDrawKeepsTheTurnAndPassNeedsEmptyStock() {
        var s = dealtState()
        s.hands[0] = [42]            // ♣4: no match vs the ♥ starter
        s.stock = [22, 10]
        s.turnSeat = 0
        XCTAssertTrue(s.playableCards(seat: 0).isEmpty)
        XCTAssertFalse(s.apply(payload: CrazyEights.encodePass(),
                               seat: 0, gameId: gameIdData, players: players))
        XCTAssertTrue(s.apply(payload: CrazyEights.encodeDraw(),
                              seat: 0, gameId: gameIdData, players: players))
        XCTAssertEqual(s.turnSeat, 0)   // still my turn after drawing
        XCTAssertEqual(s.hands[0], [42, 22])
        // 22 is ♥10 — playable now, so another draw is refused.
        XCTAssertFalse(s.apply(payload: CrazyEights.encodeDraw(),
                               seat: 0, gameId: gameIdData, players: players))
    }

    func testAnEmptyStockIsRefilledFromThePileUnderTheTopCard() {
        var s = dealtState()
        // ♣4 in hand, nothing in the stock, ♥8 on top of three older cards.
        s.hands[0] = [42]
        s.stock = []
        s.discard = [3, 16, 29, 20]
        s.turnSeat = 0
        XCTAssertTrue(s.canDraw)
        XCTAssertTrue(s.apply(payload: CrazyEights.encodeDraw(),
                              seat: 0, gameId: gameIdData, players: players))
        XCTAssertEqual(s.discard, [20])
        XCTAssertEqual(s.currentSuit, 1)
        XCTAssertEqual(s.turnSeat, 0)
        XCTAssertEqual(s.stock.count, 2)
        let seed = CrazyEights.deckSeed(gameId: gameIdData, salt0: salt0, salt1: salt1)
        XCTAssertEqual(CrazyEights.reshuffled(deckSeed: seed, cards: [3, 16, 29]), [s.hands[0][1]] + s.stock)
    }

    func testWithNothingLeftToShuffleTheDrawIsRefusedAndThePlayerPasses() {
        var s = dealtState()
        s.hands[0] = [42]
        s.stock = []
        s.discard = [20]
        s.turnSeat = 0
        XCTAssertFalse(s.canDraw)
        XCTAssertFalse(s.apply(payload: CrazyEights.encodeDraw(),
                               seat: 0, gameId: gameIdData, players: players))
        XCTAssertTrue(s.apply(payload: CrazyEights.encodePass(),
                              seat: 0, gameId: gameIdData, players: players))
        XCTAssertEqual(s.turnSeat, 1)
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

    private func commitRevealRows() -> [NodeGameRecord] {
        [
            row(seq: 0, kind: "setout", actor: p0Hex, players: [p0Hex, p1Hex], gameKind: "crazyeights"),
            row(seq: 1, kind: "move", actor: p0Hex, payload: CrazyEights.encodeCommit(
                CrazyEights.saltCommitment(gameId: gameIdData, member: p0, salt: salt0)).twHex),
            row(seq: 2, kind: "move", actor: p1Hex, payload: CrazyEights.encodeCommit(
                CrazyEights.saltCommitment(gameId: gameIdData, member: p1, salt: salt1)).twHex),
            row(seq: 3, kind: "move", actor: p0Hex, payload: CrazyEights.encodeReveal(salt0).twHex),
            row(seq: 4, kind: "move", actor: p1Hex, payload: CrazyEights.encodeReveal(salt1).twHex),
        ]
    }

    func testFoldDealsAfterBothReveals() {
        let g = GameFold.fold(gameIdHex: gameIdHex, records: commitRevealRows())!
        let ce = g.crazyEights!
        XCTAssertTrue(ce.dealt)
        XCTAssertEqual(ce.hands[0], [42, 14, 12, 19, 35, 43, 44])
        XCTAssertEqual(g.seatToMove, 0)
        XCTAssertNil(g.decidedWinnerHex)
    }

    func testFoldSkipsOutOfTurnPlay() {
        var records = commitRevealRows()
        // Seat 1 tries to play first (card 25 is ♣K — also not
        // playable, but the turn check comes first anyway).
        records.append(row(seq: 5, kind: "move", actor: p1Hex,
                           payload: CrazyEights.encodePlay(card: 0, declaredSuit: nil).twHex))
        // Seat 0 plays ♥2 legally.
        records.append(row(seq: 6, kind: "move", actor: p0Hex,
                           payload: CrazyEights.encodePlay(card: 14, declaredSuit: nil).twHex))
        let g = GameFold.fold(gameIdHex: gameIdHex, records: records)!
        XCTAssertEqual(g.crazyEights!.hands[0].count, 6)
        XCTAssertEqual(g.crazyEights!.topCard, 14)
        XCTAssertEqual(g.seatToMove, 1)
        XCTAssertEqual(g.lastMoveActorHex, p0Hex)
    }

    func testFoldPlaysAGreedyGameToADecision() {
        var records = commitRevealRows()
        var seq: UInt64 = 5
        for _ in 0..<600 {
            let folded = GameFold.fold(gameIdHex: gameIdHex, records: records)!
            if folded.finished { break }
            if let winnerHex = folded.decidedWinnerHex {
                let winner = winnerHex == p0Hex ? p0 : p1
                records.append(row(seq: seq, kind: "finish", actor: winnerHex,
                                   payload: winner.twHex))
                seq += 1
                break
            }
            if folded.decidedDraw {
                let lastActor = folded.lastMoveActorHex ?? p0Hex
                records.append(row(seq: seq, kind: "finish", actor: lastActor, payload: ""))
                seq += 1
                break
            }
            guard let ce = folded.crazyEights, ce.dealt else {
                XCTFail("game should be dealt")
                break
            }
            let seat = ce.turnSeat
            let actorHex = seat == 0 ? p0Hex : p1Hex
            let playable = ce.playableCards(seat: seat)
            let payload: Data
            if let card = playable.first {
                payload = CrazyEights.encodePlay(
                    card: card,
                    declaredSuit: CrazyEights.isEight(card) ? 0 : nil)
            } else if !ce.stock.isEmpty {
                payload = CrazyEights.encodeDraw()
            } else {
                payload = CrazyEights.encodePass()
            }
            records.append(row(seq: seq, kind: "move", actor: actorHex, payload: payload.twHex))
            seq += 1
        }
        let folded = GameFold.fold(gameIdHex: gameIdHex, records: records)!
        XCTAssertTrue(folded.finished, "the greedy game should reach a finish record")
    }
}

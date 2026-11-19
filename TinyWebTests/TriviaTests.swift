import Foundation
import XCTest
@testable import TinyWeb

/// Trivia night: the pack is pinned, questions come from
/// the derived stream, rounds close on answers or on the
/// 30-second rule, and the scores decide the game.
final class TriviaTests: XCTestCase {

    private let gameIdData = Data((0..<16).map { UInt8($0) })
    private var gameIdHex: String { gameIdData.twHex }
    private let p0 = Data(repeating: 0x11, count: 32).twHex
    private let p1 = Data(repeating: 0x33, count: 32).twHex
    private let p2 = Data(repeating: 0x55, count: 32).twHex

    private func row(
        seq: UInt64, kind: String, actor: String,
        payload: Data = Data(), players: [String] = [],
        gameKind: String = "", at: UInt64
    ) -> NodeGameRecord {
        NodeGameRecord(
            game_id: gameIdHex, seq: seq, kind: kind, game_kind: gameKind,
            actor_member_pubkey: actor, actor_device_pubkey: actor,
            players: players, payload: payload.twHex, created_at: at)
    }

    func testPackPins() {
        XCTAssertEqual(LivePack.trivia.count, 60)
        XCTAssertEqual(LivePack.pictionaryWords.count, 60)
        XCTAssertEqual(LivePack.charadesPrompts.count, 60)
        XCTAssertEqual(
            LivePack.pickIndices(gameId: gameIdData, count: 60, picks: 10),
            [27, 21, 6, 46, 47, 37, 7, 36, 40, 53])
        XCTAssertEqual(LivePack.trivia[27].q,
                       "How many strings does a standard guitar have?")
        XCTAssertEqual(LivePack.trivia[27].answer, 2)
        XCTAssertEqual(LivePack.pictionaryWords[27], "honeybee")
        XCTAssertEqual(LivePack.charadesPrompts[27], "ironing a shirt")
    }

    func testScoringAndTheThirtySecondClose() {
        let players = [p0, p1, p2]
        var rows: [NodeGameRecord] = [
            row(seq: 0, kind: "setout", actor: p0,
                players: players, gameKind: "trivia", at: 1000),
            // Round 0 is pack question 27; its answer is 2.
            row(seq: 1, kind: "move", actor: p0,
                payload: Trivia.encodeAnswer(round: 0, choice: 2), at: 1005),
            // A second answer from the same seat is ignored.
            row(seq: 2, kind: "move", actor: p0,
                payload: Trivia.encodeAnswer(round: 0, choice: 1), at: 1006),
            row(seq: 3, kind: "move", actor: p1,
                payload: Trivia.encodeAnswer(round: 0, choice: 0), at: 1007),
            // An answer for the wrong round is ignored.
            row(seq: 4, kind: "move", actor: p2,
                payload: Trivia.encodeAnswer(round: 1, choice: 2), at: 1008),
            row(seq: 5, kind: "move", actor: p2,
                payload: Trivia.encodeAnswer(round: 0, choice: 2), at: 1009),
        ]
        var folded = GameFold.fold(gameIdHex: gameIdHex, records: rows)
        var t = folded?.trivia
        XCTAssertEqual(t?.round, 1) // everyone answered: round closed
        XCTAssertEqual(t?.scores, [150, 0, 100]) // first correct earns 50 more
        XCTAssertEqual(t?.answers[0], [2, 0, 2])
        XCTAssertEqual(t?.currentQuestion?.q,
                       "Which season comes after summer?")

        // Round 1 opened at 1009; a close at +29 is too early.
        rows.append(row(seq: 6, kind: "move", actor: p1,
                        payload: Trivia.encodeClose(round: 1), at: 1038))
        folded = GameFold.fold(gameIdHex: gameIdHex, records: rows)
        XCTAssertEqual(folded?.trivia?.round, 1)
        // At +30 it lands.
        rows.append(row(seq: 7, kind: "move", actor: p1,
                        payload: Trivia.encodeClose(round: 1), at: 1039))
        // Close out the remaining rounds, 30 seconds apart.
        var at: UInt64 = 1039
        for (i, r) in (2...9).enumerated() {
            at += 30
            rows.append(row(seq: UInt64(8 + i), kind: "move", actor: p0,
                            payload: Trivia.encodeClose(round: r), at: at))
        }
        folded = GameFold.fold(gameIdHex: gameIdHex, records: rows)
        t = folded?.trivia
        XCTAssertEqual(t?.isOver, true)
        XCTAssertEqual(t?.scores, [150, 0, 100])
        XCTAssertEqual(t?.winnerSeat, 0)
        XCTAssertEqual(folded?.decidedWinnerHex, p0)
        XCTAssertEqual(folded?.decidedDraw, false)
    }

    func testATiedGameIsADraw() {
        let players = [p0, p1]
        var rows: [NodeGameRecord] = [
            row(seq: 0, kind: "setout", actor: p0,
                players: players, gameKind: "trivia", at: 2000),
            // Round 0 (answer 2): p0 first and right, p1 right.
            row(seq: 1, kind: "move", actor: p0,
                payload: Trivia.encodeAnswer(round: 0, choice: 2), at: 2001),
            row(seq: 2, kind: "move", actor: p1,
                payload: Trivia.encodeAnswer(round: 0, choice: 2), at: 2002),
            // Round 1 (answer 2): p1 first this time.
            row(seq: 3, kind: "move", actor: p1,
                payload: Trivia.encodeAnswer(round: 1, choice: 2), at: 2003),
            row(seq: 4, kind: "move", actor: p0,
                payload: Trivia.encodeAnswer(round: 1, choice: 2), at: 2004),
        ]
        var at: UInt64 = 2004
        for (i, r) in (2...9).enumerated() {
            at += 30
            rows.append(row(seq: UInt64(5 + i), kind: "move", actor: p0,
                            payload: Trivia.encodeClose(round: r), at: at))
        }
        let folded = GameFold.fold(gameIdHex: gameIdHex, records: rows)
        XCTAssertEqual(folded?.trivia?.scores, [250, 250])
        XCTAssertEqual(folded?.trivia?.winnerSeat, nil)
        XCTAssertEqual(folded?.decidedWinnerHex, nil)
        XCTAssertEqual(folded?.decidedDraw, true)
    }
}

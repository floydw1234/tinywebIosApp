import Foundation
import XCTest
@testable import TinyWeb

/// Pictionary and charades: one engine. Prompts come from
/// the pack by the derived stream; the performer posts
/// drawings (pictionary) or passes, the others guess, and
/// the first right guess pays both sides.
final class PromptGamesTests: XCTestCase {

    private let gameIdData = Data((0..<16).map { UInt8($0) })
    private var gameIdHex: String { gameIdData.twHex }
    private let p0 = Data(repeating: 0x11, count: 32).twHex
    private let p1 = Data(repeating: 0x33, count: 32).twHex
    private let p2 = Data(repeating: 0x55, count: 32).twHex

    private func row(
        seq: UInt64, kind: String, actor: String,
        payload: Data = Data(), players: [String] = [],
        gameKind: String = "", at: UInt64 = 3000
    ) -> NodeGameRecord {
        NodeGameRecord(
            game_id: gameIdHex, seq: seq, kind: kind, game_kind: gameKind,
            actor_member_pubkey: actor, actor_device_pubkey: actor,
            players: players, payload: payload.twHex, created_at: at + seq)
    }

    func testPictionaryGame() {
        let players = [p0, p1, p2]
        let blob = Data(repeating: 0x44, count: 32)
        var rows: [NodeGameRecord] = [
            row(seq: 0, kind: "setout", actor: p0,
                players: players, gameKind: "pictionary"),
            // Turn 0: p0 performs "honeybee".
            row(seq: 1, kind: "move", actor: p1,
                payload: PromptGame.encodeGuess(turn: 0, text: "bee")),
            // The performer cannot guess their own prompt.
            row(seq: 2, kind: "move", actor: p0,
                payload: PromptGame.encodeGuess(turn: 0, text: "honeybee")),
            row(seq: 3, kind: "move", actor: p0,
                payload: PromptGame.encodeDrawing(turn: 0, blobId: blob)),
            // Case and spacing do not matter.
            row(seq: 4, kind: "move", actor: p2,
                payload: PromptGame.encodeGuess(turn: 0, text: " Honeybee ")),
        ]
        var folded = GameFold.fold(gameIdHex: gameIdHex, records: rows)
        var pg = folded?.promptGame
        XCTAssertEqual(pg?.prompts,
                       ["honeybee", "fireworks", "elephant",
                        "dolphin", "sandcastle", "ice cream cone"])
        XCTAssertEqual(pg?.turn, 1)
        XCTAssertEqual(pg?.scores, [25, 0, 50])

        rows += [
            // Turn 1: p1 gives up on "fireworks".
            row(seq: 5, kind: "move", actor: p1,
                payload: PromptGame.encodeGiveUp(turn: 1)),
            // Turn 2: p2 performs "elephant"; a drawing from
            // anyone else is ignored.
            row(seq: 6, kind: "move", actor: p0,
                payload: PromptGame.encodeDrawing(turn: 2, blobId: blob)),
            row(seq: 7, kind: "move", actor: p0,
                payload: PromptGame.encodeGuess(turn: 2, text: "elephant")),
            // Turn 3: p0 performs "dolphin"; p1 gets it.
            row(seq: 8, kind: "move", actor: p1,
                payload: PromptGame.encodeGuess(turn: 3, text: "dolphin")),
            // Turns 4 and 5 are given up.
            row(seq: 9, kind: "move", actor: p1,
                payload: PromptGame.encodeGiveUp(turn: 4)),
            row(seq: 10, kind: "move", actor: p2,
                payload: PromptGame.encodeGiveUp(turn: 5)),
        ]
        folded = GameFold.fold(gameIdHex: gameIdHex, records: rows)
        pg = folded?.promptGame
        XCTAssertEqual(pg?.isOver, true)
        XCTAssertEqual(pg?.scores, [100, 50, 75])
        XCTAssertEqual(pg?.winnerSeat, 0)
        XCTAssertEqual(folded?.decidedWinnerHex, p0)
    }

    func testCharadesIgnoresDrawingsAndMatchesLoosely() {
        let players = [p0, p1, p2]
        let blob = Data(repeating: 0x44, count: 32)
        let rows: [NodeGameRecord] = [
            row(seq: 0, kind: "setout", actor: p0,
                players: players, gameKind: "charades"),
            // No drawings in charades — the record is ignored.
            row(seq: 1, kind: "move", actor: p0,
                payload: PromptGame.encodeDrawing(turn: 0, blobId: blob)),
            row(seq: 2, kind: "move", actor: p1,
                payload: PromptGame.encodeGuess(turn: 0, text: "Ironing   a Shirt")),
        ]
        let folded = GameFold.fold(gameIdHex: gameIdHex, records: rows)
        let pg = folded?.promptGame
        XCTAssertEqual(pg?.currentPrompt, "making a sandwich")
        XCTAssertEqual(pg?.scores, [25, 50, 0])
        XCTAssertNil(pg?.drawingBlobIdHex)
    }
}

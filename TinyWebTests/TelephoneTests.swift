import Foundation
import XCTest
@testable import TinyWeb

/// Drawing telephone: book rotation, entry kinds, and a
/// full three-player game through the fold.
final class TelephoneTests: XCTestCase {

    private let p0 = Data(repeating: 0x11, count: 32)
    private let p1 = Data(repeating: 0x33, count: 32)
    private let p2 = Data(repeating: 0x55, count: 32)
    private var p0Hex: String { p0.twHex }
    private var p1Hex: String { p1.twHex }
    private var p2Hex: String { p2.twHex }
    private let gameIdData = Data((0..<16).map { UInt8($0) })
    private var gameIdHex: String { gameIdData.twHex }
    private let blob = Data(repeating: 0x77, count: 32)

    func testRotationAndKinds() {
        var s = TelephoneState(playerCount: 3)
        // Round 0: everyone writes in their own book.
        XCTAssertEqual(s.bookInHand(seat: 0), 0)
        XCTAssertEqual(s.bookInHand(seat: 1), 1)
        XCTAssertEqual(s.bookInHand(seat: 2), 2)
        // A drawing in round 0 is refused.
        XCTAssertFalse(s.apply(payload: Telephone.encodeDrawing(blobId: blob), seat: 0))
        // An empty phrase is refused.
        XCTAssertFalse(s.apply(payload: Telephone.encodePhrase("   "), seat: 0))
        XCTAssertTrue(s.apply(payload: Telephone.encodePhrase("a cat in a hat"), seat: 0))
        // Book 0 passes to seat 1 — who also still holds
        // their own book 1; the passed book comes first.
        XCTAssertEqual(s.bookInHand(seat: 1), 0)
        // Seat 1 must DRAW book 0 now; a phrase is refused.
        XCTAssertFalse(s.apply(payload: Telephone.encodePhrase("a cat"), seat: 1))
        XCTAssertTrue(s.apply(payload: Telephone.encodeDrawing(blobId: blob), seat: 1))
        XCTAssertEqual(s.books[0].count, 2)
        XCTAssertEqual(s.books[0][1].seat, 1)
        XCTAssertTrue(s.books[0][1].isDrawing)
        // Book 0 moves on to seat 2 for a guess-phrase.
        XCTAssertEqual(s.bookInHand(seat: 2), 0)
    }

    func testTwoPlayersIsNotTelephone() {
        var s = TelephoneState(playerCount: 2)
        XCTAssertNil(s.bookInHand(seat: 0))
        XCTAssertFalse(s.apply(payload: Telephone.encodePhrase("hi"), seat: 0))
        XCTAssertFalse(s.isComplete)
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

    func testFoldPlaysAFullGameToCompletion() {
        let players = [p0Hex, p1Hex, p2Hex]
        var records = [
            row(seq: 0, kind: "setout", actor: p0Hex, players: players, gameKind: "telephone"),
        ]
        var seq: UInt64 = 1
        // Greedy: whoever holds a book, fill it — phrases on
        // phrase rounds, drawings on drawing rounds.
        for _ in 0..<20 {
            let folded = GameFold.fold(gameIdHex: gameIdHex, records: records)!
            guard let t = folded.telephone else {
                XCTFail("telephone state missing")
                return
            }
            if t.isComplete { break }
            var progressed = false
            for seat in 0..<3 {
                if let book = t.bookInHand(seat: seat) {
                    let actor = [p0Hex, p1Hex, p2Hex][seat]
                    let payload = t.expectedIsDrawing(book: book)
                        ? Telephone.encodeDrawing(blobId: blob)
                        : Telephone.encodePhrase("phrase by seat \(seat) for book \(book)")
                    records.append(row(seq: seq, kind: "move", actor: actor, payload: payload.twHex))
                    seq += 1
                    progressed = true
                    break   // refold after each entry
                }
            }
            if !progressed {
                XCTFail("no seat held a book but the game is not complete")
                return
            }
        }
        let folded = GameFold.fold(gameIdHex: gameIdHex, records: records)!
        let t = folded.telephone!
        XCTAssertTrue(t.isComplete)
        XCTAssertEqual(t.books.count, 3)
        for book in t.books {
            XCTAssertEqual(book.count, 3)
            XCTAssertEqual(book.map { $0.isDrawing }, [false, true, false])
        }
        // Completion reads as a decided draw for the finish
        // rule: the last entrant's phone posts the finish.
        XCTAssertTrue(folded.decidedDraw)
        XCTAssertNotNil(folded.lastMoveActorHex)
        // And the finish record closes it with no winner.
        records.append(row(seq: seq, kind: "finish", actor: folded.lastMoveActorHex!, payload: ""))
        let closed = GameFold.fold(gameIdHex: gameIdHex, records: records)!
        XCTAssertTrue(closed.finished)
        XCTAssertNil(closed.winnerHex)
    }

    func testFoldSkipsEntriesFromTheWrongHands() {
        let players = [p0Hex, p1Hex, p2Hex]
        let records = [
            row(seq: 0, kind: "setout", actor: p0Hex, players: players, gameKind: "telephone"),
            row(seq: 1, kind: "move", actor: p0Hex, payload: Telephone.encodePhrase("mine").twHex),
            // Book 0 is now in seat 1's hands and wants a
            // drawing — their phrase is skipped…
            row(seq: 2, kind: "move", actor: p1Hex, payload: Telephone.encodePhrase("sneaky").twHex),
            // …their drawing lands…
            row(seq: 3, kind: "move", actor: p1Hex, payload: Telephone.encodeDrawing(blobId: blob).twHex),
            // …and only then does their own book take a phrase.
            row(seq: 4, kind: "move", actor: p1Hex, payload: Telephone.encodePhrase("my own book").twHex),
        ]
        let g = GameFold.fold(gameIdHex: gameIdHex, records: records)!
        let t = g.telephone!
        XCTAssertEqual(t.books[0].count, 2)
        XCTAssertTrue(t.books[0][1].isDrawing)
        XCTAssertEqual(t.books[1].count, 1)
        XCTAssertEqual(t.books[1][0].text, "my own book")
    }
}

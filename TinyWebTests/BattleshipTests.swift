import Foundation
import XCTest
@testable import TinyWeb

/// Battleship on the game foundation: fleets, commitments,
/// the shot/answer exchange, and reveal verification.
final class BattleshipTests: XCTestCase {

    private let p0 = Data(repeating: 0x11, count: 32)
    private let p1 = Data(repeating: 0x33, count: 32)
    private var p0Hex: String { p0.twHex }
    private var p1Hex: String { p1.twHex }
    private let gameIdData = Data((0..<16).map { UInt8($0) })
    private var gameIdHex: String { gameIdData.twHex }
    private let salt0 = Data(repeating: 0xaa, count: 32)
    private let salt1 = Data(repeating: 0xbb, count: 32)

    /// Two fixed fleets, far apart on the grid.
    private let fleet0: [Battleship.Ship] = [
        .init(start: 0, horizontal: true),   // 0-4
        .init(start: 20, horizontal: true),  // 20-23
        .init(start: 40, horizontal: true),  // 40-42
        .init(start: 60, horizontal: true),  // 60-62
        .init(start: 80, horizontal: true),  // 80-81
    ]
    private let fleet1: [Battleship.Ship] = [
        .init(start: 5, horizontal: false),  // 5,15,25,35,45
        .init(start: 7, horizontal: false),  // 7,17,27,37
        .init(start: 52, horizontal: true), // 52-54
        .init(start: 72, horizontal: true), // 72-74
        .init(start: 95, horizontal: true), // 95-96
    ]

    func testFleetValidity() {
        XCTAssertTrue(Battleship.isValidFleet(fleet0))
        XCTAssertTrue(Battleship.isValidFleet(fleet1))
        var overlap = fleet0
        overlap[1] = .init(start: 2, horizontal: true)
        XCTAssertFalse(Battleship.isValidFleet(overlap))
        var offEdge = fleet0
        offEdge[0] = .init(start: 8, horizontal: true) // 8+5 crosses the row
        XCTAssertFalse(Battleship.isValidFleet(offEdge))
        var offBottom = fleet0
        offBottom[0] = .init(start: 60, horizontal: false) // 60 + 5 rows deep
        XCTAssertFalse(Battleship.isValidFleet(offBottom))
    }

    func testSeedFleetIsPinnedAndValid() {
        let fleet = Battleship.fleetFromSeed(Data((0..<32).map { UInt8($0) }))
        XCTAssertEqual(fleet, [
            .init(start: 12, horizontal: true),
            .init(start: 0, horizontal: false),
            .init(start: 82, horizontal: true),
            .init(start: 35, horizontal: false),
            .init(start: 18, horizontal: false),
        ])
        XCTAssertTrue(Battleship.isValidFleet(fleet))
    }

    func testCommitmentBindsFleetSaltAndMember() {
        let a = Battleship.commitment(gameId: gameIdData, member: p0, salt: salt0, fleet: fleet0)
        let b = Battleship.commitment(gameId: gameIdData, member: p0, salt: salt0, fleet: fleet0)
        XCTAssertEqual(a, b)
        XCTAssertNotEqual(a, Battleship.commitment(gameId: gameIdData, member: p0, salt: salt1, fleet: fleet0))
        XCTAssertNotEqual(a, Battleship.commitment(gameId: gameIdData, member: p1, salt: salt0, fleet: fleet0))
        XCTAssertNotEqual(a, Battleship.commitment(gameId: gameIdData, member: p0, salt: salt0, fleet: fleet1))
        XCTAssertEqual(Battleship.decodeFleet(Battleship.fleetBytes(fleet1)), fleet1)
    }

    func testTrueResult() {
        XCTAssertEqual(Battleship.trueResult(fleet: fleet0, cell: 2, priorHits: []).result, 1)
        XCTAssertEqual(Battleship.trueResult(fleet: fleet0, cell: 50, priorHits: []).result, 0)
        let sunk = Battleship.trueResult(fleet: fleet0, cell: 4, priorHits: [0, 1, 2, 3])
        XCTAssertEqual(sunk.result, 2)
        XCTAssertEqual(sunk.shipId, 0)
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

    private func commitRow(seq: UInt64, seat: Int) -> NodeGameRecord {
        let hash = Battleship.commitment(
            gameId: gameIdData,
            member: seat == 0 ? p0 : p1,
            salt: seat == 0 ? salt0 : salt1,
            fleet: seat == 0 ? fleet0 : fleet1
        )
        return row(
            seq: seq, kind: "move", actor: seat == 0 ? p0Hex : p1Hex,
            payload: Battleship.encodeCommit(hash).twHex
        )
    }

    func testFoldCommitsThenShotsAlternate() {
        var records = [
            row(seq: 0, kind: "setout", actor: p0Hex, players: [p0Hex, p1Hex], gameKind: "battleship"),
            // A shot before both commits is skipped.
            row(seq: 1, kind: "move", actor: p0Hex, payload: Battleship.encodeShot(cell: 5).twHex),
            commitRow(seq: 2, seat: 0),
            commitRow(seq: 3, seat: 1),
        ]
        var g = GameFold.fold(gameIdHex: gameIdHex, records: records)!
        XCTAssertTrue(g.battleship!.bothCommitted)
        XCTAssertEqual(g.battleship!.shotsBy[0].count, 0)
        XCTAssertEqual(g.battleship!.shooterToMove, 0)
        // Seat 0 shoots fleet1's carrier top (5): a hit.
        records.append(row(seq: 4, kind: "move", actor: p0Hex, payload: Battleship.encodeShot(cell: 5).twHex))
        // Seat 1 cannot shoot back before answering.
        records.append(row(seq: 5, kind: "move", actor: p1Hex, payload: Battleship.encodeShot(cell: 0).twHex))
        records.append(row(seq: 6, kind: "move", actor: p1Hex,
                           payload: Battleship.encodeAnswer(cell: 5, result: 1).twHex))
        g = GameFold.fold(gameIdHex: gameIdHex, records: records)!
        XCTAssertEqual(g.battleship!.shotsBy[0].count, 1)
        XCTAssertEqual(g.battleship!.shotsBy[0][0].result, 1)
        XCTAssertEqual(g.battleship!.shotsBy[1].count, 0)
        XCTAssertEqual(g.battleship!.shooterToMove, 1)
        // A repeat target is skipped.
        records.append(row(seq: 7, kind: "move", actor: p1Hex, payload: Battleship.encodeShot(cell: 99).twHex))
        records.append(row(seq: 8, kind: "move", actor: p0Hex,
                           payload: Battleship.encodeAnswer(cell: 99, result: 0).twHex))
        records.append(row(seq: 9, kind: "move", actor: p0Hex, payload: Battleship.encodeShot(cell: 5).twHex))
        g = GameFold.fold(gameIdHex: gameIdHex, records: records)!
        XCTAssertEqual(g.battleship!.shotsBy[0].count, 1) // the repeat never landed
    }

    /// Play a whole honest game: seat 0 sinks fleet1 while
    /// seat 1 splashes water, then both reveal.
    private func honestGameRecords(reveal: Bool) -> [NodeGameRecord] {
        var records = [
            row(seq: 0, kind: "setout", actor: p0Hex, players: [p0Hex, p1Hex], gameKind: "battleship"),
            commitRow(seq: 1, seat: 0),
            commitRow(seq: 2, seat: 1),
        ]
        var seq: UInt64 = 3
        let targets = Battleship.allCells(fleet: fleet1) // 17 cells
        let water = (0..<100).filter { !Battleship.allCells(fleet: fleet0).contains($0) }
        var hits0 = Set<Int>()
        var hits1 = Set<Int>()
        for (i, cell) in targets.enumerated() {
            records.append(row(seq: seq, kind: "move", actor: p0Hex,
                               payload: Battleship.encodeShot(cell: cell).twHex))
            seq += 1
            let truth = Battleship.trueResult(fleet: fleet1, cell: cell, priorHits: hits0)
            if truth.result > 0 { hits0.insert(cell) }
            records.append(row(seq: seq, kind: "move", actor: p1Hex,
                               payload: Battleship.encodeAnswer(
                                   cell: cell, result: truth.result, shipId: truth.shipId
                               ).twHex))
            seq += 1
            if i < targets.count - 1 {
                let splash = water[i]
                records.append(row(seq: seq, kind: "move", actor: p1Hex,
                                   payload: Battleship.encodeShot(cell: splash).twHex))
                seq += 1
                let t2 = Battleship.trueResult(fleet: fleet0, cell: splash, priorHits: hits1)
                if t2.result > 0 { hits1.insert(splash) }
                records.append(row(seq: seq, kind: "move", actor: p0Hex,
                                   payload: Battleship.encodeAnswer(
                                       cell: splash, result: t2.result, shipId: t2.shipId
                                   ).twHex))
                seq += 1
            }
        }
        if reveal {
            records.append(row(seq: seq, kind: "move", actor: p1Hex,
                               payload: Battleship.encodeReveal(salt: salt1, fleet: fleet1).twHex))
            seq += 1
            records.append(row(seq: seq, kind: "move", actor: p0Hex,
                               payload: Battleship.encodeReveal(salt: salt0, fleet: fleet0).twHex))
            seq += 1
        }
        return records
    }

    func testFoldHonestGameDecidesAndRevealsClean() {
        let g = GameFold.fold(gameIdHex: gameIdHex, records: honestGameRecords(reveal: true))!
        XCTAssertEqual(g.battleship!.hitsScored(by: 0), 17)
        XCTAssertEqual(g.decidedWinnerHex, p0Hex)
        XCTAssertNil(g.battleship!.cheatSeat)
        XCTAssertNotNil(g.battleship!.reveals[0])
        XCTAssertNotNil(g.battleship!.reveals[1])
    }

    func testFoldCaughtLieAtReveal() {
        var records = [
            row(seq: 0, kind: "setout", actor: p0Hex, players: [p0Hex, p1Hex], gameKind: "battleship"),
            commitRow(seq: 1, seat: 0),
            commitRow(seq: 2, seat: 1),
            row(seq: 3, kind: "move", actor: p0Hex, payload: Battleship.encodeShot(cell: 5).twHex),
            // 5 is a hit on fleet1, but seat 1 answers "miss".
            row(seq: 4, kind: "move", actor: p1Hex,
                payload: Battleship.encodeAnswer(cell: 5, result: 0).twHex),
            row(seq: 5, kind: "move", actor: p1Hex,
                payload: Battleship.encodeReveal(salt: salt1, fleet: fleet1).twHex),
        ]
        let g = GameFold.fold(gameIdHex: gameIdHex, records: records)!
        XCTAssertEqual(g.battleship!.cheatSeat, 1)
        XCTAssertEqual(g.decidedWinnerHex, p0Hex)
        _ = records
    }

    func testFoldRevealWithWrongFleetIsCheating() {
        let records = [
            row(seq: 0, kind: "setout", actor: p0Hex, players: [p0Hex, p1Hex], gameKind: "battleship"),
            commitRow(seq: 1, seat: 0),
            commitRow(seq: 2, seat: 1),
            // Seat 1 reveals fleet0 — not the fleet it committed.
            row(seq: 3, kind: "move", actor: p1Hex,
                payload: Battleship.encodeReveal(salt: salt1, fleet: fleet0).twHex),
        ]
        let g = GameFold.fold(gameIdHex: gameIdHex, records: records)!
        XCTAssertEqual(g.battleship!.cheatSeat, 1)
        XCTAssertEqual(g.decidedWinnerHex, p0Hex)
    }
}

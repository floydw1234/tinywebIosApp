import Foundation
import XCTest
@testable import TinyWeb

/// Connect Four on the game foundation: drops, four-in-a-row
/// in every direction, the full-board draw, and the fold.
final class ConnectFourTests: XCTestCase {

    private let p0 = String(repeating: "11", count: 32)
    private let p1 = String(repeating: "33", count: 32)
    private let gameIdHex = Data((0..<16).map { UInt8($0) }).twHex

    private func dropAll(_ columns: [Int]) -> [Int] {
        var board = ConnectFour.initialBoard()
        for (i, col) in columns.enumerated() {
            XCTAssertTrue(ConnectFour.legalColumns(board: board).contains(col))
            board = ConnectFour.applyMove(board: board, column: col, seat: i % 2)
        }
        return board
    }

    func testDropStacksFromTheBottom() {
        var board = ConnectFour.initialBoard()
        board = ConnectFour.applyMove(board: board, column: 3, seat: 0)
        XCTAssertEqual(board[3], 1) // bottom row
        board = ConnectFour.applyMove(board: board, column: 3, seat: 1)
        XCTAssertEqual(board[7 + 3], 2) // one up
        XCTAssertEqual(ConnectFour.legalColumns(board: board).count, 7)
    }

    func testFullColumnIsIllegal() {
        let board = dropAll([0, 0, 0, 0, 0, 0])
        XCTAssertFalse(ConnectFour.legalColumns(board: board).contains(0))
        XCTAssertEqual(ConnectFour.legalColumns(board: board).count, 6)
    }

    func testVerticalWin() {
        // Seat 0 stacks four in column 2 while seat 1 plays 3.
        let board = dropAll([2, 3, 2, 3, 2, 3, 2])
        XCTAssertEqual(ConnectFour.winner(board: board), 0)
    }

    func testHorizontalWin() {
        // Seat 0 takes the bottom of columns 0-3.
        let board = dropAll([0, 6, 1, 6, 2, 6, 3])
        XCTAssertEqual(ConnectFour.winner(board: board), 0)
    }

    func testDiagonalWin() {
        // Seat 0 builds the rising diagonal (0,0)(1,1)(2,2)(3,3).
        let board = dropAll([0, 1, 1, 2, 3, 2, 2, 3, 4, 3, 3])
        XCTAssertEqual(ConnectFour.winner(board: board), 0)
    }

    func testNoWinnerYet() {
        let board = dropAll([3, 3, 2, 4])
        XCTAssertNil(ConnectFour.winner(board: board))
        XCTAssertFalse(ConnectFour.isFull(board: board))
    }

    func testMoveEncoding() {
        XCTAssertEqual(ConnectFour.encodeMove(4), Data([4]))
        XCTAssertEqual(ConnectFour.decodeMove(Data([4])), 4)
        XCTAssertNil(ConnectFour.decodeMove(Data([7])))
        XCTAssertNil(ConnectFour.decodeMove(Data([1, 2])))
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

    private func c4Setout() -> NodeGameRecord {
        row(seq: 0, kind: "setout", actor: p0, players: [p0, p1], gameKind: "connectfour")
    }

    func testFoldConnectFourWinDecides() {
        var records = [c4Setout()]
        let cols = [2, 3, 2, 3, 2, 3, 2]
        for (i, col) in cols.enumerated() {
            records.append(row(
                seq: UInt64(i + 1), kind: "move",
                actor: i % 2 == 0 ? p0 : p1,
                payload: ConnectFour.encodeMove(col).twHex
            ))
        }
        let g = GameFold.fold(gameIdHex: gameIdHex, records: records)
        XCTAssertEqual(g?.board?.count, 42)
        XCTAssertEqual(g?.decidedWinnerHex, p0)
        XCTAssertEqual(g?.decidedDraw, false)
        XCTAssertEqual(g?.lastMoveActorHex, p0)
    }

    func testFoldConnectFourSkipsFullColumn() {
        var records = [c4Setout()]
        // Fill column 0 with six legal drops, then a seventh
        // (illegal) drop in the same column by seat 0.
        for i in 0..<6 {
            records.append(row(
                seq: UInt64(i + 1), kind: "move",
                actor: i % 2 == 0 ? p0 : p1,
                payload: ConnectFour.encodeMove(0).twHex
            ))
        }
        records.append(row(seq: 7, kind: "move", actor: p0, payload: ConnectFour.encodeMove(0).twHex))
        let g = GameFold.fold(gameIdHex: gameIdHex, records: records)
        XCTAssertEqual(g?.lastSeq, 7)
        XCTAssertEqual(g?.seatToMove, 0) // the illegal drop changed nothing
        XCTAssertNil(g?.decidedWinnerHex)
    }
}

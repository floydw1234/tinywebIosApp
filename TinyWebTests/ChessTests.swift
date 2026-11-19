import Foundation
import XCTest
@testable import TinyWeb

/// Chess on the game foundation: full legal move generation,
/// the special moves, the draw rules, and the fold deciding
/// games from their signed chains. Mirrors the Android wire
/// tests move for move.
final class ChessTests: XCTestCase {

    private let p0 = String(repeating: "11", count: 32)
    private let p1 = String(repeating: "33", count: 32)
    private let gameIdHex = Data((0..<16).map { UInt8($0) }).twHex

    private func play(_ state: ChessState, _ from: Int, _ to: Int, _ promo: Int = 0) -> ChessState {
        let move = Chess.Move(from: from, to: to, promo: promo)
        XCTAssertTrue(
            Chess.legalMoves(state: state).contains(move),
            "expected \(from)->\(to) promo \(promo) to be legal"
        )
        return Chess.apply(state: state, move: move)
    }

    private func bareBoard(_ pieces: [(Int, Int)]) -> [Int] {
        var b = [Int](repeating: 0, count: 64)
        for (sq, piece) in pieces { b[sq] = piece }
        return b
    }

    // MARK: - Opening

    func testInitialPosition() {
        let s = ChessState.initial
        XCTAssertEqual(s.board[4], Chess.king) // e1
        XCTAssertEqual(s.board[60], Chess.king + 8) // e8
        XCTAssertEqual(s.board[0], Chess.rook) // a1
        XCTAssertEqual(s.board[63], Chess.rook + 8) // h8
        XCTAssertEqual(s.castling, 15)
        XCTAssertEqual(Chess.legalMoves(state: s).count, 20)
    }

    func testDoublePushSetsEnPassant() {
        let s = play(ChessState.initial, 12, 28) // e2-e4
        XCTAssertEqual(s.enPassant, 20) // e3
        XCTAssertEqual(s.seatToMove, 1)
        XCTAssertEqual(s.halfmove, 0)
        XCTAssertEqual(Chess.legalMoves(state: s).count, 20)
    }

    func testFoolsMateIsCheckmate() {
        var s = ChessState.initial
        s = play(s, 13, 21) // f3
        s = play(s, 52, 36) // e5
        s = play(s, 14, 30) // g4
        s = play(s, 59, 31) // Qh4#
        XCTAssertTrue(Chess.isInCheck(board: s.board, seat: 0))
        XCTAssertEqual(Chess.outcome(state: s, repetitions: 1), .checkmate(winnerSeat: 1))
    }

    // MARK: - Special moves

    func testCastlingKingside() {
        let board = bareBoard([(4, 6), (7, 4), (60, 14)])
        let s = ChessState(board: board, seatToMove: 0, castling: 1, enPassant: -1, halfmove: 0)
        let after = play(s, 4, 6) // O-O
        XCTAssertEqual(after.board[6], 6) // king g1
        XCTAssertEqual(after.board[5], 4) // rook f1
        XCTAssertEqual(after.board[4], 0)
        XCTAssertEqual(after.board[7], 0)
        XCTAssertEqual(after.castling & 1, 0)
    }

    func testCastlingThroughCheckIsIllegal() {
        // Black rook on f8 covers f1, so the king may not pass.
        let board = bareBoard([(4, 6), (7, 4), (60, 14), (61, 12)])
        let s = ChessState(board: board, seatToMove: 0, castling: 1, enPassant: -1, halfmove: 0)
        XCTAssertFalse(Chess.legalMoves(state: s).contains(Chess.Move(from: 4, to: 6)))
    }

    func testEnPassantCapture() {
        // White pawn e5, Black pawn d5 (just double-pushed).
        let board = bareBoard([(36, 1), (35, 9), (4, 6), (60, 14)])
        let s = ChessState(board: board, seatToMove: 0, castling: 0, enPassant: 43, halfmove: 0)
        let after = play(s, 36, 43) // exd6 e.p.
        XCTAssertEqual(after.board[43], 1)
        XCTAssertEqual(after.board[36], 0)
        XCTAssertEqual(after.board[35], 0) // the captured pawn is gone
    }

    func testPromotionChoices() {
        let board = bareBoard([(48, 1), (4, 6), (60, 14)])
        let s = ChessState(board: board, seatToMove: 0, castling: 0, enPassant: -1, halfmove: 0)
        let promos = Chess.legalMoves(state: s, from: 48)
        XCTAssertEqual(Set(promos.map { $0.promo }), Set([2, 3, 4, 5]))
        let after = play(s, 48, 56, Chess.queen)
        XCTAssertEqual(after.board[56], Chess.queen)
    }

    // MARK: - Draws

    func testStalemateIsADraw() {
        // Black king a8, White queen b6, White king h1: Black to
        // move is not in check and has no square.
        let board = bareBoard([(56, 14), (41, 5), (7, 6)])
        let s = ChessState(board: board, seatToMove: 1, castling: 0, enPassant: -1, halfmove: 0)
        XCTAssertFalse(Chess.isInCheck(board: s.board, seat: 1))
        XCTAssertTrue(Chess.legalMoves(state: s).isEmpty)
        XCTAssertEqual(Chess.outcome(state: s, repetitions: 1), .draw)
    }

    func testInsufficientMaterial() {
        let bishopOnly = bareBoard([(4, 6), (60, 14), (2, 3)])
        let s1 = ChessState(board: bishopOnly, seatToMove: 0, castling: 0, enPassant: -1, halfmove: 0)
        XCTAssertEqual(Chess.outcome(state: s1, repetitions: 1), .draw)

        let withQueen = bareBoard([(4, 6), (60, 14), (3, 5)])
        let s2 = ChessState(board: withQueen, seatToMove: 0, castling: 0, enPassant: -1, halfmove: 0)
        XCTAssertEqual(Chess.outcome(state: s2, repetitions: 1), .ongoing)
    }

    func testHundredHalfmovesIsADraw() {
        let board = bareBoard([(4, 6), (60, 14), (6, 2)])
        let s = ChessState(board: board, seatToMove: 0, castling: 0, enPassant: -1, halfmove: 99)
        let after = play(s, 6, 21) // Nf3, no pawn move or capture
        XCTAssertEqual(after.halfmove, 100)
        XCTAssertEqual(Chess.outcome(state: after, repetitions: 1), .draw)
    }

    // MARK: - Encoding

    func testMoveEncoding() {
        XCTAssertEqual(Chess.encodeMove(Chess.Move(from: 12, to: 28)), Data([12, 28]))
        XCTAssertEqual(
            Chess.encodeMove(Chess.Move(from: 48, to: 56, promo: 5)),
            Data([48, 56, 5])
        )
        XCTAssertEqual(Chess.decodeMove(Data([12, 28])), Chess.Move(from: 12, to: 28))
        XCTAssertEqual(
            Chess.decodeMove(Data([48, 56, 5])),
            Chess.Move(from: 48, to: 56, promo: 5)
        )
        XCTAssertNil(Chess.decodeMove(Data([1])))
        XCTAssertNil(Chess.decodeMove(Data([64, 0])))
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

    private func chessSetout() -> NodeGameRecord {
        row(seq: 0, kind: "setout", actor: p0, players: [p0, p1], gameKind: "chess")
    }

    func testFoldChessSetoutAndMove() {
        let e4 = row(seq: 1, kind: "move", actor: p0, payload: "0c1c") // e2-e4
        let g = GameFold.fold(gameIdHex: gameIdHex, records: [chessSetout(), e4])
        XCTAssertEqual(g?.chess?.board[28], Chess.pawn)
        XCTAssertEqual(g?.chess?.board[12], 0)
        XCTAssertEqual(g?.chess?.enPassant, 20)
        XCTAssertEqual(g?.seatToMove, 1)
        XCTAssertEqual(g?.lastMoveActorHex, p0)
        XCTAssertEqual(g?.decidedDraw, false)
        XCTAssertNil(g?.decidedWinnerHex)
    }

    func testFoldChessSkipsIllegalMove() {
        // e2-e5 is not a legal first move; the chain consumes it.
        let bad = row(seq: 1, kind: "move", actor: p0, payload: "0c24")
        let g = GameFold.fold(gameIdHex: gameIdHex, records: [chessSetout(), bad])
        XCTAssertEqual(g?.chess?.board[12], Chess.pawn)
        XCTAssertEqual(g?.seatToMove, 0)
        XCTAssertEqual(g?.lastSeq, 1)
    }

    func testFoldChessFoolsMateDecides() {
        let records = [
            chessSetout(),
            row(seq: 1, kind: "move", actor: p0, payload: "0d15"), // f3
            row(seq: 2, kind: "move", actor: p1, payload: "3424"), // e5
            row(seq: 3, kind: "move", actor: p0, payload: "0e1e"), // g4
            row(seq: 4, kind: "move", actor: p1, payload: "3b1f"), // Qh4#
        ]
        let g = GameFold.fold(gameIdHex: gameIdHex, records: records)
        XCTAssertEqual(g?.decidedWinnerHex, p1)
        XCTAssertEqual(g?.decidedDraw, false)
        XCTAssertEqual(g?.lastMoveActorHex, p1)
        XCTAssertEqual(g?.finished, false)
    }

    func testFoldChessThreefoldRepetitionIsADraw() {
        // Knights shuffle out and back twice: the initial
        // position occurs three times.
        let plies: [(String, String)] = [
            (p0, "0615"), (p1, "3e2d"), (p0, "1506"), (p1, "2d3e"),
            (p0, "0615"), (p1, "3e2d"), (p0, "1506"), (p1, "2d3e"),
        ]
        var records = [chessSetout()]
        for (i, ply) in plies.enumerated() {
            records.append(row(seq: UInt64(i + 1), kind: "move", actor: ply.0, payload: ply.1))
        }
        let g = GameFold.fold(gameIdHex: gameIdHex, records: records)
        XCTAssertEqual(g?.decidedDraw, true)
        XCTAssertNil(g?.decidedWinnerHex)
        XCTAssertEqual(g?.lastMoveActorHex, p1)
    }
}

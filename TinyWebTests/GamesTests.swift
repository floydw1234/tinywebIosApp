import Foundation
import XCTest
@testable import TinyWeb

/// Games (content types 174/175): the TWGAME/TWGCHAT digests
/// are pinned against values computed independently from the
/// spec, the codecs round-trip, the envelopes carry the
/// records like every other signed record type, the checkers
/// rules match the reference implementation, and the fold
/// replays a chain the way the table shows it.
final class GamesTests: XCTestCase {

    private let p0 = String(repeating: "11", count: 32)
    private let p1 = String(repeating: "33", count: 32)
    private let gameIdHex = Data((0..<16).map { UInt8($0) }).twHex

    // MARK: - Digest KATs

    func testGameRecordDigestKATSetout() throws {
        let record = GameRecord(
            gameId: Data((0..<16).map { UInt8($0) }),
            seq: 0, kind: "setout", gameKind: "checkers",
            actorMemberPubkey: Data(repeating: 0x11, count: 32),
            actorDevicePubkey: Data(repeating: 0x22, count: 32),
            players: [Data(repeating: 0x11, count: 32), Data(repeating: 0x33, count: 32)],
            payload: Data(), createdAt: 1_700_000_000
        )
        XCTAssertEqual(
            try Digests.gameRecordDigest(record: record).twHex,
            "9c0548391fa367875aea68959d26718de431224abfb85823297ffa81d2260e1e"
        )
    }

    func testGameRecordDigestKATMove() throws {
        let record = GameRecord(
            gameId: Data((0..<16).map { UInt8($0) }),
            seq: 3, kind: "move", gameKind: "",
            actorMemberPubkey: Data(repeating: 0x33, count: 32),
            actorDevicePubkey: Data(repeating: 0x44, count: 32),
            players: [], payload: Data([11, 15]), createdAt: 1_700_000_060
        )
        XCTAssertEqual(
            try Digests.gameRecordDigest(record: record).twHex,
            "cdafa3cb46b158fc3b841ff0ca89030612cee8fedf777cc009116160410943ac"
        )
    }

    func testGameChatDigestKAT() throws {
        let chat = GameChat(
            gameId: Data((0..<16).map { UInt8($0) }),
            chatId: Data((16..<32).map { UInt8($0) }),
            actorMemberPubkey: Data(repeating: 0x11, count: 32),
            actorDevicePubkey: Data(repeating: 0x22, count: 32),
            createdAt: 1_700_000_000, text: "good game"
        )
        XCTAssertEqual(
            try Digests.gameChatDigest(chat: chat).twHex,
            "f8e5806040de11f45b533cfa1b43822ff7242ba83a9c1d3ec25ab4c4f9a71625"
        )
    }

    // MARK: - Codecs

    func testGameRecordCodecRoundTrip() throws {
        var record = GameRecord(
            gameId: Data((0..<16).map { UInt8($0) }),
            seq: 0, kind: "setout", gameKind: "checkers",
            actorMemberPubkey: Data(repeating: 0x11, count: 32),
            actorDevicePubkey: Data(repeating: 0x22, count: 32),
            players: [Data(repeating: 0x11, count: 32), Data(repeating: 0x33, count: 32)],
            payload: Data(), createdAt: 1_700_000_000
        )
        record.signature = Data(repeating: 0x55, count: 64)
        XCTAssertEqual(try GameRecord(decoding: record.encoded()), record)

        var move = GameRecord(
            gameId: record.gameId, seq: 3, kind: "move",
            actorMemberPubkey: Data(repeating: 0x33, count: 32),
            actorDevicePubkey: Data(repeating: 0x44, count: 32),
            payload: Data([11, 15]), createdAt: 1_700_000_060
        )
        move.signature = Data(repeating: 0x55, count: 64)
        XCTAssertEqual(try GameRecord(decoding: move.encoded()), move)
    }

    func testGameChatCodecRoundTrip() throws {
        var chat = GameChat(
            gameId: Data((0..<16).map { UInt8($0) }),
            chatId: Data((16..<32).map { UInt8($0) }),
            actorMemberPubkey: Data(repeating: 0x11, count: 32),
            actorDevicePubkey: Data(repeating: 0x22, count: 32),
            createdAt: 1_700_000_000, text: "good game"
        )
        chat.signature = Data(repeating: 0x55, count: 64)
        XCTAssertEqual(try GameChat(decoding: chat.encoded()), chat)
    }

    // MARK: - Envelopes

    func testGameEnvelopesVerifyAndTamperFails() throws {
        let member = try SodiumKit.signKeyPair(seed: Data(repeating: 0x41, count: 32))
        let device = try SodiumKit.signKeyPair(seed: Data(repeating: 0x42, count: 32))
        let identity = TinyWebIdentity(member: member, device: device)
        let opponent = Data(repeating: 0x33, count: 32)

        let setout = GameRecord(
            gameId: Data((0..<16).map { UInt8($0) }),
            seq: 0, kind: "setout", gameKind: "checkers",
            players: [member.publicKey, opponent], createdAt: 1_700_000_000
        )
        let bytes = try Games.buildRecordEnvelope(record: setout, identity: identity)
        let envelope = try Envelope(decoding: bytes)
        XCTAssertEqual(envelope.header.contentType, 174)
        XCTAssertEqual(envelope.header.timestamp, 1_700_000_000)
        XCTAssertEqual(envelope.header.senderPubkey, device.publicKey)
        let record = try Games.record(inEnvelopeBytes: bytes)
        XCTAssertEqual(record.actorMemberPubkey, member.publicKey)
        XCTAssertEqual(record.players, [member.publicKey, opponent])
        XCTAssertTrue(Games.verifyRecord(record))
        var tampered = record
        tampered.payload = Data([1, 2, 3])
        XCTAssertFalse(Games.verifyRecord(tampered))

        let chat = GameChat(
            gameId: setout.gameId, chatId: Data(repeating: 0x24, count: 16),
            createdAt: 1_700_000_100, text: "good game"
        )
        let chatBytes = try Games.buildChatEnvelope(chat: chat, identity: identity)
        XCTAssertEqual(try Envelope(decoding: chatBytes).header.contentType, 175)
        let line = try Games.chat(inEnvelopeBytes: chatBytes)
        XCTAssertEqual(line.text, "good game")
        XCTAssertTrue(Games.verifyChat(line))
    }

    // MARK: - Checkers rules

    func testCheckersGeometry() {
        XCTAssertEqual(Checkers.squareAt(row: 0, col: 0), -1)
        XCTAssertEqual(Checkers.squareAt(row: 0, col: 1), 0)
        XCTAssertEqual(Checkers.squareAt(row: 7, col: 6), 31)
        for sq in 0...31 {
            XCTAssertEqual(
                Checkers.squareAt(row: Checkers.rowOf(sq), col: Checkers.colOf(sq)), sq
            )
        }
    }

    func testCheckersOpeningMoves() {
        let board = Checkers.initialBoard()
        XCTAssertEqual(Checkers.legalMoves(board: board, seat: 0).count, 7)
        XCTAssertEqual(Checkers.legalMoves(board: board, seat: 1).count, 7)
        XCTAssertNil(Checkers.winner(board: board, seatToMove: 0))
    }

    func testCheckersForcedCapture() {
        var board = [Int](repeating: Checkers.empty, count: 32)
        board[22] = Checkers.seat0Man
        board[17] = Checkers.seat1Man
        board[23] = Checkers.seat0Man // has quiet moves, but the capture is forced
        XCTAssertEqual(Checkers.legalMoves(board: board, seat: 0), [[22, 13]])
    }

    func testCheckersMultiJumpMustComplete() {
        var board = [Int](repeating: Checkers.empty, count: 32)
        board[22] = Checkers.seat0Man
        board[17] = Checkers.seat1Man
        board[9] = Checkers.seat1Man
        let moves = Checkers.legalMoves(board: board, seat: 0)
        XCTAssertTrue(moves.contains([22, 13, 6]))
        XCTAssertFalse(moves.contains([22, 13]))
        let after = Checkers.applyMove(board: board, path: [22, 13, 6])
        XCTAssertEqual(after[6], Checkers.seat0Man)
        XCTAssertEqual(after[17], Checkers.empty)
        XCTAssertEqual(after[9], Checkers.empty)
    }

    func testCheckersCrowningEndsTheTurn() {
        var board = [Int](repeating: Checkers.empty, count: 32)
        board[8] = Checkers.seat0Man
        board[5] = Checkers.seat1Man
        board[6] = Checkers.seat1Man // a king could jump on over 6 to 10; a new king may not
        let moves = Checkers.legalMoves(board: board, seat: 0)
        XCTAssertEqual(moves, [[8, 1]])
        let after = Checkers.applyMove(board: board, path: [8, 1])
        XCTAssertEqual(after[1], Checkers.seat0King)
    }

    func testCheckersQuietCrowningAndKingFreedom() {
        var board = [Int](repeating: Checkers.empty, count: 32)
        board[4] = Checkers.seat0Man
        XCTAssertTrue(Checkers.legalMoves(board: board, seat: 0).contains([4, 0]))
        let crowned = Checkers.applyMove(board: board, path: [4, 0])
        XCTAssertEqual(crowned[0], Checkers.seat0King)
        let kingMoves = Checkers.legalMoves(board: crowned, seat: 0)
        XCTAssertTrue(kingMoves.contains([0, 4])) // backward, toward row 7
        XCTAssertTrue(kingMoves.contains([0, 5]))
    }

    func testCheckersBlockedSideLoses() {
        var board = [Int](repeating: Checkers.empty, count: 32)
        board[0] = Checkers.seat1Man
        board[4] = Checkers.seat0Man
        board[5] = Checkers.seat0Man
        board[9] = Checkers.seat0Man
        XCTAssertEqual(Checkers.winner(board: board, seatToMove: 1), 0)
    }

    func testCheckersMoveEncoding() {
        XCTAssertEqual(Checkers.encodeMove([11, 15]), Data([11, 15]))
        XCTAssertEqual(Checkers.decodeMove(Data([11, 15])), [11, 15])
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

    private func setout() -> NodeGameRecord {
        row(seq: 0, kind: "setout", actor: p0, players: [p0, p1], gameKind: "checkers")
    }

    func testFoldSetoutOnly() {
        let g = GameFold.fold(gameIdHex: gameIdHex, records: [setout()])
        XCTAssertNotNil(g)
        XCTAssertEqual(g?.board, Checkers.initialBoard())
        XCTAssertEqual(g?.seatToMove, 0)
        XCTAssertEqual(g?.lastSeq, 0)
        XCTAssertEqual(g?.finished, false)
        XCTAssertNil(g?.winnerHex)
    }

    func testFoldAppliesLegalMove() {
        let move = row(seq: 1, kind: "move", actor: p0, payload: "1612") // 22 -> 18
        let g = GameFold.fold(gameIdHex: gameIdHex, records: [setout(), move])
        XCTAssertEqual(g?.board?[18], Checkers.seat0Man)
        XCTAssertEqual(g?.board?[22], Checkers.empty)
        XCTAssertEqual(g?.seatToMove, 1)
        XCTAssertEqual(g?.lastSeq, 1)
    }

    func testFoldGapStopsTheChain() {
        let move = row(seq: 2, kind: "move", actor: p0, payload: "1612")
        let g = GameFold.fold(gameIdHex: gameIdHex, records: [setout(), move])
        XCTAssertEqual(g?.gap, true)
        XCTAssertEqual(g?.lastSeq, 0)
        XCTAssertEqual(g?.board, Checkers.initialBoard())
    }

    func testFoldSkipsOutOfTurnMove() {
        let move = row(seq: 1, kind: "move", actor: p1, payload: "1612")
        let g = GameFold.fold(gameIdHex: gameIdHex, records: [setout(), move])
        XCTAssertEqual(g?.seatToMove, 0)
        XCTAssertEqual(g?.lastSeq, 1)
        XCTAssertEqual(g?.board, Checkers.initialBoard())
    }

    func testFoldResignAndFinish() {
        let resign = row(seq: 1, kind: "resign", actor: p0)
        let g1 = GameFold.fold(gameIdHex: gameIdHex, records: [setout(), resign])
        XCTAssertEqual(g1?.finished, true)
        XCTAssertEqual(g1?.winnerHex, p1)

        let finish = row(seq: 1, kind: "finish", actor: p1, payload: p0)
        let g2 = GameFold.fold(gameIdHex: gameIdHex, records: [setout(), finish])
        XCTAssertEqual(g2?.finished, true)
        XCTAssertEqual(g2?.winnerHex, p0)
    }
}

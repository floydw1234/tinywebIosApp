import Foundation

/// One game replayed from its signed chain: the state the
/// table and the board show.
public struct FoldedGame: Equatable {
    public var gameIdHex: String
    public var gameKind: String
    public var players: [String] // member pubkey hex, seat order
    public var lastSeq: UInt64
    public var board: [Int]? // checkers only; nil for other kinds
    public var seatToMove: Int
    public var finished: Bool
    public var winnerHex: String? // from a resign/finish record
    public var decidedWinnerHex: String? // the board has decided, no finish record yet
    public var gap: Bool // a hole in the chain stopped the fold
    public var chess: ChessState? // chess only; nil for other kinds
    public var decidedDraw: Bool // the position is a decided draw, no finish record yet
    public var lastMoveActorHex: String? // who made the last applied move
    public var domino: DominoState? // dominoes only; nil for other kinds
    public var backgammon: BackgammonState? // backgammon only; nil for other kinds

    public init(
        gameIdHex: String, gameKind: String, players: [String], lastSeq: UInt64,
        board: [Int]?, seatToMove: Int, finished: Bool,
        winnerHex: String?, decidedWinnerHex: String?, gap: Bool,
        chess: ChessState? = nil, decidedDraw: Bool = false,
        lastMoveActorHex: String? = nil, domino: DominoState? = nil,
        backgammon: BackgammonState? = nil
    ) {
        self.gameIdHex = gameIdHex
        self.gameKind = gameKind
        self.players = players
        self.lastSeq = lastSeq
        self.board = board
        self.seatToMove = seatToMove
        self.finished = finished
        self.winnerHex = winnerHex
        self.decidedWinnerHex = decidedWinnerHex
        self.gap = gap
        self.chess = chess
        self.decidedDraw = decidedDraw
        self.lastMoveActorHex = lastMoveActorHex
        self.domino = domino
        self.backgammon = backgammon
    }
}

/// GameFold: replay one game's signed chain into the state
/// the table and the board show. Records fold in seq order; a
/// record whose move is illegal under the game's rules, or
/// that arrives out of turn, is skipped (never applied). A
/// hole in the chain stops the fold: later records wait until
/// the missing ones arrive. Mirrors the Android wire module.
public enum GameFold {
    public static func fold(gameIdHex: String, records: [NodeGameRecord]) -> FoldedGame? {
        let sorted = records
            .filter { $0.game_id.caseInsensitiveCompare(gameIdHex) == .orderedSame }
            .sorted { $0.seq < $1.seq }
        guard let setout = sorted.first(where: { $0.seq == 0 && $0.kind == "setout" }) else {
            return nil
        }
        let players = setout.players
        var board: [Int]? = setout.game_kind == "checkers"
            ? Checkers.initialBoard()
            : (setout.game_kind == "connectfour" ? ConnectFour.initialBoard() : nil)
        var chess: ChessState? = setout.game_kind == "chess" ? ChessState.initial : nil
        var backgammon: BackgammonState? = setout.game_kind == "backgammon"
            ? Backgammon.initialState(gameId: (try? TinyWebHex.decode(gameIdHex)) ?? Data())
            : nil
        var domino: DominoState? = nil
        if setout.game_kind == "dominoes",
           let gid = try? TinyWebHex.decode(gameIdHex) {
            let deal = Dominoes.deal(gameId: gid)
            domino = DominoState(
                hands: [deal.hand0, deal.hand1],
                boneyard: deal.boneyard, chain: [], passes: 0
            )
        }
        var positionCounts: [String: Int] = [:]
        if let c = chess { positionCounts[c.positionKey()] = 1 }
        var lastMoveActorHex: String? = nil
        var seatToMove = 0
        var finished = false
        var winnerHex: String? = nil
        var lastSeq: UInt64 = 0
        var gap = false
        var expected: UInt64 = 1
        for rec in sorted {
            if rec.seq == 0 { continue }
            if rec.seq != expected { gap = true; break }
            expected += 1
            lastSeq = rec.seq
            if finished { continue }
            switch rec.kind {
            case "move":
                if var c = chess, players.count == 2 {
                    let actorSeat = players.firstIndex {
                        $0.caseInsensitiveCompare(rec.actor_member_pubkey) == .orderedSame
                    }
                    if actorSeat == c.seatToMove,
                       let mv = Chess.decodeMove(
                           (try? TinyWebHex.decode(rec.payload)) ?? Data()
                       ),
                       Chess.legalMoves(state: c).contains(mv) {
                        c = Chess.apply(state: c, move: mv)
                        chess = c
                        seatToMove = c.seatToMove
                        lastMoveActorHex = rec.actor_member_pubkey
                        positionCounts[c.positionKey(), default: 0] += 1
                    }
                } else if let b = board, players.count == 2 {
                    let actorSeat = players.firstIndex {
                        $0.caseInsensitiveCompare(rec.actor_member_pubkey) == .orderedSame
                    }
                    if actorSeat == seatToMove {
                        if setout.game_kind == "connectfour" {
                            if let col = ConnectFour.decodeMove(
                                (try? TinyWebHex.decode(rec.payload)) ?? Data()
                            ), ConnectFour.legalColumns(board: b).contains(col) {
                                board = ConnectFour.applyMove(
                                    board: b, column: col, seat: seatToMove
                                )
                                seatToMove = 1 - seatToMove
                                lastMoveActorHex = rec.actor_member_pubkey
                            }
                        } else {
                            let path = Checkers.decodeMove(
                                (try? TinyWebHex.decode(rec.payload)) ?? Data()
                            )
                            if Checkers.legalMoves(board: b, seat: seatToMove).contains(path) {
                                board = Checkers.applyMove(board: b, path: path)
                                seatToMove = 1 - seatToMove
                                lastMoveActorHex = rec.actor_member_pubkey
                            }
                        }
                    }
                } else if let bg = backgammon, players.count == 2 {
                    let actorSeat = players.firstIndex {
                        $0.caseInsensitiveCompare(rec.actor_member_pubkey) == .orderedSame
                    }
                    let payloadData = (try? TinyWebHex.decode(rec.payload)) ?? Data()
                    if actorSeat == seatToMove,
                       Backgammon.winner(state: bg) == nil {
                        if Backgammon.isEndTurn(payloadData) {
                            if let next = Backgammon.endTurn(state: bg) {
                                backgammon = next
                                seatToMove = next.seatToMove
                                lastMoveActorHex = rec.actor_member_pubkey
                            }
                        } else if let mv = Backgammon.decodeMove(payloadData),
                                  let next = Backgammon.apply(state: bg, move: mv) {
                            backgammon = next
                            seatToMove = next.seatToMove
                            lastMoveActorHex = rec.actor_member_pubkey
                        }
                    }
                } else if var d = domino, players.count == 2 {
                    let actorSeat = players.firstIndex {
                        $0.caseInsensitiveCompare(rec.actor_member_pubkey) == .orderedSame
                    }
                    if actorSeat == seatToMove,
                       let mv = Dominoes.decodeMove(
                           (try? TinyWebHex.decode(rec.payload)) ?? Data()
                       ),
                       d.isLegal(mv, seat: seatToMove) {
                        domino = d.applying(mv, seat: seatToMove)
                        // A draw keeps the turn; a play or a pass
                        // hands it over. Only plays and passes
                        // can decide the game, so the finish
                        // rule keys on them.
                        if mv.isPlay || mv.action == Dominoes.passAction {
                            seatToMove = 1 - seatToMove
                            lastMoveActorHex = rec.actor_member_pubkey
                        }
                    }
                } else if players.count == 2 {
                    seatToMove = 1 - seatToMove
                }
            case "resign":
                finished = true
                winnerHex = players.count == 2
                    ? players.first {
                        $0.caseInsensitiveCompare(rec.actor_member_pubkey) != .orderedSame
                    }
                    : nil
            case "finish":
                finished = true
                let payload = (try? TinyWebHex.decode(rec.payload)) ?? Data()
                winnerHex = payload.count == 32 ? payload.twHex : nil
            default:
                break
            }
        }
        var decided: String? = nil
        var decidedDraw = false
        if !finished, players.count == 2 {
            if let b = board {
                if setout.game_kind == "connectfour" {
                    if let seat = ConnectFour.winner(board: b) {
                        decided = players[seat]
                    } else if ConnectFour.isFull(board: b) {
                        decidedDraw = true
                    }
                } else if let seat = Checkers.winner(board: b, seatToMove: seatToMove) {
                    decided = players[seat]
                }
            } else if let c = chess {
                switch Chess.outcome(
                    state: c, repetitions: positionCounts[c.positionKey()] ?? 1
                ) {
                case .checkmate(let winnerSeat):
                    decided = players[winnerSeat]
                case .draw:
                    decidedDraw = true
                case .ongoing:
                    break
                }
            } else if let d = domino {
                if let seat = d.emptiedWinner {
                    decided = players[seat]
                } else if let seat = d.blockedWinner() {
                    decided = players[seat]
                } else if d.isBlockedDraw {
                    decidedDraw = true
                }
            } else if let bg = backgammon {
                if let seat = Backgammon.winner(state: bg) {
                    decided = players[seat]
                }
            }
        }
        return FoldedGame(
            gameIdHex: gameIdHex.lowercased(),
            gameKind: setout.game_kind,
            players: players,
            lastSeq: lastSeq,
            board: board,
            seatToMove: seatToMove,
            finished: finished,
            winnerHex: winnerHex,
            decidedWinnerHex: decided,
            gap: gap,
            chess: chess,
            decidedDraw: decidedDraw,
            lastMoveActorHex: lastMoveActorHex,
            domino: domino,
            backgammon: backgammon
        )
    }

    /// Fold every game in a /games response, most recently
    /// advanced first.
    public static func foldAll(records: [NodeGameRecord]) -> [FoldedGame] {
        var ids: [String] = []
        for rec in records {
            let id = rec.game_id.lowercased()
            if !ids.contains(id) { ids.append(id) }
        }
        return ids.compactMap { fold(gameIdHex: $0, records: records) }
            .sorted { $0.lastSeq > $1.lastSeq }
    }
}

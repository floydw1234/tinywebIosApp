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
    public var battleship: BattleshipState? // battleship only; nil for other kinds
    public var crazyEights: CrazyEightsState? // crazy eights only; nil for other kinds
    public var telephone: TelephoneState? // telephone only; nil for other kinds
    public var trivia: TriviaState? // trivia only; nil for other kinds
    public var promptGame: PromptGameState? // pictionary + charades only
    public var yahtzee: YahtzeeState? // yahtzee only; nil for other kinds
    public var createdAt: UInt64 // the setout's time; orders games across chains
    public var tournamentKind: String? // tournament only: the bracket's game kind

    public init(
        gameIdHex: String, gameKind: String, players: [String], lastSeq: UInt64,
        board: [Int]?, seatToMove: Int, finished: Bool,
        winnerHex: String?, decidedWinnerHex: String?, gap: Bool,
        chess: ChessState? = nil, decidedDraw: Bool = false,
        lastMoveActorHex: String? = nil, domino: DominoState? = nil,
        backgammon: BackgammonState? = nil,
        battleship: BattleshipState? = nil,
        crazyEights: CrazyEightsState? = nil,
        telephone: TelephoneState? = nil,
        trivia: TriviaState? = nil,
        promptGame: PromptGameState? = nil,
        yahtzee: YahtzeeState? = nil,
        createdAt: UInt64 = 0,
        tournamentKind: String? = nil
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
        self.battleship = battleship
        self.crazyEights = crazyEights
        self.telephone = telephone
        self.trivia = trivia
        self.promptGame = promptGame
        self.yahtzee = yahtzee
        self.createdAt = createdAt
        self.tournamentKind = tournamentKind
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
        var battleship: BattleshipState? = setout.game_kind == "battleship"
            ? BattleshipState(commits: [nil, nil], shotsBy: [[], []], reveals: [nil, nil])
            : nil
        var crazyEights: CrazyEightsState? = setout.game_kind == "crazyeights"
            ? CrazyEightsState()
            : nil
        var telephone: TelephoneState? = setout.game_kind == "telephone"
            ? TelephoneState(playerCount: players.count)
            : nil
        var trivia: TriviaState? = nil
        if setout.game_kind == "trivia",
           let gid = try? TinyWebHex.decode(gameIdHex) {
            trivia = TriviaState(
                playerCount: players.count,
                questionIndices: LivePack.pickIndices(
                    gameId: gid, count: LivePack.trivia.count,
                    picks: Trivia.questionCount),
                openedAt: setout.created_at)
        }
        var yahtzee: YahtzeeState? = setout.game_kind == Yahtzee.gameKind
            ? YahtzeeState(playerCount: players.count)
            : nil
        var promptGame: PromptGameState? = nil
        if setout.game_kind == "pictionary" || setout.game_kind == "charades",
           let gid = try? TinyWebHex.decode(gameIdHex) {
            let pack = setout.game_kind == "pictionary"
                ? LivePack.pictionaryWords : LivePack.charadesPrompts
            let indices = LivePack.pickIndices(
                gameId: gid, count: pack.count,
                picks: PromptGame.turnsPerPlayer * players.count)
            promptGame = PromptGameState(
                playerCount: players.count,
                prompts: indices.map { pack[$0] })
        }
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
            if finished {
                // The bench fold still notes a move after
                // the game is finished in its reasons.
                if rec.kind == "move", var y = yahtzee {
                    let actorSeat = players.firstIndex {
                        $0.caseInsensitiveCompare(rec.actor_member_pubkey) == .orderedSame
                    }
                    _ = y.applyMove(
                        payload: (try? TinyWebHex.decode(rec.payload)) ?? Data(),
                        seat: actorSeat, seq: rec.seq)
                    yahtzee = y
                }
                continue
            }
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
                } else if var bs = battleship, players.count == 2 {
                    let actorSeat = players.firstIndex {
                        $0.caseInsensitiveCompare(rec.actor_member_pubkey) == .orderedSame
                    }
                    let payloadData = (try? TinyWebHex.decode(rec.payload)) ?? Data()
                    if let seat = actorSeat, !payloadData.isEmpty {
                        let action = Int(payloadData[payloadData.startIndex])
                        switch action {
                        case Battleship.actionCommit:
                            if payloadData.count == 33, bs.commits[seat] == nil {
                                bs.commits[seat] = payloadData.subdata(in: 1..<33)
                                battleship = bs
                            }
                        case Battleship.actionShot:
                            if payloadData.count == 2, bs.shooterToMove == seat {
                                let cell = Int(payloadData[payloadData.startIndex + 1])
                                if cell < 100,
                                   !bs.shotsBy[seat].contains(where: { $0.cell == cell }) {
                                    bs.shotsBy[seat].append(BattleshipShot(cell: cell))
                                    battleship = bs
                                }
                            }
                        case Battleship.actionAnswer:
                            if let pending = bs.pendingShot, pending.shooter != seat,
                               payloadData.count >= 3 {
                                let cell = Int(payloadData[payloadData.startIndex + 1])
                                let result = Int(payloadData[payloadData.startIndex + 2])
                                if cell == pending.shot.cell, result <= 2 {
                                    var shipId: Int? = nil
                                    if result == 2, payloadData.count == 4 {
                                        shipId = Int(payloadData[payloadData.startIndex + 3])
                                    }
                                    let idx = bs.shotsBy[pending.shooter].count - 1
                                    bs.shotsBy[pending.shooter][idx].result = result
                                    bs.shotsBy[pending.shooter][idx].shipId = shipId
                                    battleship = bs
                                }
                            }
                        case Battleship.actionReveal:
                            if payloadData.count == 43, bs.reveals[seat] == nil,
                               let fleet = Battleship.decodeFleet(payloadData.subdata(in: 33..<43)),
                               Battleship.isValidFleet(fleet) {
                                let salt = payloadData.subdata(in: 1..<33)
                                bs.reveals[seat] = fleet
                                if let commit = bs.commits[seat] {
                                    let member = (try? TinyWebHex.decode(players[seat])) ?? Data()
                                    let gid = (try? TinyWebHex.decode(gameIdHex)) ?? Data()
                                    if Battleship.commitment(
                                        gameId: gid, member: member, salt: salt, fleet: fleet
                                    ) != commit {
                                        bs.cheatSeat = seat
                                    } else if !Battleship.answersAreTrue(
                                        state: bs, defender: seat, fleet: fleet
                                    ) {
                                        bs.cheatSeat = seat
                                    }
                                } else {
                                    bs.cheatSeat = seat // revealed without committing
                                }
                                battleship = bs
                            }
                        default:
                            break
                        }
                        if let now = battleship {
                            if let pending = now.pendingShot {
                                seatToMove = 1 - pending.shooter
                            } else if let next = now.shooterToMove {
                                seatToMove = next
                            }
                        }
                    }
                } else if var ce = crazyEights, players.count == 2 {
                    let actorSeat = players.firstIndex {
                        $0.caseInsensitiveCompare(rec.actor_member_pubkey) == .orderedSame
                    }
                    let payloadData = (try? TinyWebHex.decode(rec.payload)) ?? Data()
                    if let seat = actorSeat {
                        // Before the deal either seat may commit
                        // or reveal; after it, only the seat whose
                        // turn the state carries.
                        let allowed = ce.dealt ? seat == ce.turnSeat : true
                        if allowed {
                            let playersData = players.map {
                                (try? TinyWebHex.decode($0)) ?? Data()
                            }
                            let gid = (try? TinyWebHex.decode(gameIdHex)) ?? Data()
                            if ce.apply(
                                payload: payloadData, seat: seat,
                                gameId: gid, players: playersData
                            ) {
                                crazyEights = ce
                                if ce.dealt { seatToMove = ce.turnSeat }
                                let action = payloadData.first.map { Int($0) } ?? -1
                                if action == 3 || action == 5 {
                                    lastMoveActorHex = rec.actor_member_pubkey
                                }
                            }
                        }
                    }
                } else if var t = telephone {
                    let actorSeat = players.firstIndex {
                        $0.caseInsensitiveCompare(rec.actor_member_pubkey) == .orderedSame
                    }
                    let payloadData = (try? TinyWebHex.decode(rec.payload)) ?? Data()
                    if let seat = actorSeat,
                       t.apply(payload: payloadData, seat: seat) {
                        telephone = t
                        lastMoveActorHex = rec.actor_member_pubkey
                    }
                } else if var y = yahtzee {
                    let actorSeat = players.firstIndex {
                        $0.caseInsensitiveCompare(rec.actor_member_pubkey) == .orderedSame
                    }
                    let payloadData = (try? TinyWebHex.decode(rec.payload)) ?? Data()
                    if y.applyMove(payload: payloadData, seat: actorSeat, seq: rec.seq) {
                        lastMoveActorHex = rec.actor_member_pubkey
                    }
                    yahtzee = y
                    if let current = y.currentSeat { seatToMove = current }
                } else if var pg = promptGame {
                    let actorSeat = players.firstIndex {
                        $0.caseInsensitiveCompare(rec.actor_member_pubkey) == .orderedSame
                    }
                    let payloadData = (try? TinyWebHex.decode(rec.payload)) ?? Data()
                    if let seat = actorSeat,
                       pg.apply(payload: payloadData, seat: seat,
                                drawings: setout.game_kind == "pictionary") {
                        promptGame = pg
                        lastMoveActorHex = rec.actor_member_pubkey
                    }
                } else if var t = trivia {
                    let actorSeat = players.firstIndex {
                        $0.caseInsensitiveCompare(rec.actor_member_pubkey) == .orderedSame
                    }
                    let payloadData = (try? TinyWebHex.decode(rec.payload)) ?? Data()
                    if let seat = actorSeat,
                       t.apply(payload: payloadData, seat: seat, createdAt: rec.created_at) {
                        trivia = t
                        lastMoveActorHex = rec.actor_member_pubkey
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
                if var y = yahtzee {
                    y.applyResign(actorHex: rec.actor_member_pubkey)
                    yahtzee = y
                }
                finished = true
                winnerHex = players.count == 2
                    ? players.first {
                        $0.caseInsensitiveCompare(rec.actor_member_pubkey) != .orderedSame
                    }
                    : nil
            case "finish":
                if var y = yahtzee {
                    y.applyFinish()
                    yahtzee = y
                }
                finished = true
                let payload = (try? TinyWebHex.decode(rec.payload)) ?? Data()
                winnerHex = payload.count == 32 ? payload.twHex : nil
            default:
                break
            }
        }
        var decided: String? = nil
        var decidedDraw = false
        if !finished, players.count >= 2 {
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
            } else if let bs = battleship {
                if let cheat = bs.cheatSeat {
                    decided = players[1 - cheat]
                } else if bs.hitsScored(by: 0) >= Battleship.totalHits {
                    decided = players[0]
                } else if bs.hitsScored(by: 1) >= Battleship.totalHits {
                    decided = players[1]
                }
            } else if let y = yahtzee {
                if y.status == .finished {
                    if y.winnerSeats.count == 1, let seat = y.winnerSeats.first {
                        decided = players[seat]
                    } else {
                        decidedDraw = true
                    }
                }
            } else if let pg = promptGame {
                if pg.isOver {
                    if let seat = pg.winnerSeat {
                        decided = players[seat]
                    } else {
                        decidedDraw = true
                    }
                }
            } else if let t = trivia {
                if t.isOver {
                    if let seat = t.winnerSeat {
                        decided = players[seat]
                    } else {
                        decidedDraw = true
                    }
                }
            } else if let t = telephone {
                if t.isComplete {
                    // No winner — the books are full. The
                    // finish rule for a decided draw applies:
                    // the last entrant's phone closes the game
                    // with an empty finish payload.
                    decidedDraw = true
                }
            } else if let ce = crazyEights {
                if let cheat = ce.cheatSeat {
                    decided = players[1 - cheat]
                } else if ce.dealt {
                    if ce.hands[0].isEmpty {
                        decided = players[0]
                    } else if ce.hands[1].isEmpty {
                        decided = players[1]
                    } else if ce.consecutivePasses >= 2 {
                        if ce.hands[0].count < ce.hands[1].count {
                            decided = players[0]
                        } else if ce.hands[1].count < ce.hands[0].count {
                            decided = players[1]
                        } else {
                            decidedDraw = true
                        }
                    }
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
            backgammon: backgammon,
            battleship: battleship,
            crazyEights: crazyEights,
            telephone: telephone,
            trivia: trivia,
            promptGame: promptGame,
            yahtzee: yahtzee,
            createdAt: setout.created_at,
            tournamentKind: setout.game_kind == "tournament"
                ? (try? TinyWebHex.decode(setout.payload))
                    .flatMap { String(data: $0, encoding: .utf8) }
                : nil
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

import CryptoKit
import XCTest
@testable import TinyWeb

/// The games in shared-games.txt, which Android's tests carry byte for
/// byte: both phones must replay each one to the same state. The file's
/// own heading says how to read it and how to add a game.
final class SharedGamesTests: XCTestCase {
    private static let sharedGamesSHA256 = "8bd44c40c0c3e57ed534f30209e183ac12609e3972b519ab3806ae610f3244dd"

    /// One "=" line: the state after every record above it in its game.
    private struct Expected {
        let after: Int
        let state: String
        let line: Int
    }

    private struct Shared {
        let name: String
        let id: String
        var records: [NodeGameRecord] = []
        var states: [Expected] = []
    }

    private func file() throws -> Data {
        try Data(contentsOf: URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().appendingPathComponent("shared-games.txt"))
    }

    private func read() throws -> [Shared] {
        var out: [Shared] = []
        var kind = ""
        var players: [String] = []
        let lines = String(decoding: try file(), as: UTF8.self).components(separatedBy: "\n")
        for (index, line) in lines.enumerated() where !line.isEmpty && !line.hasPrefix("#") {
            let words = line.components(separatedBy: " ")
            if words[0] == "game" {
                kind = words[1]
                players = words[3].map { person(String($0)) }
                out.append(Shared(name: words.dropFirst(4).joined(separator: " "), id: words[2]))
            } else if words[0] == "=" {
                out[out.count - 1].states.append(Expected(
                    after: out[out.count - 1].records.count, state: String(line.dropFirst(2)), line: index + 1))
            } else {
                let setout = words[1] == "setout"
                out[out.count - 1].records.append(NodeGameRecord(
                    game_id: out[out.count - 1].id, seq: try XCTUnwrap(UInt64(words[0])), kind: words[1],
                    game_kind: setout ? kind : "", actor_member_pubkey: person(words[2]),
                    actor_device_pubkey: person(words[2]), players: setout ? players : [],
                    payload: words[4] == "-" ? "" : words[4], created_at: try XCTUnwrap(UInt64(words[3]))))
            }
        }
        return out
    }

    /// Someone's key is their letter, 64 times.
    private func person(_ letter: String) -> String { String(repeating: letter, count: 64) }

    func testEverySharedGameReplaysToTheStatesInTheFile() throws {
        let games = try read()
        let whole = try games.map { try XCTUnwrap(GameFold.fold(gameIdHex: $0.id, records: $0.records)) }
        var wrong: [String] = []
        for game in games {
            for expected in game.states {
                let folded = try XCTUnwrap(GameFold.fold(
                    gameIdHex: game.id, records: Array(game.records.prefix(expected.after))))
                let state = SharedGameState.of(folded, all: whole)
                if state != expected.state {
                    wrong.append("line \(expected.line), \(game.name) / file: \(expected.state) / phone: \(state)")
                }
            }
        }
        XCTAssertEqual(wrong.count, 0, wrong.prefix(5).joined(separator: " // "))
    }

    func testEveryKindOfGameIsInTheFileAndEachHasStates() throws {
        let games = try read()
        XCTAssertEqual(Set(games.compactMap { $0.records.first?.game_kind }), [
            "backgammon", "battleship", "charades", "checkers", "chess", "connectfour", "crazyeights",
            "dominoes", "pictionary", "telephone", "tournament", "trivia", "yahtzee",
        ])
        XCTAssertTrue(games.allSatisfy { $0.states.last?.after == $0.records.count })
    }

    /// Changing the file here means changing Android's copy too: both tests name this same number.
    func testTheFileIsTheOneBothPhonesCarry() throws {
        XCTAssertEqual(Data(SHA256.hash(data: try file())).twHex, Self.sharedGamesSHA256)
    }
}

/// One game's state in the words shared-games.txt uses. Android's tests write the same words.
private enum SharedGameState {
    static func of(_ game: FoldedGame, all: [FoldedGame]) -> String {
        func who(_ hex: String?) -> String {
            guard let hex else { return "-" }
            let seat = game.players.firstIndex { $0.caseInsensitiveCompare(hex) == .orderedSame }
            return seat.map(String.init) ?? hex.lowercased()
        }
        let decided = game.decidedDraw ? "draw" : who(game.decidedWinnerHex)
        let head: [String] = [
            "last=\(game.lastSeq)", "gap=\(flag(game.gap))", "turn=\(game.seatToMove)",
            "finished=\(flag(game.finished))", "winner=\(who(game.winnerHex))", "decided=\(decided)",
            "moved=\(who(game.lastMoveActorHex))", "|",
        ]
        return (head + table(game, all: all)).joined(separator: " ")
    }

    private static func flag(_ value: Bool) -> String { value ? "1" : "0" }
    private static func or(_ value: Int?) -> String { value.map(String.init) ?? "-" }
    private static func list(_ values: [Int?]) -> String { values.map { or($0) }.joined(separator: ",") }
    private static func lists(_ values: [[Int?]]) -> String { values.map { list($0) }.joined(separator: ";") }
    private static func hexes(_ values: [Data]) -> String {
        values.map { $0.twHex }.sorted().joined(separator: ",")
    }
    private static func text(_ value: String) -> String { Data(value.utf8).twHex }

    private static func table(_ game: FoldedGame, all: [FoldedGame]) -> [String] {
        if let board = game.board { return self.board(board, game) }
        if let chess = game.chess { return self.chess(chess) }
        if let domino = game.domino { return self.domino(domino, side: game.seatToMove) }
        if let backgammon = game.backgammon { return self.backgammon(backgammon) }
        if let battleship = game.battleship { return self.battleship(battleship) }
        if let eights = game.crazyEights { return self.eights(eights) }
        if let telephone = game.telephone { return self.telephone(telephone, players: game.players.count) }
        if let trivia = game.trivia { return self.trivia(trivia) }
        if let prompts = game.promptGame { return self.prompts(prompts) }
        if let yahtzee = game.yahtzee { return self.yahtzee(yahtzee) }
        if let kind = game.tournamentKind { return cup(of: kind, game, all: all) }
        return ["-"]
    }

    private static func board(_ board: [Int], _ game: FoldedGame) -> [String] {
        let squares = board.map(String.init).joined()
        if game.gameKind == "connectfour" {
            return ["board=\(squares)", "may=\(list(ConnectFour.legalColumns(board: board).sorted()))"]
        }
        let moves = Checkers.legalMoves(board: board, seat: game.seatToMove).map { Checkers.encodeMove($0) }
        return ["board=\(squares)", "may=\(hexes(moves))"]
    }

    private static func chess(_ state: ChessState) -> [String] {
        let moves = Chess.legalMoves(state: state).map { Chess.encodeMove($0) }
        return [
            "board=\(state.board.map { String($0, radix: 16) }.joined())", "side=\(state.seatToMove)",
            "castling=\(state.castling)", "passant=\(state.enPassant)", "quiet=\(state.halfmove)",
            "may=\(hexes(moves))",
        ]
    }

    private static func domino(_ state: DominoState, side: Int) -> [String] {
        let chain = state.chain.map { "\($0[0]):\($0[1])" }.joined(separator: ",")
        return [
            "hands=\(lists(state.hands))", "yard=\(list(state.boneyard))", "chain=\(chain)",
            "passes=\(state.passes)", "may=\(list(state.playableTiles(seat: side).sorted()))",
        ]
    }

    private static func backgammon(_ state: BackgammonState) -> [String] {
        let moves = Backgammon.legalMoves(state: state).map { Backgammon.encodeMove($0) }
        return [
            "points=\(list(state.points))", "bar=\(list(state.bar))", "off=\(list(state.off))",
            "dice=\(state.diceIndex)", "left=\(list(state.remaining))", "side=\(state.seatToMove)",
            "may=\(hexes(moves))",
        ]
    }

    private static func battleship(_ state: BattleshipState) -> [String] {
        let shots = state.shotsBy.map { shots in
            shots.map { "\($0.cell):\(or($0.result)):\(or($0.shipId))" }.joined(separator: ",")
        }.joined(separator: ";")
        let shown = state.reveals.map { fleet in
            fleet.map { Battleship.fleetBytes($0).twHex } ?? "-"
        }.joined(separator: ",")
        return [
            "hidden=\(state.commits.map { flag($0 != nil) }.joined())", "shots=\(shots)", "shown=\(shown)",
            "cheat=\(or(state.cheatSeat))", "shooter=\(or(state.shooterToMove))",
            "hits=\(state.hitsScored(by: 0)),\(state.hitsScored(by: 1))",
        ]
    }

    private static func eights(_ state: CrazyEightsState) -> [String] {
        let may = (0..<2).map { state.playableCards(seat: $0).sorted() }
        return [
            "hidden=\(state.commits.map { flag($0 != nil) }.joined())",
            "shown=\(state.salts.map { flag($0 != nil) }.joined())", "hands=\(lists(state.hands))",
            "stock=\(list(state.stock))", "pile=\(list(state.discard))", "suit=\(state.currentSuit)",
            "passes=\(state.consecutivePasses)", "cheat=\(or(state.cheatSeat))", "side=\(state.turnSeat)",
            "may=\(lists(may))",
        ]
    }

    private static func telephone(_ state: TelephoneState, players: Int) -> [String] {
        let books = state.books.map { book in
            book.map { entry in
                "\(entry.seat)" + (entry.isDrawing ? "d" + (entry.blobIdHex ?? "") : "p" + text(entry.text ?? ""))
            }.joined(separator: ",")
        }.joined(separator: ";")
        return ["books=\(books)", "holding=\(list((0..<players).map { state.bookInHand(seat: $0) }))"]
    }

    private static func trivia(_ state: TriviaState) -> [String] {
        let asking = state.currentQuestion.map { question in
            ([question.q] + question.choices + ["\(question.answer)"]).joined(separator: "/")
        } ?? "-"
        return [
            "round=\(state.round)", "scores=\(list(state.scores))", "answers=\(lists(state.answers))",
            "opened=\(state.roundOpenedAt)", "first=\(state.firstCorrectTaken.map { flag($0) }.joined())",
            "questions=\(list(state.questionIndices))", "asking=\(asking)",
        ]
    }

    private static func prompts(_ state: PromptGameState) -> [String] {
        let guesses = state.turnGuesses.map { "\($0.seat)\(text($0.text))" }.joined(separator: ",")
        return [
            "round=\(state.turn)", "scores=\(list(state.scores))", "performer=\(state.performerSeat)",
            "canvas=\(state.drawingBlobIdHex ?? "-")", "guesses=\(guesses)", "prompt=\(state.currentPrompt ?? "-")",
        ]
    }

    private static func yahtzee(_ state: YahtzeeState) -> [String] {
        let dice = state.currentDice.map { $0.map(String.init).joined() } ?? "-"
        return [
            "cards=\(lists(state.scorecards))", "chips=\(list(state.bonusChips))",
            "totals=\(list(state.totals.map { $0.grand }))", "dice=\(dice)", "rolls=\(state.rollsUsed)",
            "scored=\(state.scoresCompleted)", "status=\(state.status)", "side=\(or(state.currentSeat))",
            "best=\(list(state.winnerSeats))", "refused=\(state.invalidReasons.count)",
            state.invalidReasons.last ?? "-",
        ]
    }

    private static func cup(of kind: String, _ game: FoldedGame, all: [FoldedGame]) -> [String] {
        let rounds = Tournament.linkAndAdvance(
            players: game.players, bracketKind: kind, createdAt: game.createdAt, games: all)
        let drawn = rounds.map { round in
            round.map { match in
                "\(or(match.seedA))v\(or(match.seedB)):\(or(match.winnerSeed)):\(match.matchGameIdHex ?? "-"):"
                    + flag(match.drew) + flag(match.isBye)
            }.joined(separator: ",")
        }.joined(separator: ";")
        return ["of=\(kind)", "rounds=\(drawn)", "champion=\(or(Tournament.champion(rounds: rounds)))"]
    }
}

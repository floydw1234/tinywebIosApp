import XCTest
@testable import TinyWeb

/// Whose turn it is, by each game's own rules: the dot on the Game
/// Room and on the game.
final class GameTurnsTests: XCTestCase {
    private let a = String(repeating: "aa", count: 32)
    private let b = String(repeating: "bb", count: 32)
    private let c = String(repeating: "cc", count: 32)
    private let d = String(repeating: "dd", count: 32)

    private func game(_ kind: String, _ players: [String]) -> FoldedGame {
        FoldedGame(
            gameIdHex: "01", gameKind: kind, players: players, lastSeq: 0, board: nil,
            seatToMove: 0, finished: false, winnerHex: nil, decidedWinnerHex: nil, gap: false)
    }

    private func waiting(_ game: FoldedGame) -> [String] {
        [a, b, c, d].filter { game.waits(forMemberHex: $0) }
    }

    func testATwoPlayerGameWaitsForTheSeatToMove() {
        var chess = game("chess", [a, b])
        XCTAssertEqual(waiting(chess), [a])
        XCTAssertTrue(chess.waits(forMemberHex: a.uppercased()))
        XCTAssertFalse(chess.waits(forMemberHex: nil))
        chess.seatToMove = 1
        XCTAssertEqual(waiting(chess), [b])
        chess.gap = true
        XCTAssertEqual(waiting(chess), [], "moves are still arriving")
        chess.gap = false
        chess.decidedWinnerHex = a
        XCTAssertEqual(waiting(chess), [])
        chess.decidedWinnerHex = nil
        chess.finished = true
        XCTAssertEqual(waiting(chess), [])
    }

    func testBattleshipWaitsForEachFleetThenTheShooter() {
        var ships = game("battleship", [a, b])
        ships.battleship = BattleshipState(commits: [nil, nil], shotsBy: [[], []], reveals: [nil, nil])
        XCTAssertEqual(waiting(ships), [a, b])
        ships.battleship?.commits[0] = Data([1])
        XCTAssertEqual(waiting(ships), [b])
        ships.battleship?.commits[1] = Data([1])
        XCTAssertEqual(waiting(ships), [a])
    }

    func testCrazyEightsWaitsForWhoeverMustOpenIt() {
        var eights = game("crazyeights", [a, b])
        eights.crazyEights = CrazyEightsState()
        XCTAssertEqual(waiting(eights), [a, b])
        eights.crazyEights?.commits[0] = Data([1])
        XCTAssertEqual(waiting(eights), [b])
        eights.crazyEights?.commits[1] = Data([1])
        XCTAssertEqual(waiting(eights), [a, b])
        eights.crazyEights?.salts[0] = Data([1])
        XCTAssertEqual(waiting(eights), [b])
    }

    func testGroupGamesWaitForEveryoneWhoCanAct() {
        var books = game("telephone", [a, b, c, d])
        books.telephone = TelephoneState(playerCount: 4)
        XCTAssertEqual(waiting(books), [a, b, c, d])
        XCTAssertEqual(books.telephone?.apply(payload: Data([1]) + Data("cat".utf8), seat: 0), true)
        XCTAssertEqual(waiting(books), [b, c, d])

        var quiz = game("trivia", [a, b])
        quiz.trivia = TriviaState(playerCount: 2, questionIndices: [0, 1], openedAt: 0)
        quiz.trivia?.answers[0][0] = 2
        XCTAssertEqual(waiting(quiz), [b])

        var sketch = game("pictionary", [a, b, c, d])
        sketch.promptGame = PromptGameState(playerCount: 4, prompts: ["cat", "dog"])
        XCTAssertEqual(waiting(sketch), [a], "nothing to guess at yet")
        sketch.promptGame?.drawingBlobIdHex = "ff"
        XCTAssertEqual(waiting(sketch), [b, c, d])
        sketch.promptGame?.turnGuesses = [(seat: 1, text: "cow")]
        XCTAssertEqual(waiting(sketch), [c, d])

        XCTAssertEqual(waiting(game("tournament", [a, b, c, d])), [])
    }
}

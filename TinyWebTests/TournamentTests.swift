import Foundation
import XCTest
@testable import TinyWeb

/// The family cup: bracket shapes, linking, advancement.
final class TournamentTests: XCTestCase {

    private let p0 = Data(repeating: 0x11, count: 32).twHex
    private let p1 = Data(repeating: 0x33, count: 32).twHex
    private let p2 = Data(repeating: 0x55, count: 32).twHex
    private let p3 = Data(repeating: 0x77, count: 32).twHex

    func testBracketShapes() {
        // Two players: straight to a final.
        XCTAssertEqual(Tournament.firstRound(playerCount: 2),
                       [BracketMatch(seedA: 0, seedB: 1)])
        // Three: the top seed takes the bye.
        XCTAssertEqual(Tournament.firstRound(playerCount: 3),
                       [BracketMatch(seedA: 0, seedB: nil, isBye: true),
                        BracketMatch(seedA: 1, seedB: 2)])
        // Four: 1v4, 2v3 by seed.
        XCTAssertEqual(Tournament.firstRound(playerCount: 4),
                       [BracketMatch(seedA: 0, seedB: 3),
                        BracketMatch(seedA: 1, seedB: 2)])
        // Five: byes for the top three seeds.
        XCTAssertEqual(Tournament.firstRound(playerCount: 5),
                       [BracketMatch(seedA: 0, seedB: nil, isBye: true),
                        BracketMatch(seedA: 3, seedB: 4),
                        BracketMatch(seedA: 1, seedB: nil, isBye: true),
                        BracketMatch(seedA: 2, seedB: nil, isBye: true)])
        // Six: byes for the top two seeds; 3v4 and 2v5 play.
        XCTAssertEqual(Tournament.firstRound(playerCount: 6),
                       [BracketMatch(seedA: 0, seedB: nil, isBye: true),
                        BracketMatch(seedA: 3, seedB: 4),
                        BracketMatch(seedA: 1, seedB: nil, isBye: true),
                        BracketMatch(seedA: 2, seedB: 5)])
    }

    private func fakeGame(
        id: String, kind: String = "chess", players: [String],
        finished: Bool, winner: String?, createdAt: UInt64
    ) -> FoldedGame {
        FoldedGame(
            gameIdHex: id, gameKind: kind, players: players, lastSeq: 9,
            board: nil, seatToMove: 0, finished: finished,
            winnerHex: winner, decidedWinnerHex: nil, gap: false,
            createdAt: createdAt)
    }

    func testLinkAndAdvanceToAChampion() {
        let players = [p0, p1, p2, p3]
        let games = [
            fakeGame(id: "aa", players: [p0, p3], finished: true, winner: p0, createdAt: 200),
            fakeGame(id: "bb", players: [p2, p1], finished: true, winner: p2, createdAt: 210),
            fakeGame(id: "cc", players: [p0, p2], finished: true, winner: p2, createdAt: 300),
            // A game from before the tournament never links.
            fakeGame(id: "zz", players: [p0, p3], finished: true, winner: p3, createdAt: 50),
        ]
        let rounds = Tournament.linkAndAdvance(
            players: players, bracketKind: "chess", createdAt: 100, games: games)
        XCTAssertEqual(rounds.count, 2)
        XCTAssertEqual(rounds[0][0].winnerSeed, 0)
        XCTAssertEqual(rounds[0][0].matchGameIdHex, "aa")
        XCTAssertEqual(rounds[0][1].winnerSeed, 2)
        XCTAssertEqual(rounds[1][0].seedA, 0)
        XCTAssertEqual(rounds[1][0].seedB, 2)
        XCTAssertEqual(rounds[1][0].winnerSeed, 2)
        XCTAssertEqual(Tournament.champion(rounds: rounds), 2)
    }

    func testByeAdvancesAndDrawNeedsARematch() {
        let players = [p0, p1, p2]
        var games = [
            fakeGame(id: "dd", players: [p1, p2], finished: true, winner: nil, createdAt: 200),
        ]
        var rounds = Tournament.linkAndAdvance(
            players: players, bracketKind: "chess", createdAt: 100, games: games)
        XCTAssertEqual(rounds[0][0].advancingSeed, 0)   // the bye walks through
        XCTAssertTrue(rounds[0][1].drew)
        XCTAssertNil(rounds[0][1].winnerSeed)
        XCTAssertNil(Tournament.champion(rounds: rounds))
        // The rematch decides it; the final can now be set.
        games.append(
            fakeGame(id: "ee", players: [p1, p2], finished: true, winner: p1, createdAt: 260))
        rounds = Tournament.linkAndAdvance(
            players: players, bracketKind: "chess", createdAt: 100, games: games)
        XCTAssertEqual(rounds[0][1].winnerSeed, 1)
        XCTAssertEqual(rounds[0][1].matchGameIdHex, "ee")
        XCTAssertEqual(rounds[1][0].seedA, 0)
        XCTAssertEqual(rounds[1][0].seedB, 1)
    }

    func testInProgressMatchLinksWithoutAWinner() {
        let players = [p0, p1]
        let games = [
            fakeGame(id: "ff", players: [p0, p1], finished: false, winner: nil, createdAt: 200),
        ]
        let rounds = Tournament.linkAndAdvance(
            players: players, bracketKind: "chess", createdAt: 100, games: games)
        XCTAssertEqual(rounds[0][0].matchGameIdHex, "ff")
        XCTAssertNil(rounds[0][0].winnerSeed)
        XCTAssertFalse(rounds[0][0].drew)
    }

    // MARK: - Fold

    func testFoldReadsTheBracketKindAndStartTime() {
        let gameIdHex = Data((0..<16).map { UInt8($0) }).twHex
        let setout = NodeGameRecord(
            game_id: gameIdHex, seq: 0, kind: "setout", game_kind: "tournament",
            actor_member_pubkey: p0, actor_device_pubkey: p0,
            players: [p0, p1, p2], payload: Data("chess".utf8).twHex,
            created_at: 1_700_000_123)
        let g = GameFold.fold(gameIdHex: gameIdHex, records: [setout])!
        XCTAssertEqual(g.tournamentKind, "chess")
        XCTAssertEqual(g.createdAt, 1_700_000_123)
        XCTAssertEqual(g.players, [p0, p1, p2])
    }
}

import Combine
import Foundation
import XCTest
@testable import TinyWeb

/// What the games on this phone send to the box and show, whichever
/// class holds the code.
final class GamesModelTests: XCTestCase {
    override func setUp() { super.setUp(); SodiumKit.initialize() }

    private final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var _records: [NodeGameRecord] = []
        private var _refuses = false
        private var _asked: [String] = []
        private var _submitted: [Data] = []

        private func locked<T>(_ work: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return work() }
        var records: [NodeGameRecord] { get { locked { _records } } set { locked { _records = newValue } } }
        var refuses: Bool { get { locked { _refuses } } set { locked { _refuses = newValue } } }
        var asked: [String] { locked { _asked } }

        func handle(_ request: URLRequest) -> (Int, Data) {
            let path = String((request.url?.path ?? "").dropFirst("/api".count))
            return locked {
                _asked.append(path)
                switch path {
                case "/games":
                    struct Reply: Encodable { let records: [NodeGameRecord] }
                    return (200, try! JSONEncoder().encode(Reply(records: _records)))
                case "/game-chat": return (200, Data(#"{"lines":[]}"#.utf8))
                // Sitting down starts the game poll, which asks for this too.
                case "/lobby/presence": return (200, Data(#"{"members":[]}"#.utf8))
                case "/content/submit" where _refuses: return (500, Data(#"{"error":"broken"}"#.utf8))
                case "/content/submit":
                    _submitted.append(request.httpBody ?? Data())
                    return (200, Data(#"{"ok":true}"#.utf8))
                default: return (404, Data(#"{"error":"unexpected"}"#.utf8))
                }
            }
        }

        func payloads() throws -> [Data] {
            try locked { _submitted }.map { try Envelope(decoding: $0).payloadCiphertext }
        }
        func posted() throws -> [GameRecord] { try payloads().map { try GameRecord(decoding: $0) } }
    }

    private let other = String(repeating: "bb", count: 32)
    private let third = String(repeating: "ee", count: 32)
    private let table = String(repeating: "cc", count: 16)
    private var bea: NodeUser { NodeUser(pubkey: other, username: "Bea") }
    private var cy: NodeUser { NodeUser(pubkey: third, username: "Cy") }

    @MainActor
    private func makeModel(_ box: Box) async throws -> (model: AppModel, me: String) {
        let member = try SodiumKit.generateSignKeyPair()
        let device = try SodiumKit.generateSignKeyPair()
        let me = member.publicKey.twHex
        let client = TinyWebClient(
            configuration: TinyWebClientConfiguration(
                baseURL: URL(string: "https://home.test/api")!, apiKey: "k"),
            transport: { request in
                let reply = box.handle(request)
                return (reply.1, HTTPURLResponse(
                    url: request.url!, statusCode: reply.0, httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"])!)
            },
            now: { Date(timeIntervalSince1970: 1_700_000_000) })
        let families = FamilyStore.inMemory(legacyStore: nil)
        let record = FamilyRecord(
            nodeURLString: "https://home.test/api",
            meta: EnrollmentMeta(
                displayName: "Me", deviceLabel: "Phone", memberPubkey: me,
                devicePubkey: device.publicKey.twHex, phase: .enrolled),
            memberSeed: member.seed, deviceSeed: device.seed, kind: .home)
        _ = try families.addFamily(record)
        let manager = EnrollmentManager(
            store: families.store(for: record.id), client: client, now: { 1_700_000_000 })
        let model = AppModel(
            enrollmentManager: manager,
            groupSessions: GroupSessionManager(
                identityProvider: { try manager.identity() },
                stateFileURL: FileManager.default.temporaryDirectory
                    .appendingPathComponent("tw-games-\(UUID().uuidString).json")),
            configuration: client.configuration, familyStore: families)
        await model.bootstrap()
        XCTAssertNotNil(model.signedClient)
        model.errorMessage = nil
        return (model, me)
    }

    @MainActor
    private func eventually(
        _ what: String, file: StaticString = #filePath, line: UInt = #line, _ holds: () throws -> Bool
    ) async rethrows {
        for _ in 0..<1000 {
            if try holds() { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("timed out: \(what)", file: file, line: line)
    }

    private func row(
        _ seq: UInt64, _ kind: String, by actor: String, game: String = "",
        players: [String] = [], payload: Data = Data()
    ) -> NodeGameRecord {
        NodeGameRecord(
            game_id: table, seq: seq, kind: kind, game_kind: game,
            actor_member_pubkey: actor, actor_device_pubkey: String(repeating: "dd", count: 32),
            players: players, payload: payload.twHex, created_at: 100 + seq)
    }

    /// A Connect Four game where `first` starts and stacks four in a column.
    private func won(by first: String, over second: String) -> [NodeGameRecord] {
        [row(0, "setout", by: first, game: "connectfour", players: [first, second])]
            + [0, 1, 0, 1, 0, 1, 0].enumerated().map { index, column in
                row(UInt64(index + 1), "move", by: index % 2 == 0 ? first : second,
                    payload: ConnectFour.encodeMove(column))
            }
    }

    @MainActor
    func testSettingOutAGamePostsItAndSitsDown() async throws {
        let box = Box()
        let (model, me) = try await makeModel(box)
        await model.gameRoom.setOutChess(opponent: bea)
        let record = try XCTUnwrap(box.posted().first)
        XCTAssertEqual(try box.posted().count, 1)
        XCTAssertEqual([record.kind, record.gameKind], ["setout", "chess"])
        XCTAssertEqual(record.seq, 0)
        XCTAssertEqual(record.players.map(\.twHex), [me, other])
        XCTAssertEqual(model.gameRoom.openGameIdHex, record.gameId.twHex)
        XCTAssertEqual(model.shownTab, .games)
        XCTAssertEqual(model.path(in: .games), [.gameMatch(record.gameId.twHex)])
        XCTAssertNil(model.errorMessage)
        model.gameRoom.stopGamePolling()
    }

    @MainActor
    func testGroupGamesSeatMeFirstThenThePicks() async throws {
        let box = Box()
        let (model, me) = try await makeModel(box)
        let picks = [bea, cy]
        let outs: [(String, () async -> Void)] = [
            ("telephone", { await model.gameRoom.setOutTelephone(opponents: picks) }),
            ("trivia", { await model.gameRoom.setOutTrivia(opponents: picks) }),
            ("yahtzee", { await model.gameRoom.setOutYahtzee(opponents: picks) }),
            ("pictionary", { await model.gameRoom.setOutPromptGame(kind: "pictionary", opponents: picks) }),
            ("tournament", { await model.gameRoom.setOutTournament(bracketKind: "chess", opponents: picks) }),
        ]
        for (index, (kind, setOut)) in outs.enumerated() {
            await setOut()
            let posted = try box.posted()
            XCTAssertEqual(posted.count, index + 1, kind)
            let record = try XCTUnwrap(posted.last)
            XCTAssertEqual(record.gameKind, kind)
            XCTAssertEqual(record.players.map(\.twHex), [me, other, third], kind)
            XCTAssertEqual(record.payload, kind == "tournament" ? Data("chess".utf8) : Data(), kind)
            XCTAssertEqual(model.gameRoom.openGameIdHex, record.gameId.twHex, kind)
        }
        model.gameRoom.stopGamePolling()
    }

    @MainActor
    func testALiveGameWithTheSamePersonIsOpenedInsteadOfASecondOne() async throws {
        let box = Box()
        let (model, me) = try await makeModel(box)
        box.records = [row(0, "setout", by: me, game: "chess", players: [me, other])]
        await model.gameRoom.setOutChess(opponent: bea)
        XCTAssertEqual(model.gameRoom.openGameIdHex, table)
        XCTAssertEqual(model.shownTab, .games)
        XCTAssertEqual(model.path(in: .games), [.gameMatch(table)])
        XCTAssertTrue(try box.posted().isEmpty)
        model.gameRoom.stopGamePolling()
    }

    @MainActor
    func testAFailedSetOutNamesTheGameAndStaysInTheRoom() async throws {
        let box = Box()
        let (model, _) = try await makeModel(box)
        box.refuses = true
        await model.gameRoom.setOutCheckers(opponent: bea)
        XCTAssertEqual(model.errorMessage?.hasPrefix("Checkers didn't set out — "), true, model.errorMessage ?? "nil")
        XCTAssertEqual(model.gameRoom.openGameIdHex, "")
        XCTAssertEqual(model.path(in: .games), [])
    }

    @MainActor
    func testTheWinnersPhoneClosesTheGame() async throws {
        let box = Box()
        let (model, me) = try await makeModel(box)
        box.records = won(by: me, over: other)
        model.go(to: [.gameMatch(table)], in: .games)
        model.gameRoom.openGame(table.uppercased())
        try await eventually("finish posted") { try !box.posted().isEmpty }
        model.gameRoom.stopGamePolling()
        let finish = try XCTUnwrap(box.posted().first)
        XCTAssertEqual(finish.kind, "finish")
        XCTAssertEqual(finish.seq, 8)
        XCTAssertEqual(finish.payload.twHex, me)
    }

    /// Every few seconds is for a game that is being looked at.
    @MainActor
    func testLeavingTheGamesTabStopsAskingForMoves() async throws {
        let (model, _) = try await makeModel(Box())
        model.go(to: [.gameMatch(table)], in: .games)
        model.gameRoom.openGame(table)
        XCTAssertTrue(model.gameRoom.isPolling)
        model.show(.games)
        XCTAssertTrue(model.gameRoom.isPolling)
        model.show(.chats)
        XCTAssertFalse(model.gameRoom.isPolling)
        XCTAssertEqual(model.path(in: .games), [.gameMatch(table)], "it is still open there")
    }

    @MainActor
    func testTheLosersPhoneLeavesClosingToTheWinner() async throws {
        let box = Box()
        let (model, me) = try await makeModel(box)
        box.records = won(by: other, over: me)
        model.go(to: [.gameMatch(table)], in: .games)
        model.gameRoom.openGame(table)
        await model.gameRoom.refreshGames()
        model.gameRoom.stopGamePolling()
        XCTAssertEqual(model.gameRoom.games.first?.decidedWinnerHex, other)
        XCTAssertTrue(box.asked.contains("/game-chat"))
        XCTAssertTrue(try box.posted().isEmpty)
    }

    @MainActor
    func testAMoveFollowsTheLastRecord() async throws {
        let box = Box()
        let (model, me) = try await makeModel(box)
        box.records = [row(0, "setout", by: me, game: "connectfour", players: [me, other])]
        await model.gameRoom.refreshGames()
        await model.gameRoom.makeConnectFourMove(game: try XCTUnwrap(model.gameRoom.games.first), column: 3)
        let move = try XCTUnwrap(box.posted().first)
        XCTAssertEqual(move.kind, "move")
        XCTAssertEqual(move.seq, 1)
        XCTAssertEqual(move.payload, ConnectFour.encodeMove(3))
    }

    @MainActor
    func testChatIsTrimmedAndSaysWhetherItWent() async throws {
        let box = Box()
        let (model, _) = try await makeModel(box)
        model.gameRoom.openGame(table)
        let sent = await model.gameRoom.sendGameChat(text: "  nice move ")
        XCTAssertTrue(sent)
        XCTAssertEqual(try GameChat(decoding: XCTUnwrap(box.payloads().first)).text, "nice move")
        let blank = await model.gameRoom.sendGameChat(text: "   ")
        XCTAssertFalse(blank)
        XCTAssertEqual(try box.payloads().count, 1)
        box.refuses = true
        let refused = await model.gameRoom.sendGameChat(text: "again")
        XCTAssertFalse(refused)
        XCTAssertNotNil(model.errorMessage)
        model.gameRoom.stopGamePolling()
    }

    @MainActor
    func testTheCrazyEightsSaltIsLockedInOnItsOwnStaysOnThisPhoneAndIsShownOnceBothAreIn() async throws {
        let box = Box()
        let (model, me) = try await makeModel(box)
        let setout = row(0, "setout", by: me, game: "crazyeights", players: [me, other])
        box.records = [setout]
        await model.gameRoom.refreshGames()
        // Nothing posts until the game is open.
        XCTAssertNil(model.gameRoom.crazySalt(gameIdHex: table))
        XCTAssertTrue(try box.posted().isEmpty)
        // Nobody presses anything: opening the game locks the salt in.
        model.gameRoom.openGame(table)
        try await eventually("committed") { try !box.posted().isEmpty }
        model.gameRoom.stopGamePolling()
        let salt = try XCTUnwrap(model.gameRoom.crazySalt(gameIdHex: table))
        let gameId = try TinyWebHex.decode(table)
        let mine = CrazyEights.saltCommitment(gameId: gameId, member: try TinyWebHex.decode(me), salt: salt)
        // Asking again before the box shows the commit reuses the same salt.
        XCTAssertTrue(try box.posted().allSatisfy { $0.payload == CrazyEights.encodeCommit(mine) })

        let theirs = CrazyEights.saltCommitment(
            gameId: gameId, member: try TinyWebHex.decode(other), salt: Data(repeating: 7, count: 32))
        box.records = [
            setout,
            row(1, "move", by: me, payload: CrazyEights.encodeCommit(mine)),
            row(2, "move", by: other, payload: CrazyEights.encodeCommit(theirs)),
        ]
        model.gameRoom.openGame(table)
        try await eventually("revealed") {
            try box.posted().contains { $0.payload == CrazyEights.encodeReveal(salt) }
        }
        model.gameRoom.stopGamePolling()
    }

    /// A screen that shows the model must hear when a game changes.
    @MainActor
    func testTheScreenHearsAboutNewGames() async throws {
        let box = Box()
        let (model, me) = try await makeModel(box)
        var heard = 0
        let listening = model.objectWillChange.sink { heard += 1 }
        defer { listening.cancel() }
        box.records = [row(0, "setout", by: me, game: "chess", players: [me, other])]
        await model.gameRoom.refreshGames()
        XCTAssertEqual(model.gameRoom.games.count, 1)
        XCTAssertGreaterThan(heard, 0)
    }

    /// The room asks again every three seconds, and stops when told to.
    @MainActor
    func testTheRoomKeepsAskingOnlyWhileItIsOpen() async throws {
        let box = Box()
        let (model, _) = try await makeModel(box)
        func asked() -> Int { box.asked.filter { $0 == "/games" }.count }
        let before = asked()
        model.gameRoom.startGamePolling()
        await eventually("first") { asked() > before }
        let opened = asked()
        await eventually("again") { asked() > opened }
        model.gameRoom.stopGamePolling()
        try await Task.sleep(nanoseconds: 500_000_000)
        let left = asked()
        try await Task.sleep(nanoseconds: 3_500_000_000)
        XCTAssertEqual(asked(), left)
    }
}

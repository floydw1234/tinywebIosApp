import Combine
import Foundation
import os

/// What the game room needs from the family it belongs to.
@MainActor
protocol GamesHost: AnyObject {
    var signedClient: TinyWebClient? { get }
    var activeFamilyId: String? { get }
    var myPubkeyHex: String? { get }
    var isOnScreen: Bool { get }
    var housePath: [HouseDestination] { get set }
    var errorMessage: String? { get set }
    func activeIdentity() throws -> TinyWebIdentity
    @discardableResult
    func request(_ work: @MainActor (TinyWebClient) async throws -> Void) async -> Bool
    func refreshGameRoomLobbyPresence() async
}

extension AppModel: GamesHost {}

/// The game room of one family: its tables, the open match and its
/// chat, and everything this phone sends for them.
@MainActor
public final class GamesModel: ObservableObject {
    private static let log = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "TinyWeb", category: "Games")

    /// The family this room belongs to, which owns it. Once it is gone
    /// the room acts like a phone with no connection to its box.
    weak var host: (any GamesHost)?

    private var signedClient: TinyWebClient? { host?.signedClient }
    private var activeFamilyId: String? { host?.activeFamilyId }
    private var myPubkeyHex: String? { host?.myPubkeyHex }
    private var isOnScreen: Bool { host?.isOnScreen ?? false }
    private var housePath: [HouseDestination] {
        get { host?.housePath ?? [] }
        set { host?.housePath = newValue }
    }

    private func activeIdentity() throws -> TinyWebIdentity {
        guard let host else { throw BoxRequestError.notConnected }
        return try host.activeIdentity()
    }

    @discardableResult
    private func request(_ work: @MainActor (TinyWebClient) async throws -> Void) async -> Bool {
        await host?.request(work) ?? false
    }

    // MARK: The tables

    @Published public private(set) var games: [FoldedGame] = []
    @Published public internal(set) var openGameIdHex: String = ""
    @Published public private(set) var gameChatLines: [NodeGameChatLine] = []
    private var gamePollTask: Task<Void, Never>?

    private func reloadGames() async throws {
        guard let client = signedClient else { return }
        let records = try await client.getGames()
        games = GameFold.foldAll(records: records)
        if !openGameIdHex.isEmpty {
            gameChatLines = try await client.getGameChat(gameIdHex: openGameIdHex)
        }
    }

    /// Refresh the table; failures stay quiet (the poll retries).
    public func refreshGames() async {
        do {
            try await reloadGames()
            var acted = false
            if let open = games.first(where: { $0.gameIdHex == openGameIdHex }) {
                if open.gameKind == "battleship" {
                    acted = await maybeBattleshipDuties(game: open)
                } else if open.gameKind == "crazyeights" {
                    acted = await maybeCrazyEightsDuties(game: open)
                }
            }
            if !acted {
                await maybePostGameFinish()
            }
        } catch {
            // The next poll retries; the enclosing refresh step
            // still hears about it so launch can retry sooner.
            RefreshStepContext.record(error: error, message: nil)
        }
    }

    /// When the open game's board has decided a winner but no
    /// finish record exists yet, the winner's phone posts it —
    /// one rule, so the two phones never race to close the game.
    private func maybePostGameFinish() async {
        switch housePath.last {
        case .gameRoom, .gameMatch(_): break
        default: return
        }
        guard let me = myPubkeyHex,
              let game = games.first(where: { $0.gameIdHex == openGameIdHex }),
              !game.finished, !game.gap,
              let client = signedClient
        else { return }
        // A win is posted by the winner; a decided draw by the
        // player who made the last move. Either way exactly one
        // phone closes the game.
        let finishPayload: Data
        if let winner = game.decidedWinnerHex,
           winner.caseInsensitiveCompare(me) == .orderedSame {
            guard let winnerKey = try? TinyWebHex.decode(winner) else { return }
            finishPayload = winnerKey
        } else if game.decidedDraw,
                  let last = game.lastMoveActorHex,
                  last.caseInsensitiveCompare(me) == .orderedSame {
            finishPayload = Data()
        } else {
            return
        }
        do {
            let identity = try activeIdentity()
            let record = GameRecord(
                gameId: try TinyWebHex.decode(game.gameIdHex),
                seq: game.lastSeq + 1, kind: "finish",
                payload: finishPayload)
            try await client.submitContent(Games.buildRecordEnvelope(record: record, identity: identity))
            try await reloadGames()
        } catch { /* the room shows the decided board either way */ }
    }

    public func startGamePolling() {
        // A late answer must not start polling for a family that
        // has left the screen.
        guard isOnScreen else { return }
        if gamePollTask != nil { return }
        gamePollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.refreshGames()
                await self.host?.refreshGameRoomLobbyPresence()
                try? await Task.sleep(nanoseconds: 3_000_000_000)
            }
        }
    }

    public func stopGamePolling() {
        gamePollTask?.cancel()
        gamePollTask = nil
    }

    /// Sitting down at a match: remember it, start watching it,
    /// and hand the screen back from the lobby grid if the call
    /// is up (the call keeps running).
    public func openGame(_ gameIdHex: String) {
        openGameIdHex = gameIdHex.lowercased()
        startGamePolling()
        Task { await refreshGames() }
    }

    /// Set out a new checkers game: I sit at seat 0 (bottom,
    /// first move) and the match opens at once.
    public func setOutCheckers(opponent: NodeUser) async {
        await setOut(gameKind: "checkers", opponent: opponent)
    }

    /// Set out a new chess game: I sit at seat 0 (White,
    /// bottom, first move) and the match opens at once.
    public func setOutChess(opponent: NodeUser) async {
        await setOut(gameKind: "chess", opponent: opponent)
    }

    /// Set out a new Connect Four game: I sit at seat 0
    /// (red) and drop first.
    public func setOutConnectFour(opponent: NodeUser) async {
        await setOut(gameKind: "connectfour", opponent: opponent)
    }

    /// Set out a new dominoes game: I sit at seat 0 and
    /// lead. The deal comes from the game id, the same on
    /// both phones.
    public func setOutDominoes(opponent: NodeUser) async {
        await setOut(gameKind: "dominoes", opponent: opponent)
    }

    /// Set out a new backgammon game: I sit at seat 0 and
    /// take the first turn. The dice come from the game id,
    /// the same on both phones.
    public func setOutBackgammon(opponent: NodeUser) async {
        await setOut(gameKind: "backgammon", opponent: opponent)
    }

    /// Set out a new battleship game: I sit at seat 0 and
    /// shoot first, once both fleets are committed.
    public func setOutBattleship(opponent: NodeUser) async {
        await setOut(gameKind: "battleship", opponent: opponent)
    }

    private func setOut(gameKind: String, opponent: NodeUser) async {
        // One live match per kind against the same player:
        // if one is already on the table, go back to it
        // instead of setting out a second one.
        await refreshGames()
        if let me = myPubkeyHex,
           let existing = games.first(where: {
               !$0.finished && $0.gameKind == gameKind && $0.players.count == 2
                   && Set($0.players.map { $0.lowercased() })
                       == Set([me.lowercased(), opponent.pubkey.lowercased()])
           }) {
            openGameIdHex = existing.gameIdHex
            housePath = [.gameRoom, .gameMatch(existing.gameIdHex)]
            startGamePolling()
            return
        }
        guard let client = setOutClient(gameName: gameKindTitle(gameKind)) else { return }
        do {
            let identity = try activeIdentity()
            let gameId = Data((0..<16).map { _ in UInt8.random(in: UInt8.min...UInt8.max) })
            let record = GameRecord(
                gameId: gameId, seq: 0, kind: "setout", gameKind: gameKind,
                players: [identity.member.publicKey, try TinyWebHex.decode(opponent.pubkey)])
            try await client.submitContent(Games.buildRecordEnvelope(record: record, identity: identity))
            openGameIdHex = gameId.twHex
            housePath = [.gameRoom, .gameMatch(gameId.twHex)]
            startGamePolling()
            await refreshGames()
        } catch { surfaceSetOutError(error, gameName: gameKindTitle(gameKind)) }
    }

    public func makeGameMove(game: FoldedGame, path: [Int]) async {
        await postGameRecord(game: game, kind: "move", payload: Checkers.encodeMove(path))
    }

    public func makeChessMove(game: FoldedGame, move: Chess.Move) async {
        await postGameRecord(game: game, kind: "move", payload: Chess.encodeMove(move))
    }

    public func makeConnectFourMove(game: FoldedGame, column: Int) async {
        await postGameRecord(game: game, kind: "move", payload: ConnectFour.encodeMove(column))
    }

    public func makeDominoMove(game: FoldedGame, move: Dominoes.Move) async {
        await postGameRecord(game: game, kind: "move", payload: Dominoes.encodeMove(move))
    }

    public func makeBackgammonMove(game: FoldedGame, move: Backgammon.Move) async {
        await postGameRecord(game: game, kind: "move", payload: Backgammon.encodeMove(move))
    }

    public func endBackgammonTurn(game: FoldedGame) async {
        await postGameRecord(game: game, kind: "move", payload: Backgammon.encodeEndTurn())
    }

    public func postBattleshipAction(game: FoldedGame, payload: Data) async {
        await postGameRecord(game: game, kind: "move", payload: payload)
    }

    // MARK: - Battleship local fleets and automatic answers

    /// The fleet and salt live only on this phone, under the
    /// owning family + game id (`FamilyStateManifest`), until the
    /// end-of-game reveal. Pre-manifest global keys are adopted
    /// one-way (copy + delete) on first read; a missing secret is
    /// missing (nil), exactly as before.
    public func battleshipLocalFleet(gameIdHex: String) -> (salt: Data, fleet: [Battleship.Ship])? {
        guard let familyId = activeFamilyId else { return nil }
        let defaults = UserDefaults.standard
        guard let saltHex = FamilyStateManifest.namespacedOrAdoptLegacy(
                defaults: defaults,
                namespacedKey: FamilyStateManifest.battleshipSaltKey(
                    familyId: familyId, gameIdHex: gameIdHex),
                legacyKey: FamilyStateManifest.legacyBattleshipSaltKey(gameIdHex: gameIdHex)),
              let fleetHex = FamilyStateManifest.namespacedOrAdoptLegacy(
                defaults: defaults,
                namespacedKey: FamilyStateManifest.battleshipFleetKey(
                    familyId: familyId, gameIdHex: gameIdHex),
                legacyKey: FamilyStateManifest.legacyBattleshipFleetKey(gameIdHex: gameIdHex)),
              let salt = try? TinyWebHex.decode(saltHex),
              let fleetData = try? TinyWebHex.decode(fleetHex),
              let fleet = Battleship.decodeFleet(fleetData) else {
            return nil
        }
        return (salt, fleet)
    }

    public func saveBattleshipLocal(gameIdHex: String, salt: Data, fleet: [Battleship.Ship]) {
        guard let familyId = activeFamilyId else {
            Self.log.error("Battleship secret not stored: no active family")
            return
        }
        let defaults = UserDefaults.standard
        defaults.set(salt.twHex, forKey: FamilyStateManifest.battleshipSaltKey(
            familyId: familyId, gameIdHex: gameIdHex))
        defaults.set(Battleship.fleetBytes(fleet).twHex, forKey: FamilyStateManifest.battleshipFleetKey(
            familyId: familyId, gameIdHex: gameIdHex))
    }

    /// Commit the drafted fleet: store it locally, then post
    /// the commitment hash as a game action.
    public func commitBattleship(game: FoldedGame, salt: Data, fleet: [Battleship.Ship]) async {
        guard let meHex = myPubkeyHex,
              let member = try? TinyWebHex.decode(meHex),
              let gid = try? TinyWebHex.decode(game.gameIdHex) else { return }
        saveBattleshipLocal(gameIdHex: game.gameIdHex, salt: salt, fleet: fleet)
        let hash = Battleship.commitment(gameId: gid, member: member, salt: salt, fleet: fleet)
        await postBattleshipAction(game: game, payload: Battleship.encodeCommit(hash))
    }

    public func shootBattleship(game: FoldedGame, cell: Int) async {
        await postBattleshipAction(game: game, payload: Battleship.encodeShot(cell: cell))
    }

    /// When a shot is waiting on me, my phone answers it
    /// truthfully from the local fleet — by construction it
    /// cannot lie, and the reveal would catch it if it did.
    /// When the game is decided, my phone reveals its fleet
    /// so the answers can be checked. Both ride the same
    /// refresh that posts game finishes.
    /// Returns true when it posted a record — the caller
    /// then leaves the finish record for the next poll, so
    /// two posts never spend the same seq.
    public func maybeBattleshipDuties(game: FoldedGame) async -> Bool {
        guard let bs = game.battleship,
              let meHex = myPubkeyHex,
              let mySeat = game.players.firstIndex(where: {
                  $0.caseInsensitiveCompare(meHex) == .orderedSame
              }),
              let local = battleshipLocalFleet(gameIdHex: game.gameIdHex) else { return false }
        if let pending = bs.pendingShot, pending.shooter != mySeat {
            let priorHits = Set(bs.shotsBy[pending.shooter].compactMap {
                ($0.result ?? 0) > 0 ? $0.cell : nil
            })
            let truth = Battleship.trueResult(
                fleet: local.fleet, cell: pending.shot.cell, priorHits: priorHits
            )
            await postBattleshipAction(
                game: game,
                payload: Battleship.encodeAnswer(
                    cell: pending.shot.cell, result: truth.result, shipId: truth.shipId
                )
            )
            return true
        }
        let decided = game.finished || game.decidedWinnerHex != nil
        if decided, bs.commits[mySeat] != nil, bs.reveals[mySeat] == nil {
            await postBattleshipAction(
                game: game,
                payload: Battleship.encodeReveal(salt: local.salt, fleet: local.fleet)
            )
            return true
        }
        return false
    }



    // MARK: - Crazy Eights salts and automatic reveals

    /// Set out a new crazy eights game: I sit at seat 0 and
    /// play first once the deck is dealt.
    public func setOutCrazyEights(opponent: NodeUser) async {
        await setOut(gameKind: "crazyeights", opponent: opponent)
    }

    public func postCrazyAction(game: FoldedGame, payload: Data) async {
        await postGameRecord(game: game, kind: "move", payload: payload)
    }

    /// The salt lives only on this phone, under the owning family
    /// + game id (`FamilyStateManifest`), until it is revealed.
    /// Pre-manifest global keys are adopted one-way (copy + delete)
    /// on first read; a missing salt is missing (nil).
    public func crazySalt(gameIdHex: String) -> Data? {
        guard let familyId = activeFamilyId,
              let hex = FamilyStateManifest.namespacedOrAdoptLegacy(
                defaults: .standard,
                namespacedKey: FamilyStateManifest.crazySaltKey(
                    familyId: familyId, gameIdHex: gameIdHex),
                legacyKey: FamilyStateManifest.legacyCrazySaltKey(gameIdHex: gameIdHex)),
              let salt = try? TinyWebHex.decode(hex) else {
            return nil
        }
        return salt
    }

    /// Lock in a fresh salt: store it locally, then post its
    /// commitment hash. The salt itself stays secret until
    /// both sides are locked in.
    public func commitCrazyEights(game: FoldedGame) async {
        guard let meHex = myPubkeyHex,
              let member = try? TinyWebHex.decode(meHex),
              let gid = try? TinyWebHex.decode(game.gameIdHex) else { return }
        guard let familyId = activeFamilyId else {
            // Committing without a stored salt would strand the
            // game (the reveal could never be posted): abort here.
            Self.log.error("Crazy Eights salt not stored: no active family")
            return
        }
        let salt = Data((0..<32).map { _ in UInt8.random(in: UInt8.min...UInt8.max) })
        UserDefaults.standard.set(salt.twHex, forKey: FamilyStateManifest.crazySaltKey(
            familyId: familyId, gameIdHex: game.gameIdHex))
        let hash = CrazyEights.saltCommitment(gameId: gid, member: member, salt: salt)
        await postCrazyAction(game: game, payload: CrazyEights.encodeCommit(hash))
    }

    public func playCrazyCard(game: FoldedGame, card: Int, declaredSuit: Int?) async {
        await postCrazyAction(
            game: game,
            payload: CrazyEights.encodePlay(card: card, declaredSuit: declaredSuit)
        )
    }

    public func drawCrazyCard(game: FoldedGame) async {
        await postCrazyAction(game: game, payload: CrazyEights.encodeDraw())
    }

    public func passCrazy(game: FoldedGame) async {
        await postCrazyAction(game: game, payload: CrazyEights.encodePass())
    }

    /// Once both salts are locked in, revealing mine is
    /// safe — neither side can change theirs anymore — so
    /// the phone posts the reveal on its own during the
    /// game refresh. Returns true when it posted, so the
    /// caller leaves the finish record for the next poll.
    public func maybeCrazyEightsDuties(game: FoldedGame) async -> Bool {
        guard let ce = game.crazyEights,
              let meHex = myPubkeyHex,
              let mySeat = game.players.firstIndex(where: {
                  $0.caseInsensitiveCompare(meHex) == .orderedSame
              }),
              ce.commits[0] != nil, ce.commits[1] != nil,
              ce.salts[mySeat] == nil,
              let salt = crazySalt(gameIdHex: game.gameIdHex) else { return false }
        await postCrazyAction(game: game, payload: CrazyEights.encodeReveal(salt))
        return true
    }


    // MARK: - Telephone

    /// Pass out the books: a telephone game seats 3–6 —
    /// me plus the picked players, in pick order.
    public func setOutTelephone(opponents: [NodeUser]) async {
        guard opponents.count + 1 >= Telephone.minPlayers,
              opponents.count + 1 <= Telephone.maxPlayers else { return }
        guard let client = setOutClient(gameName: "Drawing Telephone") else { return }
        do {
            let identity = try activeIdentity()
            let gameId = Data((0..<16).map { _ in UInt8.random(in: UInt8.min...UInt8.max) })
            var players = [identity.member.publicKey]
            for opponent in opponents {
                players.append(try TinyWebHex.decode(opponent.pubkey))
            }
            let record = GameRecord(
                gameId: gameId, seq: 0, kind: "setout", gameKind: "telephone",
                players: players)
            try await client.submitContent(Games.buildRecordEnvelope(record: record, identity: identity))
            openGameIdHex = gameId.twHex
            housePath = [.gameRoom, .gameMatch(gameId.twHex)]
            startGamePolling()
            await refreshGames()
        } catch { surfaceSetOutError(error, gameName: "Drawing Telephone") }
    }

    @discardableResult
    public func postTelephonePhrase(game: FoldedGame, text: String) async -> Bool {
        await postGameRecord(
            game: game, kind: "move", payload: Telephone.encodePhrase(text))
    }

    /// Upload the drawing to the blob store, then post the
    /// entry naming it — pages are PNGs on the box.
    public func postTelephoneDrawing(game: FoldedGame, png: Data) async {
        await request { client in
            let blobId = try await client.uploadBlob(png)
            let blobData = try TinyWebHex.decode(blobId)
            await postGameRecord(
                game: game, kind: "move",
                payload: Telephone.encodeDrawing(blobId: blobData))
        }
    }

    public func fetchTelephoneDrawing(blobIdHex: String) async -> Data? {
        guard let client = signedClient else { return nil }
        return try? await client.fetchBlob(blobId: blobIdHex)
    }




    // MARK: - Pictionary + charades

    /// The prompt games seat 3–6 — me plus the picked
    /// players, in pick order. Played live in the lobby.
    public func setOutPromptGame(kind: String, opponents: [NodeUser]) async {
        guard opponents.count + 1 >= PromptGame.minPlayers,
              opponents.count + 1 <= PromptGame.maxPlayers else { return }
        guard let client = setOutClient(gameName: gameKindTitle(kind)) else { return }
        do {
            let identity = try activeIdentity()
            let gameId = Data((0..<16).map { _ in UInt8.random(in: UInt8.min...UInt8.max) })
            var players = [identity.member.publicKey]
            for opponent in opponents {
                players.append(try TinyWebHex.decode(opponent.pubkey))
            }
            let record = GameRecord(
                gameId: gameId, seq: 0, kind: "setout", gameKind: kind,
                players: players)
            try await client.submitContent(Games.buildRecordEnvelope(record: record, identity: identity))
            openGameIdHex = gameId.twHex
            housePath = [.gameRoom, .gameMatch(gameId.twHex)]
            startGamePolling()
            await refreshGames()
        } catch { surfaceSetOutError(error, gameName: gameKindTitle(kind)) }
    }

    /// Upload the canvas to the blob store, then post the
    /// drawing record naming it.
    public func postPromptDrawing(game: FoldedGame, png: Data) async {
        guard let pg = game.promptGame, !pg.isOver else { return }
        await request { client in
            let blobId = try await client.uploadBlob(png)
            let blobData = try TinyWebHex.decode(blobId)
            await postGameRecord(
                game: game, kind: "move",
                payload: PromptGame.encodeDrawing(turn: pg.turn, blobId: blobData))
        }
    }

    @discardableResult
    public func postPromptGuess(game: FoldedGame, text: String) async -> Bool {
        guard let pg = game.promptGame, !pg.isOver else { return false }
        return await postGameRecord(
            game: game, kind: "move",
            payload: PromptGame.encodeGuess(turn: pg.turn, text: text))
    }

    public func postPromptGiveUp(game: FoldedGame) async {
        guard let pg = game.promptGame, !pg.isOver else { return }
        await postGameRecord(
            game: game, kind: "move",
            payload: PromptGame.encodeGiveUp(turn: pg.turn))
    }

    public func fetchPromptDrawing(blobIdHex: String) async -> Data? {
        guard let client = signedClient else { return nil }
        return try? await client.fetchBlob(blobId: blobIdHex)
    }

    // MARK: - Trivia

    /// Trivia night seats 2–6 — me plus the picked
    /// players, in pick order. Played live in the lobby.
    public func setOutTrivia(opponents: [NodeUser]) async {
        guard opponents.count + 1 >= 2,
              opponents.count + 1 <= 6 else { return }
        guard let client = setOutClient(gameName: "Trivia night") else { return }
        do {
            let identity = try activeIdentity()
            let gameId = Data((0..<16).map { _ in UInt8.random(in: UInt8.min...UInt8.max) })
            var players = [identity.member.publicKey]
            for opponent in opponents {
                players.append(try TinyWebHex.decode(opponent.pubkey))
            }
            let record = GameRecord(
                gameId: gameId, seq: 0, kind: "setout", gameKind: "trivia",
                players: players)
            try await client.submitContent(Games.buildRecordEnvelope(record: record, identity: identity))
            openGameIdHex = gameId.twHex
            housePath = [.gameRoom, .gameMatch(gameId.twHex)]
            startGamePolling()
            await refreshGames()
        } catch { surfaceSetOutError(error, gameName: "Trivia night") }
    }

    public func postTriviaAnswer(game: FoldedGame, choice: Int) async {
        guard let t = game.trivia, !t.isOver else { return }
        await postGameRecord(
            game: game, kind: "move",
            payload: Trivia.encodeAnswer(round: t.round, choice: choice))
    }

    public func postTriviaClose(game: FoldedGame) async {
        guard let t = game.trivia, !t.isOver else { return }
        await postGameRecord(
            game: game, kind: "move",
            payload: Trivia.encodeClose(round: t.round))
    }

    // MARK: - Yahtzee

    /// Yahtzee seats 2–6 — me plus the picked players,
    /// in pick order. Dice arrive in the records; this
    /// phone only claims rolls and categories.
    public func setOutYahtzee(opponents: [NodeUser]) async {
        guard opponents.count + 1 >= 2,
              opponents.count + 1 <= 6 else { return }
        guard let client = setOutClient(gameName: gameKindTitle(Yahtzee.gameKind)) else { return }
        do {
            let identity = try activeIdentity()
            let gameId = Data((0..<16).map { _ in UInt8.random(in: UInt8.min...UInt8.max) })
            var players = [identity.member.publicKey]
            for opponent in opponents {
                players.append(try TinyWebHex.decode(opponent.pubkey))
            }
            let record = GameRecord(
                gameId: gameId, seq: 0, kind: "setout", gameKind: Yahtzee.gameKind,
                players: players)
            try await client.submitContent(Games.buildRecordEnvelope(record: record, identity: identity))
            openGameIdHex = gameId.twHex
            housePath = [.gameRoom, .gameMatch(gameId.twHex)]
            startGamePolling()
            await refreshGames()
        } catch { surfaceSetOutError(error, gameName: gameKindTitle(Yahtzee.gameKind)) }
    }

    public func rollYahtzee(game: FoldedGame, dice: [Int], holdMask: Int) async {
        guard let y = game.yahtzee, y.status == .playing,
              let payload = Yahtzee.encodeRoll(dice: dice, holdMask: holdMask)
        else { return }
        await postGameRecord(game: game, kind: "move", payload: payload)
    }

    public func scoreYahtzee(game: FoldedGame, category: Int) async {
        guard let y = game.yahtzee, y.status == .playing,
              let payload = Yahtzee.encodeScore(category: category)
        else { return }
        await postGameRecord(game: game, kind: "move", payload: payload)
    }

    // MARK: - Tournament

    /// Start a family cup: the setout names the bracket
    /// kind in its payload and the seeds in its players
    /// (me first, then the picks in pick order).
    public func setOutTournament(bracketKind: String, opponents: [NodeUser]) async {
        guard opponents.count + 1 >= 2,
              opponents.count + 1 <= 6 else { return }
        guard let client = setOutClient(gameName: "Tournament") else { return }
        do {
            let identity = try activeIdentity()
            let gameId = Data((0..<16).map { _ in UInt8.random(in: UInt8.min...UInt8.max) })
            var players = [identity.member.publicKey]
            for opponent in opponents {
                players.append(try TinyWebHex.decode(opponent.pubkey))
            }
            let record = GameRecord(
                gameId: gameId, seq: 0, kind: "setout", gameKind: "tournament",
                players: players, payload: Data(bracketKind.utf8))
            try await client.submitContent(Games.buildRecordEnvelope(record: record, identity: identity))
            openGameIdHex = gameId.twHex
            housePath = [.gameRoom, .gameMatch(gameId.twHex)]
            startGamePolling()
            await refreshGames()
        } catch { surfaceSetOutError(error, gameName: "Tournament") }
    }

    public func resignGame(game: FoldedGame) async {
        await postGameRecord(game: game, kind: "resign", payload: Data())
    }

    @discardableResult
    private func postGameRecord(game: FoldedGame, kind: String, payload: Data) async -> Bool {
        await request { client in
            let identity = try activeIdentity()
            let record = GameRecord(
                gameId: try TinyWebHex.decode(game.gameIdHex),
                seq: game.lastSeq + 1, kind: kind, payload: payload)
            try await client.submitContent(Games.buildRecordEnvelope(record: record, identity: identity))
            await refreshGames()
        }
    }

    @discardableResult
    public func sendGameChat(text: String) async -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !openGameIdHex.isEmpty else { return false }
        return await request { client in
            let identity = try activeIdentity()
            let chat = GameChat(
                gameId: try TinyWebHex.decode(openGameIdHex),
                chatId: Data((0..<16).map { _ in UInt8.random(in: UInt8.min...UInt8.max) }),
                text: trimmed)
            try await client.submitContent(Games.buildChatEnvelope(chat: chat, identity: identity))
            await refreshGames()
        }
    }

    // MARK: Saying why a game did not set out

    /// The signed client a set-out posts with. Without one the
    /// game cannot reach the box: say so on screen rather than
    /// return quietly (a silent stop read as "tapping a game does
    /// nothing", Dec 17).
    private func setOutClient(gameName: String) -> TinyWebClient? {
        if let client = signedClient { return client }
        host?.errorMessage = "\(gameName) didn't set out — this phone isn't connected to the family box yet."
        return nil
    }

    /// Game set-out failures name the game and the failure in
    /// plain words (Game Room redesign, Nov 27, 2026), e.g.
    /// "Chess didn't set out — the box didn't answer." All other
    /// failures keep the existing `surface(_:)` wording.
    private func surfaceSetOutError(_ error: Error, gameName: String) {
        let friendly = FriendlyError.message(for: error)
        let reason: String
        switch friendly {
        case FriendlyError.boxNotAnswering:
            reason = "the box didn't answer"
        case FriendlyError.cantReachBox:
            reason = "the family box can't be reached"
        case FriendlyError.notPartOfFamily:
            reason = "this phone isn't part of the family yet"
        case FriendlyError.somethingWentWrong:
            reason = "something went wrong"
        default:
            var text = friendly
            while text.hasSuffix(".") { text.removeLast() }
            if let first = text.first {
                text = first.lowercased() + text.dropFirst()
            }
            reason = text
        }
        host?.errorMessage = "\(gameName) didn't set out — \(reason)."
    }
}

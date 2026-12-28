import AVKit
import SwiftUI

/// The game room: a table with the family's games on it, a
/// standing voice lobby (device presence + lobby signals,
/// never a call), and — one push deeper — the checkers board
/// with its own table talk. Playing, typing, and talking all
/// happen in this one room.
struct GameRoomView: View {
    @ObservedObject var model: AppModel
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var pickingFor: String? = nil
    @State private var telephonePicks: Set<String> = []
    @State private var pickingTournamentKind = false
    @State private var tournamentBracketKind = "chess"
    @State private var tournamentPicks: Set<String> = []
    @State private var triviaPicks: Set<String> = []
    @State private var promptPicks: Set<String> = []
    @State private var yahtzeePicks: Set<String> = []
    @State private var buildingOn: BlockBuilderPage? = nil

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                // The family has one TV; a neighborhood has none.
                if NeighborhoodPolicy.showsWatchTV(isClan: model.isClanFamily) {
                    TVCardView(model: model)
                }
                tableSection
                shelfSection
                groupEventsSection
                trophySection
                lobbySection
            }
            .padding()
        }
        // Pinned above the scroll, so a set-out error is seen from
        // wherever the shelf was tapped.
        .safeAreaInset(edge: .top) { ErrorBanner(model: model) }
        .background(AppBackground())
        .navigationTitle(AppTab.games.title)
        // The picker opens over the room. Inline below the shelf it
        // rendered off-screen and a tile tap looked dead (Dec 17).
        .sheet(isPresented: pickerShown) {
            NavigationStack {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        if opponents.isEmpty {
                            noOpponentsNote
                        }
                        pickerSection
                    }
                    .padding()
                }
                .background(AppBackground())
                .navigationTitle(pickerTitle)
                .navigationBarTitleDisplayMode(.inline)
            }
            .presentationDetents([.medium, .large])
        }
        .fullScreenCover(item: $buildingOn) { page in
            BlockBuilderView(builder: model.blockBuilder, page: page)
        }
        .task { await model.blockBuilder.refresh() }
        .task {
            model.gameRoom.startGamePolling()
            await model.gameRoom.refreshGames()
            await model.lobby.refreshGameRoomLobbyPresence()
        }
    }

    /// SF Symbol (or the chess glyph) for a game kind, shared
    /// by the table cards and the shelf tiles.
    @ViewBuilder
    private func gameIcon(_ gameKind: String) -> some View {
        if gameKind == "chess" {
            Text("♞").font(.title)
        } else {
            Image(systemName: gameSymbol(gameKind)).font(.title2)
        }
    }

    private func gameSymbol(_ gameKind: String) -> String {
        switch gameKind {
        case "connectfour": return "square.grid.3x3.fill"
        case "dominoes": return "rectangle.split.2x1"
        case "backgammon": return "dice"
        case "battleship": return "target"
        case "crazyeights": return "rectangle.stack.fill"
        case "telephone": return "scribble.variable"
        case "tournament": return "trophy"
        case "trivia": return "questionmark.circle"
        case "pictionary": return "pencil.and.scribble"
        case "charades": return "theatermasks"
        case "yahtzee": return "dice.fill"
        default: return "checkerboard.rectangle"
        }
    }

    private func iPlay(_ game: FoldedGame) -> Bool {
        game.players.contains {
            $0.caseInsensitiveCompare(model.myPubkeyHex ?? "") == .orderedSame
        }
    }

    private var tableSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("On the table").font(.title3).bold()
            // Finished games put themselves away (William,
            // Nov 20, 2026): the table holds only games still
            // being played; finished ones live on the shelf.
            let onTable = model.gameRoom.games.filter { !$0.finished }
            if onTable.isEmpty {
                Text("No games on the table right now. Set one out and someone will wander over.")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            ForEach(onTable, id: \.gameIdHex) { game in
                NavigationLink(value: HouseDestination.gameMatch(game.gameIdHex)) {
                    HStack(spacing: 12) {
                        gameIcon(game.gameKind)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(gameKindTitle(game.gameKind))
                                    .font(.headline).lineLimit(1)
                                ActionDot(shown: game.waits(forMemberHex: model.myPubkeyHex))
                            }
                            Text(playerNames(game))
                                .font(.subheadline).lineLimit(1)
                            Text(gameStatusText(model: model, game: game))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text(iPlay(game) ? "Play" : "Watch")
                            .font(.caption).bold()
                            .padding(.horizontal, 8).padding(.vertical, 4)
                            .background(Color.secondary.opacity(0.15), in: Capsule())
                        Image(systemName: "chevron.right")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
                    .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 20))
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var shelfTiles: [(kind: String, name: String, caption: String, symbol: String)] {
        [
            ("checkers", "Checkers", "2 players · 10 min", "checkerboard.rectangle"),
            ("chess", "Chess", "2 players · 20 min", "crown.fill"),
            ("connectfour", "Connect Four", "2 players · 5 min", "square.grid.3x3.fill"),
            ("dominoes", "Dominoes", "2–4 players · 15 min", "rectangle.split.2x1"),
            ("backgammon", "Backgammon", "2 players · 15 min", "dice"),
            ("battleship", "Battleship", "2 players · 10 min", "target"),
            ("crazyeights", "Crazy Eights", "2–5 players · 10 min", "rectangle.stack.fill"),
            ("telephone", "Drawing Telephone", "4+ players · 15 min", "scribble.variable"),
            ("pictionary", "Pictionary", "4+ players · 15 min", "pencil.and.scribble"),
            ("yahtzee", "Yahtzee", "2–6 players · 20 min", "dice.fill"),
        ]
    }

    private var shelfColumns: Int { LargeText.shelfColumns(at: typeSize) }

    private var shelfSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Game shelf").font(.title3).bold()
            Text("Tap one to set it out")
                .font(.caption).foregroundStyle(.secondary)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: shelfColumns), spacing: 10) {
                ForEach(shelfTiles, id: \.kind) { tile in
                    Button { pickingFor = tile.kind } label: {
                        shelfTile(name: tile.name, caption: tile.caption, symbol: tile.symbol)
                    }
                    .buttonStyle(.plain)
                }
                // Only where the family's server has it.
                if model.blockBuilder.isAvailable {
                    Button { Task { buildingOn = await model.blockBuilder.openPage() } } label: {
                        shelfTile(name: "Block Builder", caption: "Build together", symbol: "cube.fill")
                    }
                    .buttonStyle(.plain)
                }
            }
            // Charades stays off the shelf while the lobby is
            // voice-only (William, Nov 20, 2026) — it needs
            // a camera. The game itself stays in the code.
        }
    }

    private func shelfTile(name: String, caption: String, symbol: String) -> some View {
        VStack(spacing: 6) {
            Image(systemName: symbol).font(.title2)
            Text(name)
                .font(.subheadline).bold()
            Text(caption)
                .font(.caption2).foregroundStyle(.secondary)
        }
        .lineLimit(shelfColumns == 3 ? 1 : 2)
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 12).padding(.horizontal, 4)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 20))
    }

    private var groupEventsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Group events").font(.title3).bold()
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) { groupEventTiles }
                VStack(spacing: 10) { groupEventTiles }
            }
        }
    }

    @ViewBuilder
    private var groupEventTiles: some View {
        Button {
            pickingTournamentKind = true
        } label: {
            groupEventTile(title: "Tournament", caption: "Family cup", symbol: "trophy")
        }
        .buttonStyle(.plain)
        Button {
            pickingFor = "trivia"
        } label: {
            groupEventTile(title: "Trivia night", caption: "Group quiz", symbol: "questionmark.circle")
        }
        .buttonStyle(.plain)
    }

    private func groupEventTile(title: String, caption: String, symbol: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: symbol).font(.title3)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline).bold()
                Text(caption).font(.caption2).foregroundStyle(.secondary)
            }
            Spacer()
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 10).padding(.horizontal, 12)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16))
    }

    /// Everyone this phone can play: the family minus me.
    private var opponents: [NodeUser] {
        model.users.filter { $0.pubkey != model.myPubkeyHex }
    }

    /// Shown or hidden with the picker state; dismissing clears
    /// every pick so the next tile starts fresh.
    private var pickerShown: Binding<Bool> {
        Binding(
            get: { pickingFor != nil || pickingTournamentKind },
            set: { shown in
                guard !shown else { return }
                pickingFor = nil
                pickingTournamentKind = false
                telephonePicks = []
                tournamentPicks = []
                triviaPicks = []
                promptPicks = []
                yahtzeePicks = []
            })
    }

    private var pickerTitle: String {
        if pickingTournamentKind { return "Tournament" }
        switch pickingFor {
        case "tournament"?: return "Tournament"
        case "trivia"?: return "Trivia night"
        case let kind?: return gameKindTitle(kind)
        case nil: return ""
        }
    }

    /// With nobody else in the family there is no one to pick;
    /// say so instead of showing an empty list.
    private var noOpponentsNote: some View {
        Text("Nobody else is in the family yet. Invite someone from the Front Door, then set a game out together.")
            .font(.callout)
            .foregroundStyle(.secondary)
    }

    private var pickerSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            if pickingTournamentKind {
                Text("What is the cup played at?").font(.headline)
                ForEach(["checkers", "chess", "connectfour", "dominoes", "backgammon", "battleship", "crazyeights"], id: \.self) { kind in
                    Button {
                        tournamentBracketKind = kind
                        pickingTournamentKind = false
                        pickingFor = "tournament"
                    } label: {
                        Text(gameKindTitle(kind)).frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.glass)
                }
                Button("Cancel") { pickingTournamentKind = false }
            } else if let kind = pickingFor {
                if kind == "tournament" {
                    Text("Who's in the cup? Pick at least one other player — seeds go in pick order.").font(.headline)
                    ForEach(model.users.filter { $0.pubkey != model.myPubkeyHex }, id: \.pubkey) { user in
                        Button {
                            if tournamentPicks.contains(user.pubkey) {
                                tournamentPicks.remove(user.pubkey)
                            } else if tournamentPicks.count < 5 {
                                tournamentPicks.insert(user.pubkey)
                            }
                        } label: {
                            HStack {
                                Text(user.username).frame(maxWidth: .infinity)
                                if tournamentPicks.contains(user.pubkey) {
                                    Image(systemName: "checkmark.circle.fill")
                                }
                            }
                        }
                        .buttonStyle(.glass)
                    }
                    Button {
                        let chosen = model.users.filter { tournamentPicks.contains($0.pubkey) }
                        pickingFor = nil
                        tournamentPicks = []
                        Task { await model.gameRoom.setOutTournament(bracketKind: tournamentBracketKind, opponents: chosen) }
                    } label: {
                        Label("Start the cup", systemImage: "trophy")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.glassProminent)
                    .disabled(tournamentPicks.isEmpty)
                    Button("Cancel") { pickingFor = nil; tournamentPicks = [] }
                } else if kind == "trivia" {
                    Text("Who's playing trivia? Pick at least one other player.").font(.headline)
                    ForEach(model.users.filter { $0.pubkey != model.myPubkeyHex }, id: \.pubkey) { user in
                        Button {
                            if triviaPicks.contains(user.pubkey) {
                                triviaPicks.remove(user.pubkey)
                            } else if triviaPicks.count < 5 {
                                triviaPicks.insert(user.pubkey)
                            }
                        } label: {
                            HStack {
                                Text(user.username).frame(maxWidth: .infinity)
                                if triviaPicks.contains(user.pubkey) {
                                    Image(systemName: "checkmark.circle.fill")
                                }
                            }
                        }
                        .buttonStyle(.glass)
                    }
                    Button {
                        let chosen = model.users.filter { triviaPicks.contains($0.pubkey) }
                        pickingFor = nil
                        triviaPicks = []
                        Task { await model.gameRoom.setOutTrivia(opponents: chosen) }
                    } label: {
                        Label("Start trivia night", systemImage: "questionmark.circle")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.glassProminent)
                    .disabled(triviaPicks.isEmpty)
                    Button("Cancel") { pickingFor = nil; triviaPicks = [] }
                } else if kind == "yahtzee" {
                    Text("Who's rolling? Pick at least one other player — up to six can sit at the table.").font(.headline)
                    ForEach(model.users.filter { $0.pubkey != model.myPubkeyHex }, id: \.pubkey) { user in
                        Button {
                            if yahtzeePicks.contains(user.pubkey) {
                                yahtzeePicks.remove(user.pubkey)
                            } else if yahtzeePicks.count < 5 {
                                yahtzeePicks.insert(user.pubkey)
                            }
                        } label: {
                            HStack {
                                Text(user.username).frame(maxWidth: .infinity)
                                if yahtzeePicks.contains(user.pubkey) {
                                    Image(systemName: "checkmark.circle.fill")
                                }
                            }
                        }
                        .buttonStyle(.glass)
                    }
                    Button {
                        let chosen = model.users.filter { yahtzeePicks.contains($0.pubkey) }
                        pickingFor = nil
                        yahtzeePicks = []
                        Task { await model.gameRoom.setOutYahtzee(opponents: chosen) }
                    } label: {
                        Label("Start Yahtzee", systemImage: "dice.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.glassProminent)
                    .disabled(yahtzeePicks.isEmpty)
                    Button("Cancel") { pickingFor = nil; yahtzeePicks = [] }
                } else if kind == "pictionary" || kind == "charades" {
                    Text(kind == "pictionary"
                         ? "Who's drawing? The game needs at least three players."
                         : "Who's acting? The game needs at least three players.").font(.headline)
                    ForEach(model.users.filter { $0.pubkey != model.myPubkeyHex }, id: \.pubkey) { user in
                        Button {
                            if promptPicks.contains(user.pubkey) {
                                promptPicks.remove(user.pubkey)
                            } else if promptPicks.count < 5 {
                                promptPicks.insert(user.pubkey)
                            }
                        } label: {
                            HStack {
                                Text(user.username).frame(maxWidth: .infinity)
                                if promptPicks.contains(user.pubkey) {
                                    Image(systemName: "checkmark.circle.fill")
                                }
                            }
                        }
                        .buttonStyle(.glass)
                    }
                    Button {
                        let chosen = model.users.filter { promptPicks.contains($0.pubkey) }
                        let theKind = kind
                        pickingFor = nil
                        promptPicks = []
                        Task { await model.gameRoom.setOutPromptGame(kind: theKind, opponents: chosen) }
                    } label: {
                        Label(kind == "pictionary" ? "Start pictionary" : "Start charades",
                              systemImage: kind == "pictionary" ? "pencil.and.scribble" : "theatermasks")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.glassProminent)
                    .disabled(promptPicks.count < 2)
                    Button("Cancel") { pickingFor = nil; promptPicks = [] }
                } else if kind == "telephone" {
                    Text("Who's playing? The books need at least three pairs of hands — pick at least two.").font(.headline)
                    ForEach(model.users.filter { $0.pubkey != model.myPubkeyHex }, id: \.pubkey) { user in
                        Button {
                            if telephonePicks.contains(user.pubkey) {
                                telephonePicks.remove(user.pubkey)
                            } else if telephonePicks.count < Telephone.maxPlayers - 1 {
                                telephonePicks.insert(user.pubkey)
                            }
                        } label: {
                            HStack {
                                Text(user.username).frame(maxWidth: .infinity)
                                if telephonePicks.contains(user.pubkey) {
                                    Image(systemName: "checkmark.circle.fill")
                                }
                            }
                        }
                        .buttonStyle(.glass)
                    }
                    Button {
                        let chosen = model.users.filter { telephonePicks.contains($0.pubkey) }
                        pickingFor = nil
                        telephonePicks = []
                        Task { await model.gameRoom.setOutTelephone(opponents: chosen) }
                    } label: {
                        Label("Pass out the books", systemImage: "book.pages")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.glassProminent)
                    .disabled(telephonePicks.count < Telephone.minPlayers - 1)
                    Button("Cancel") { pickingFor = nil; telephonePicks = [] }
                } else {
                    Text("Who are you playing?").font(.headline)
                    ForEach(model.users.filter { $0.pubkey != model.myPubkeyHex }, id: \.pubkey) { user in
                        Button {
                            pickingFor = nil
                            Task {
                                switch kind {
                                case "chess":
                                    await model.gameRoom.setOutChess(opponent: user)
                                case "connectfour":
                                    await model.gameRoom.setOutConnectFour(opponent: user)
                                case "dominoes":
                                    await model.gameRoom.setOutDominoes(opponent: user)
                                case "backgammon":
                                    await model.gameRoom.setOutBackgammon(opponent: user)
                                case "battleship":
                                    await model.gameRoom.setOutBattleship(opponent: user)
                                case "crazyeights":
                                    await model.gameRoom.setOutCrazyEights(opponent: user)
                                default:
                                    await model.gameRoom.setOutCheckers(opponent: user)
                                }
                            }
                        } label: {
                            Text(user.username).frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.glass)
                    }
                    Button("Cancel") { pickingFor = nil }
                }
            }
        }
    }

    private var lobbySection: some View {
        GameRoomVoiceLobbySection(model: model)
    }


    /// The trophy shelf: wins counted from the folded
    /// history — no records of its own, the games are the
    /// truth. Telephone books crown nobody.
    private var trophySection: some View {
        let finished = model.gameRoom.games.filter { $0.finished && $0.gameKind != "telephone" }
        return Group {
            if !finished.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Trophy shelf").font(.title3).bold()
                    if let leader = cupLeader {
                        Label(leader, systemImage: "trophy.fill")
                            .font(.subheadline).fontWeight(.semibold)
                    }
                    NavigationLink {
                        TrophyShelfDetailView(
                            leader: cupLeader,
                            trophyLines: trophyLines,
                            recentResults: recentResults)
                    } label: {
                        Text("See all")
                            .font(.subheadline)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 20))
            }
        }
    }

    private var cupLeader: String? {
        var totals: [String: Int] = [:]
        for g in model.gameRoom.games where g.finished && g.gameKind != "telephone" {
            if let w = g.winnerHex { totals[w, default: 0] += 1 }
        }
        guard let best = totals.max(by: { $0.value < $1.value }), best.value > 0 else {
            return nil
        }
        return "\(model.userName(forPubkeyHex: best.key)) leads the family cup — \(best.value) wins"
    }

    private var trophyLines: [(kind: String, text: String)] {
        var wins: [String: [String: Int]] = [:]
        for g in model.gameRoom.games where g.finished && g.gameKind != "telephone" {
            if let w = g.winnerHex { wins[g.gameKind, default: [:]][w, default: 0] += 1 }
        }
        return wins.keys.sorted().map { kind in
            let board = wins[kind]!
            let parts = board
                .sorted { $0.value > $1.value }
                .map { "\(model.userName(forPubkeyHex: $0.key)) \($0.value)" }
            return (kind, parts.joined(separator: " · "))
        }
    }

    private var recentResults: [String] {
        model.gameRoom.games
            .filter { $0.finished && $0.gameKind != "telephone" }
            .prefix(3)
            .map { g in
                if let w = g.winnerHex {
                    let others = g.players.filter {
                        $0.caseInsensitiveCompare(w) != .orderedSame
                    }
                    let loser = others.first.map {
                        model.userName(forPubkeyHex: $0)
                    } ?? "the table"
                    return "\(gameKindTitle(g.gameKind)) — \(model.userName(forPubkeyHex: w)) beat \(loser)"
                }
                return "\(gameKindTitle(g.gameKind)) — a draw"
            }
    }

    private func playerNames(_ game: FoldedGame) -> String {
        game.players.map { model.userName(forPubkeyHex: $0) }.joined(separator: " vs ")
    }
}

/// Full trophy shelf: standings and recent results, one tap
/// down from the compact card in the Game Room. Content is the
/// existing rendering, moved unchanged from the room.
struct TrophyShelfDetailView: View {
    let leader: String?
    let trophyLines: [(kind: String, text: String)]
    let recentResults: [String]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                if let leader {
                    Label(leader, systemImage: "trophy.fill")
                        .font(.subheadline).fontWeight(.semibold)
                }
                ForEach(trophyLines, id: \.kind) { line in
                    HStack {
                        Text(gameKindTitle(line.kind))
                        Spacer()
                        Text(line.text).foregroundStyle(.secondary)
                    }
                    .font(.subheadline)
                }
                ForEach(recentResults, id: \.self) { result in
                    Text(result)
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
        }
        .background(AppBackground())
        .navigationTitle("Trophy shelf")
    }
}

/// The game-room voice lobby on the room and match screens.
struct GameRoomVoiceLobbySection: View {
    @ObservedObject var model: AppModel
    @AppStorage private var hasJoinedLobbyOnce: Bool

    init(model: AppModel) {
        self.model = model
        _hasJoinedLobbyOnce = AppStorage(
            wrappedValue: false,
            FamilyStateManifest.joinedLobbyKey(familyId: model.familyId ?? ""))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Voice lobby").font(.title3).bold()
            if !hasJoinedLobbyOnce {
                Text("Step in and talk while you play — a standing room, not a call. It never rings anyone.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if !model.lobby.gameRoomLobbyOccupants.isEmpty {
                Text(occupantLine)
                    .font(.subheadline)
            }
            if model.lobby.isInGameRoomLobby {
                LobbyBarView(model: model)
            } else {
                let full = model.lobby.gameRoomLobbyOccupants.count >= GameRoomLobby.maxOccupants
                WordsRow(spacing: 10) {
                    HStack(spacing: 10) {
                        Image(systemName: "person.3.fill")
                            .foregroundStyle(model.lobby.isGameRoomLobbyLive ? .green : .secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(model.lobby.isGameRoomLobbyLive ? "Someone is in the lobby" : "Quiet right now")
                                .font(.subheadline).bold()
                            if full {
                                Text("Full — \(GameRoomLobby.maxOccupants) people max")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    if full {
                        Text("Full").font(.subheadline).bold().foregroundStyle(.secondary)
                    } else {
                        Button("Join") {
                            Task {
                                await model.lobby.joinGameRoomLobby()
                                if model.lobby.isInGameRoomLobby { hasJoinedLobbyOnce = true }
                            }
                        }
                            .buttonStyle(.glassProminent)
                            .disabled(model.calls.callPhase.isActive || model.groupCalls.isInGroupCall)
                            .accessibilityIdentifier("gamelobby.join")
                    }
                }
                .padding(12)
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16))
            }
        }
    }

    private var occupantLine: String {
        let names = model.lobby.gameRoomLobbyOccupants.map {
            model.userName(forPubkeyHex: $0.member_pubkey)
        }
        return "In the lobby: \(names.joined(separator: ", "))"
    }
}

/// System audio-route picker for the lobby bar, in the
/// style of a phone call's route list: tapping it offers
/// speaker / handset / Bluetooth devices. This is the one
/// lobby route control; the call screens keep their Speaker
/// toggle (no AVRoutePickerView existed before this).
struct LobbyAudioRoutePicker: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        view.prioritizesVideoDevices = false
        view.tintColor = .label
        view.activeTintColor = .systemGreen
        return view
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}

/// While you are in the lobby, quick mute and leave — no call UI.
struct LobbyBarView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        WordsRow {
            HStack(spacing: 8) {
                Image(systemName: "person.3.fill").foregroundStyle(.green)
                Text("In the voice lobby").font(.subheadline).bold()
            }
            LobbyAudioRoutePicker()
                .frame(width: 30, height: 30)
                .accessibilityIdentifier("gamelobby.routePicker")
                .accessibilityLabel("Audio route")
            Button(model.lobby.gameRoomLobbyMuted ? "Unmute" : "Mute") { model.lobby.toggleGameRoomLobbyMute() }
                .buttonStyle(.glass)
            Button("Leave", role: .destructive) {
                Task { await model.lobby.leaveGameRoomLobby() }
            }
            .buttonStyle(.glass)
        }
        .padding(12)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16))
    }
}

/// The display name for a game kind, shared by the table
/// and the match.
func gameKindTitle(_ gameKind: String) -> String {
    switch gameKind {
    case "chess": return "Chess"
    case "checkers": return "Checkers"
    case "connectfour": return "Connect Four"
    case "dominoes": return "Dominoes"
    case "backgammon": return "Backgammon"
    case "battleship": return "Battleship"
    case "crazyeights": return "Crazy Eights"
    case "telephone": return "Drawing Telephone"
    case "tournament": return "Family Cup"
    case "trivia": return "Trivia Night"
    case "pictionary": return "Pictionary"
    case "charades": return "Charades"
    case "yahtzee": return "Yahtzee"
    default: return gameKind.capitalized
    }
}

/// One line of status for a folded game, shared by the table
/// and the match.
@MainActor
func gameStatusText(model: AppModel, game: FoldedGame) -> String {
    let winner = game.winnerHex ?? game.decidedWinnerHex
    if game.finished || winner != nil {
        guard let winner else { return "A draw." }
        return "\(model.userName(forPubkeyHex: winner)) won."
    }
    if game.decidedDraw { return "A draw." }
    if game.gap { return "Waiting for moves to arrive from the box…" }
    let mine = game.waits(forMemberHex: model.myPubkeyHex)
    if game.gameKind == "tournament" { return "" }
    if !game.hasOneSeatToMove { return mine ? "Your move." : "Waiting for the others…" }
    if game.players.indices.contains(game.seatToMove) {
        let next = game.players[game.seatToMove]
        let base = mine
            ? "Your move."
            : "Waiting for \(model.userName(forPubkeyHex: next))…"
        if let chess = game.chess,
           Chess.isInCheck(board: chess.board, seat: chess.seatToMove) {
            return "Check — \(base)"
        }
        return base
    }
    return ""
}

/// The checkers match: the board, the table talk, and the
/// lobby — one screen, like sitting at the table.
struct GameMatchView: View {
    @ObservedObject var model: AppModel
    let gameIdHex: String
    @State private var chatText = ""
    @State private var sending = false
    @State private var confirmResign = false

    private var game: FoldedGame? {
        model.gameRoom.games.first { $0.gameIdHex == gameIdHex }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                ErrorBanner(model: model)
                if let game {
                    Text(game.players.map { model.userName(forPubkeyHex: $0) }.joined(separator: "  vs  "))
                        .font(.headline)
                    Text(gameStatusText(model: model, game: game))
                        .font(.subheadline).foregroundStyle(.secondary)
                    if game.gameKind == "chess" {
                        ChessBoardView(model: model, game: game)
                    } else if game.gameKind == "connectfour" {
                        ConnectFourBoardView(model: model, game: game)
                    } else if game.gameKind == "dominoes" {
                        DominoesBoardView(model: model, game: game)
                    } else if game.gameKind == "backgammon" {
                        BackgammonBoardView(model: model, game: game)
                    } else if game.gameKind == "battleship" {
                        BattleshipBoardView(model: model, game: game)
                    } else if game.gameKind == "crazyeights" {
                        CrazyEightsBoardView(model: model, game: game)
                    } else if game.gameKind == "telephone" {
                        TelephoneBoardView(model: model, game: game)
                    } else if game.gameKind == "tournament" {
                        TournamentBracketView(model: model, game: game)
                    } else if game.gameKind == "trivia" {
                        TriviaBoardView(model: model, game: game)
                    } else if game.gameKind == "yahtzee" {
                        YahtzeeBoardView(model: model, game: game)
                    } else if game.gameKind == "pictionary" || game.gameKind == "charades" {
                        PromptGameBoardView(model: model, game: game)
                    } else {
                        CheckersBoardView(model: model, game: game)
                    }
                    if iPlay(game) && !game.finished {
                        resignRow(game)
                    }
                    reactionRow
                    chatSection(game)
                    lobbySection
                } else {
                    Text("This game is not on the box yet — head back to the Game Room and it will catch up.")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
            }
            .padding()
        }
        .background(AppBackground())
        .navigationTitle(gameKindTitle(game?.gameKind ?? "checkers"))
        .task { model.gameRoom.openGame(gameIdHex) }
    }

    private func iPlay(_ game: FoldedGame) -> Bool {
        game.players.contains {
            $0.caseInsensitiveCompare(model.myPubkeyHex ?? "") == .orderedSame
        }
    }

    /// One-tap reactions for anyone watching — they ride
    /// the game chat, so they land in the table talk like
    /// anything else said at the table.
    private var reactionRow: some View {
        HStack(spacing: 8) {
            ForEach(["👏", "😮", "😂", "🔥"], id: \.self) { emoji in
                Button {
                    Task { await model.gameRoom.sendGameChat(text: emoji) }
                } label: {
                    Text(emoji).font(.title3).frame(maxWidth: .infinity)
                }
                .buttonStyle(.glass)
            }
        }
    }

    private func resignRow(_ game: FoldedGame) -> some View {
        WrappingRow {
            if confirmResign {
                Button("Yes, resign", role: .destructive) {
                    confirmResign = false
                    Task { await model.gameRoom.resignGame(game: game) }
                }
                .buttonStyle(.glassProminent)
                Button("Keep playing") { confirmResign = false }
                    .buttonStyle(.glass)
            } else {
                Button("Resign", role: .destructive) { confirmResign = true }
                    .buttonStyle(.glass)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func chatSection(_ game: FoldedGame) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Talk at the table").font(.title3).bold()
            if model.gameRoom.gameChatLines.isEmpty {
                Text("Nothing yet — say good game.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            ForEach(model.gameRoom.gameChatLines, id: \.chat_id) { line in
                HStack(alignment: .top, spacing: 6) {
                    Text(line.member_pubkey.caseInsensitiveCompare(model.myPubkeyHex ?? "") == .orderedSame
                        ? "You"
                        : model.userName(forPubkeyHex: line.member_pubkey))
                        .font(.subheadline).bold()
                    Text(line.text).font(.subheadline)
                }
            }
            HStack(spacing: 8) {
                TextField("Message", text: $chatText)
                    .textFieldStyle(.roundedBorder)
                Button("Send") {
                    let sent = chatText
                    sending = true
                    Task {
                        if await model.gameRoom.sendGameChat(text: sent), chatText == sent { chatText = "" }
                        sending = false
                    }
                }
                .buttonStyle(.glassProminent)
                .disabled(sending || chatText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }

    private var lobbySection: some View {
        GameRoomVoiceLobbySection(model: model)
    }
}

/// The 8×8 board. My pieces sit at the bottom; a spectator
/// sees seat 0 at the bottom. Tapping builds the move's path
/// step by step — the legal paths for the position say which
/// squares may come next, and a complete path posts at once
/// (capture paths are maximal, so a complete path is never a
/// prefix of another legal move).
struct CheckersBoardView: View {
    @ObservedObject var model: AppModel
    let game: FoldedGame
    @State private var path: [Int] = []

    private var mySeat: Int {
        game.players.firstIndex {
            $0.caseInsensitiveCompare(model.myPubkeyHex ?? "") == .orderedSame
        } ?? -1
    }

    private var myTurn: Bool {
        !game.finished && mySeat >= 0 && game.seatToMove == mySeat
    }

    private var legal: [[Int]] {
        guard myTurn, let board = game.board else { return [] }
        return Checkers.legalMoves(board: board, seat: mySeat)
    }

    private var nextSquares: Set<Int> {
        if path.isEmpty { return Set(legal.map { $0[0] }) }
        return Set(
            legal
                .filter { $0.count > path.count && Array($0.prefix(path.count)) == path }
                .map { $0[path.count] }
        )
    }

    private func tap(_ sq: Int) {
        guard myTurn, sq >= 0 else { return }
        if !path.isEmpty && sq == path[0] {
            path = []
            return
        }
        let candidate = path + [sq]
        let completions = legal.filter {
            $0.count >= candidate.count && Array($0.prefix(candidate.count)) == candidate
        }
        if completions.isEmpty {
            if legal.contains(where: { $0[0] == sq }) { path = [sq] }
            return
        }
        path = candidate
        let isComplete = legal.contains(path)
            && !legal.contains { $0.count > path.count && Array($0.prefix(path.count)) == path }
        if isComplete {
            let move = path
            path = []
            Task { await model.gameRoom.makeGameMove(game: game, path: move) }
        }
    }

    var body: some View {
        VStack(spacing: 6) {
            if let board = game.board {
                VStack(spacing: 0) {
                    ForEach(0..<8, id: \.self) { displayRow in
                        HStack(spacing: 0) {
                            ForEach(0..<8, id: \.self) { displayCol in
                                cell(board: board, displayRow: displayRow, displayCol: displayCol)
                            }
                        }
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary, lineWidth: 2))
            }
            if myTurn {
                Text(path.isEmpty
                    ? "Your move — tap one of your pieces."
                    : "Keep tapping the squares your piece lands on.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .onChange(of: game.lastSeq) { _, _ in path = [] }
    }

    private func cell(board: [Int], displayRow: Int, displayCol: Int) -> some View {
        let flip = mySeat == 1
        let row = flip ? 7 - displayRow : displayRow
        let col = flip ? 7 - displayCol : displayCol
        let sq = Checkers.squareAt(row: row, col: col)
        let inPath = sq >= 0 && path.contains(sq)
        let isNext = sq >= 0 && nextSquares.contains(sq)
        let background: Color = inPath
            ? Color(red: 0.55, green: 0.76, blue: 0.29)
            : (sq >= 0
                ? Color(red: 0.71, green: 0.53, blue: 0.39)
                : Color(red: 0.94, green: 0.85, blue: 0.71))
        return ZStack {
            Rectangle().fill(background)
            if isNext && !inPath {
                Circle()
                    .fill(Color(red: 0.2, green: 0.41, blue: 0.12).opacity(0.55))
                    .frame(width: 10, height: 10)
            }
            if sq >= 0 && board[sq] != Checkers.empty {
                pieceView(board[sq])
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .onTapGesture { tap(sq) }
    }

    private func pieceView(_ piece: Int) -> some View {
        let seat = Checkers.seatOf(piece)
        let king = Checkers.isKing(piece)
        return ZStack {
            Circle()
                .fill(seat == 0
                    ? Color(red: 0.24, green: 0.15, blue: 0.14)
                    : Color(red: 1.0, green: 0.97, blue: 0.88))
                .overlay(
                    Circle().stroke(
                        seat == 0
                            ? Color(red: 0.11, green: 0.06, blue: 0.05)
                            : Color(red: 0.74, green: 0.67, blue: 0.64),
                        lineWidth: 2)
                )
                .padding(4)
            if king {
                Text("K")
                    .font(.headline).bold()
                    .foregroundStyle(seat == 0
                        ? Color(red: 1.0, green: 0.84, blue: 0.31)
                        : Color(red: 0.55, green: 0.43, blue: 0.39))
            }
        }
    }
}

import SwiftUI

/// The family cup bracket: rounds of pairings, each one
/// linked to its match game. Play a pairing right from
/// here — the match is an ordinary game, and the bracket
/// advances itself from the match's own finish.
struct TournamentBracketView: View {
    let model: AppModel
    let game: FoldedGame

    private func name(ofSeed seed: Int) -> String {
        guard game.players.indices.contains(seed) else { return "Someone" }
        return model.userName(forPubkeyHex: game.players[seed])
    }

    private var mySeed: Int? {
        guard let me = model.myPubkeyHex else { return nil }
        return game.players.firstIndex {
            $0.caseInsensitiveCompare(me) == .orderedSame
        }
    }

    var body: some View {
        if let kind = game.tournamentKind {
            let rounds = Tournament.linkAndAdvance(
                players: game.players, bracketKind: kind,
                createdAt: game.createdAt, games: model.gameRoom.games)
            VStack(alignment: .leading, spacing: 14) {
                Text("A \(gameKindTitle(kind)) cup, single elimination.")
                    .font(.subheadline).foregroundStyle(.secondary)
                if let champ = Tournament.champion(rounds: rounds) {
                    Label("\(name(ofSeed: champ)) takes the cup!",
                          systemImage: "trophy.fill")
                        .font(.headline)
                        .foregroundStyle(.orange)
                }
                ForEach(Array(rounds.indices), id: \.self) { r in
                    Text(roundTitle(round: r, total: rounds.count))
                        .font(.headline)
                    ForEach(Array(rounds[r].indices), id: \.self) { m in
                        matchRow(match: rounds[r][m], kind: kind)
                    }
                }
            }
        } else {
            Text("This cup's bracket did not survive the trip — the games themselves are all still on the table.")
                .font(.subheadline).foregroundStyle(.secondary)
        }
    }

    private func roundTitle(round: Int, total: Int) -> String {
        if round == total - 1 { return "The final" }
        if round == total - 2 { return "Semifinals" }
        return "Round \(round + 1)"
    }

    @ViewBuilder
    private func matchRow(match: BracketMatch, kind: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if match.isBye {
                HStack {
                    Text(name(ofSeed: match.seedA ?? match.seedB ?? -1))
                        .fontWeight(.semibold)
                    Spacer()
                    Text("a bye into the next round")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else if let a = match.seedA, let b = match.seedB {
                WordsRow {
                    WrappingRow {
                        Text(name(ofSeed: a))
                            .fontWeight(match.winnerSeed == a ? .bold : .regular)
                        Text("vs").foregroundStyle(.secondary)
                        Text(name(ofSeed: b))
                            .fontWeight(match.winnerSeed == b ? .bold : .regular)
                    }
                    if let w = match.winnerSeed {
                        Text("\(name(ofSeed: w)) won")
                            .font(.caption).fontWeight(.semibold)
                    } else if match.drew {
                        Text("drew")
                            .font(.caption).foregroundStyle(.secondary)
                    } else if match.matchGameIdHex != nil {
                        Text("playing now")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                if let idHex = match.matchGameIdHex, match.winnerSeed == nil, !match.drew {
                    NavigationLink(value: HouseDestination.gameMatch(idHex)) {
                        Label("Go to the match", systemImage: "arrow.right.circle")
                            .font(.subheadline)
                    }
                    .buttonStyle(.glass)
                }
                if match.winnerSeed == nil,
                   match.matchGameIdHex == nil || match.drew,
                   let me = mySeed, me == a || me == b {
                    let otherSeed = me == a ? b : a
                    Button {
                        Task { await setOutMatch(kind: kind, opponentSeed: otherSeed) }
                    } label: {
                        Label(match.drew ? "Set out the rematch" : "Play this match",
                              systemImage: "play.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.glass)
                }
            } else {
                Text("Waiting on the round before this one.")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16))
    }

    /// Set out the pairing's match as an ordinary game of
    /// the bracket kind against the other seed.
    private func setOutMatch(kind: String, opponentSeed: Int) async {
        guard game.players.indices.contains(opponentSeed),
              let user = model.users.first(where: {
                  $0.pubkey.caseInsensitiveCompare(game.players[opponentSeed]) == .orderedSame
              }) else { return }
        switch kind {
        case "chess": await model.gameRoom.setOutChess(opponent: user)
        case "connectfour": await model.gameRoom.setOutConnectFour(opponent: user)
        case "dominoes": await model.gameRoom.setOutDominoes(opponent: user)
        case "backgammon": await model.gameRoom.setOutBackgammon(opponent: user)
        case "battleship": await model.gameRoom.setOutBattleship(opponent: user)
        case "crazyeights": await model.gameRoom.setOutCrazyEights(opponent: user)
        default: await model.gameRoom.setOutCheckers(opponent: user)
        }
    }
}

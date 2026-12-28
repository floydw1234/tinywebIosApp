import SwiftUI

/// Yahtzee at the table: every player's scorecard, the
/// current turn's dice with hold toggles, and roll and
/// score actions gated by turn. The dice values posted
/// in a roll are generated here; the fold recomputes
/// every score from the chain, so all phones agree.
struct YahtzeeBoardView: View {
    let model: AppModel
    let game: FoldedGame

    @State private var holds: Set<Int> = []

    private static let dieFaces = ["⚀", "⚁", "⚂", "⚃", "⚄", "⚅"]

    private var mySeat: Int? {
        guard let me = model.myPubkeyHex else { return nil }
        return game.players.firstIndex {
            $0.caseInsensitiveCompare(me) == .orderedSame
        }
    }

    private func name(ofSeat seat: Int) -> String {
        guard game.players.indices.contains(seat) else { return "Someone" }
        return model.userName(forPubkeyHex: game.players[seat])
    }

    var body: some View {
        if let y = game.yahtzee {
            VStack(alignment: .leading, spacing: 14) {
                if y.status == .finished {
                    overLine(y)
                } else if y.status == .resigned {
                    Label("This game was resigned.", systemImage: "flag")
                        .font(.headline)
                } else {
                    turnSection(y)
                }
                scorecards(y)
            }
            .onChange(of: game.lastSeq) { _, _ in
                // A new roll (or a score ending the turn)
                // clears the hold selection.
                if y.rollsUsed == 0 { holds = [] }
            }
        } else {
            Text("This game did not fold — the scorecards are lost, but the company is still good.")
                .font(.subheadline).foregroundStyle(.secondary)
        }
    }

    private func overLine(_ y: YahtzeeState) -> some View {
        Group {
            if y.winnerSeats.count == 1, let winner = y.winnerSeats.first {
                Label("\(name(ofSeat: winner)) wins!",
                      systemImage: "trophy.fill")
                    .font(.headline).foregroundStyle(.orange)
            } else if !y.winnerSeats.isEmpty {
                Label("A tie at the top — the glory is shared.",
                      systemImage: "equal.circle")
                    .font(.headline)
            }
        }
    }

    @ViewBuilder
    private func turnSection(_ y: YahtzeeState) -> some View {
        let myTurn = mySeat != nil && mySeat == y.currentSeat
        VStack(alignment: .leading, spacing: 12) {
            if let seat = y.currentSeat {
                Text(myTurn
                     ? "Your turn — \(y.rollsUsed) of \(Yahtzee.rollsPerTurn) rolls used"
                     : "\(name(ofSeat: seat)) is rolling — \(y.rollsUsed) of \(Yahtzee.rollsPerTurn) rolls used")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let dice = y.currentDice {
                HStack(spacing: 10) {
                    ForEach(Array(dice.indices), id: \.self) { i in
                        Button {
                            if holds.contains(i) { holds.remove(i) } else { holds.insert(i) }
                        } label: {
                            VStack(spacing: 2) {
                                Text(Self.dieFaces[dice[i] - 1])
                                    .font(.system(size: 44))
                                Text(holds.contains(i) ? "Held" : " ")
                                    .font(.caption2).fontWeight(.bold)
                                    .dynamicTypeSize(...LargeText.insideFixedShape)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                            .background(
                                holds.contains(i)
                                    ? Color.orange.opacity(0.35)
                                    : Color.secondary.opacity(0.12),
                                in: RoundedRectangle(cornerRadius: 10))
                        }
                        .buttonStyle(.plain)
                        .disabled(!myTurn || y.rollsUsed == 0
                                  || y.rollsUsed >= Yahtzee.rollsPerTurn)
                    }
                }
                if myTurn && y.rollsUsed > 0 && y.rollsUsed < Yahtzee.rollsPerTurn {
                    Text("Tap dice to hold them, then roll again.")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            } else if myTurn {
                Text("Roll the dice to start your turn.")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            Button {
                roll(y)
            } label: {
                Label(y.rollsUsed == 0 ? "Roll dice" : "Roll again",
                      systemImage: "dice")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.glassProminent)
            .disabled(!myTurn || y.rollsUsed >= Yahtzee.rollsPerTurn)
            if myTurn, y.rollsUsed > 0, let dice = y.currentDice,
               let seat = mySeat {
                scoreChoices(y, dice: dice, seat: seat)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16))
    }

    private func scoreChoices(
        _ y: YahtzeeState, dice: [Int], seat: Int
    ) -> some View {
        let card = y.scorecards[seat]
        return VStack(alignment: .leading, spacing: 6) {
            Text("Score this roll").font(.subheadline).fontWeight(.semibold)
            ForEach(0..<Yahtzee.categoriesPerPlayer, id: \.self) { category in
                let used = card[category] != nil
                let jokerBlocked = !used && Yahtzee.violatesJokerRule(
                    dice: dice, category: category, card: card)
                Button {
                    Task { await model.gameRoom.scoreYahtzee(game: game, category: category) }
                } label: {
                    HStack {
                        Text(Yahtzee.categoryNames[category])
                        Spacer()
                        if used {
                            Text("\(card[category] ?? 0)")
                                .foregroundStyle(.secondary)
                        } else if jokerBlocked {
                            Text("Joker: score the matching upper box")
                                .font(.caption2).foregroundStyle(.secondary)
                        } else {
                            Text("\(Yahtzee.scoreCategory(dice: dice, category: category, card: card))")
                                .fontWeight(.semibold)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.glass)
                .disabled(used || jokerBlocked)
            }
        }
    }

    private func roll(_ y: YahtzeeState) {
        let dice: [Int]
        let holdMask: Int
        if y.rollsUsed == 0 || y.currentDice == nil {
            dice = (0..<Yahtzee.diceCount).map { _ in Int.random(in: 1...6) }
            holdMask = 0
        } else if let current = y.currentDice {
            var mask = 0
            dice = current.enumerated().map { i, value in
                if holds.contains(i) {
                    mask |= (1 << i)
                    return value
                }
                return Int.random(in: 1...6)
            }
            holdMask = mask
        } else {
            return
        }
        holds = []
        Task { await model.gameRoom.rollYahtzee(game: game, dice: dice, holdMask: holdMask) }
    }

    private func scorecards(_ y: YahtzeeState) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Scorecards").font(.headline)
            ForEach(Array(game.players.indices), id: \.self) { seat in
                scorecard(y, seat: seat)
            }
        }
    }

    private func scorecard(_ y: YahtzeeState, seat: Int) -> some View {
        let card = y.scorecards[seat]
        let totals = y.totals[seat]
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(name(ofSeat: seat)).fontWeight(.semibold)
                if seat == mySeat {
                    Text("(you)").foregroundStyle(.secondary)
                }
                if seat == y.currentSeat && y.status == .playing {
                    Text("rolling…").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Text("\(totals.grand)").fontWeight(.bold)
            }
            ForEach(0..<Yahtzee.categoriesPerPlayer, id: \.self) { category in
                HStack {
                    Text(Yahtzee.categoryNames[category])
                        .font(.subheadline)
                        .foregroundStyle(category == 6 ? .primary : .primary)
                    Spacer()
                    Text(card[category].map { "\($0)" } ?? "—")
                        .font(.subheadline)
                        .foregroundStyle(card[category] == nil ? .secondary : .primary)
                }
                if category == 5 {
                    HStack {
                        Text("Upper bonus").font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Text(totals.upperBonus > 0 ? "\(totals.upperBonus)" : "—")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            if totals.bonusChips > 0 {
                HStack {
                    Text("Yahtzee bonus chips").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Text("\(totals.bonusChips) × \(Yahtzee.bonusChipPoints)")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            HStack {
                Text("Total").font(.subheadline).fontWeight(.semibold)
                Spacer()
                Text("\(totals.grand)").fontWeight(.semibold)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16))
    }
}

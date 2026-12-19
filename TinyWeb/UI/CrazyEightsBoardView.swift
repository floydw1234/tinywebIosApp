import SwiftUI

/// The Crazy Eights table: commit a shuffle salt, watch
/// the deck get dealt from both salts, then play your
/// hand. Only your own cards are shown — the other hand
/// is a count, like sitting across a real table.
struct CrazyEightsBoardView: View {
    let model: AppModel
    let game: FoldedGame

    @State private var pendingEight: Int? = nil

    private static let rankNames = ["A", "2", "3", "4", "5", "6", "7", "8", "9", "10", "J", "Q", "K"]
    private static let suitSymbols = ["♠", "♥", "♦", "♣"]
    private static let suitNames = ["spades", "hearts", "diamonds", "clubs"]

    private var ce: CrazyEightsState? { game.crazyEights }

    private var mySeat: Int? {
        guard let me = model.myPubkeyHex else { return nil }
        return game.players.firstIndex {
            $0.caseInsensitiveCompare(me) == .orderedSame
        }
    }

    var body: some View {
        if let ce {
            VStack(alignment: .leading, spacing: 12) {
                if let cheat = ce.cheatSeat {
                    cheatBanner(cheat: cheat)
                } else if !ce.dealt {
                    commitSection(ce: ce)
                } else {
                    tableSection(ce: ce)
                }
            }
        }
    }

    // MARK: - Commit / reveal phase

    @ViewBuilder
    private func commitSection(ce: CrazyEightsState) -> some View {
        if let seat = mySeat, ce.commits[seat] == nil {
            Text("Nobody deals this deck. You and your opponent each lock in a secret salt, then the deck is shuffled from both together — neither of you picked it, and neither of you can change yours after seeing theirs.")
                .font(.subheadline).foregroundStyle(.secondary)
            Button {
                Task { await model.gameRoom.commitCrazyEights(game: game) }
            } label: {
                Label("Lock in my salt", systemImage: "lock.fill")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.glass)
        } else if ce.commits.contains(nil) {
            Label("Waiting for them to lock in their salt…", systemImage: "hourglass")
                .font(.subheadline).foregroundStyle(.secondary)
        } else if let seat = mySeat, ce.salts[seat] == nil,
                  model.gameRoom.crazySalt(gameIdHex: game.gameIdHex) == nil {
            Text("This phone committed a salt but no longer has it — the deck can never be dealt. Resigning is the clean exit.")
                .font(.subheadline).foregroundStyle(.secondary)
        } else {
            Label("Both salts are in — dealing the deck…", systemImage: "rectangle.stack")
                .font(.subheadline).foregroundStyle(.secondary)
        }
        if ce.commits[0] != nil || ce.commits[1] != nil {
            HStack(spacing: 16) {
                commitBadge(seat: 0, ce: ce)
                commitBadge(seat: 1, ce: ce)
            }
        }
    }

    private func commitBadge(seat: Int, ce: CrazyEightsState) -> some View {
        let name = seat == mySeat ? "You" : "Them"
        let done = ce.commits[seat] != nil
        return Label("\(name): \(done ? "locked in" : "waiting")",
                     systemImage: done ? "lock.fill" : "lock.open")
            .font(.caption)
            .foregroundStyle(done ? .primary : .secondary)
    }

    // MARK: - The table

    @ViewBuilder
    private func tableSection(ce: CrazyEightsState) -> some View {
        let seat = mySeat ?? 0
        let other = 1 - seat
        HStack(alignment: .top, spacing: 16) {
            VStack(spacing: 4) {
                Text("Discard").font(.caption).foregroundStyle(.secondary)
                if let top = ce.topCard {
                    cardView(card: top, large: true)
                }
                if let top = ce.topCard, ce.currentSuit != CrazyEights.suit(of: top) {
                    Text("Suit is \(Self.suitSymbols[ce.currentSuit])")
                        .font(.caption).fontWeight(.semibold)
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                Label("They hold \(ce.hands[other].count) cards", systemImage: "person.fill")
                    .font(.subheadline)
                Label("Stock: \(ce.stock.count)", systemImage: "rectangle.stack.fill")
                    .font(.subheadline).foregroundStyle(.secondary)
                Text(statusText(ce: ce, seat: seat))
                    .font(.subheadline).foregroundStyle(.secondary)
            }
        }

        if let eight = pendingEight {
            VStack(alignment: .leading, spacing: 6) {
                Text("An 8 is wild — name the new suit:")
                    .font(.subheadline).fontWeight(.semibold)
                HStack(spacing: 8) {
                    ForEach(0..<4, id: \.self) { suit in
                        Button {
                            pendingEight = nil
                            Task {
                                await model.gameRoom.playCrazyCard(
                                    game: game, card: eight, declaredSuit: suit)
                            }
                        } label: {
                            Text(Self.suitSymbols[suit]).font(.title3)
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.glass)
                        .accessibilityLabel(Self.suitNames[suit])
                    }
                }
            }
        }

        Text("Your hand").font(.headline)
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(Array(ce.hands[seat].enumerated()), id: \.offset) { _, card in
                    let playable = ce.turnSeat == seat
                        && ce.playableCards(seat: seat).contains(card)
                    Button {
                        if CrazyEights.isEight(card) {
                            pendingEight = card
                        } else {
                            Task {
                                await model.gameRoom.playCrazyCard(
                                    game: game, card: card, declaredSuit: nil)
                            }
                        }
                    } label: {
                        cardView(card: card, large: false)
                            .opacity(playable || ce.turnSeat != seat ? 1 : 0.45)
                    }
                    .disabled(!playable)
                }
            }
        }

        if ce.turnSeat == seat, ce.playableCards(seat: seat).isEmpty {
            if !ce.stock.isEmpty {
                Button {
                    Task { await model.gameRoom.drawCrazyCard(game: game) }
                } label: {
                    Label("Draw a card", systemImage: "plus.rectangle.on.rectangle")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glass)
            } else {
                Button {
                    Task { await model.gameRoom.passCrazy(game: game) }
                } label: {
                    Label("No play — pass", systemImage: "forward.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glass)
            }
        }
    }

    private func statusText(ce: CrazyEightsState, seat: Int) -> String {
        if game.finished { return "Game over." }
        if ce.turnSeat == seat {
            return ce.playableCards(seat: seat).isEmpty
                ? "Nothing you can play."
                : "Your play — tap a lit card."
        }
        return "Waiting for their play."
    }

    private func cheatBanner(cheat: Int) -> some View {
        Text(cheat == mySeat
             ? "Your revealed salt did not match your lock-in — the win goes to them."
             : "Their revealed salt did not match their lock-in — the win is yours.")
            .font(.subheadline)
            .foregroundStyle(.red)
    }

    // MARK: - Cards

    private func cardView(card: Int, large: Bool) -> some View {
        let suit = CrazyEights.suit(of: card)
        let red = suit == 1 || suit == 2
        return VStack(spacing: 0) {
            Text(Self.rankNames[CrazyEights.rank(of: card)])
                .font(large ? .title3 : .body).fontWeight(.bold)
            Text(Self.suitSymbols[suit])
                .font(large ? .title2 : .title3)
        }
        .foregroundStyle(red ? .red : .primary)
        .frame(width: large ? 64 : 46, height: large ? 88 : 64)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color(.secondarySystemBackground))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(Color(.separator), lineWidth: 1)
        )
    }
}

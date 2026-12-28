import SwiftUI

/// The backgammon board, from your side of the table: your
/// home board is the bottom-right quadrant, and the board
/// turns around for the other seat. Tap one of your
/// checkers (or the bar), then tap a lit point. The dice
/// left to play sit under the board; when none of them can
/// move, End turn appears on its own.
struct BackgammonBoardView: View {
    @ObservedObject var model: AppModel
    let game: FoldedGame
    @State private var selectedFrom: Int? = nil

    private var mySeat: Int {
        game.players.firstIndex {
            $0.caseInsensitiveCompare(model.myPubkeyHex ?? "") == .orderedSame
        } ?? -1
    }

    private var state: BackgammonState? { game.backgammon }

    private var legal: [Backgammon.Move] {
        state.map { Backgammon.legalMoves(state: $0) } ?? []
    }

    private var myTurn: Bool {
        guard let s = state else { return false }
        return !game.finished && mySeat >= 0 && game.seatToMove == mySeat
            && Backgammon.winner(state: s) == nil
    }

    private var topRow: [Int] {
        mySeat == 1 ? [Int](0...11) : [Int](12...23)
    }

    private var bottomRow: [Int] {
        mySeat == 1 ? [Int]((12...23).reversed()) : [Int]((0...11).reversed())
    }

    var body: some View {
        VStack(spacing: 8) {
            if let s = state {
                HStack {
                    Text("Bar: ● \(s.bar[0]) · ○ \(s.bar[1])")
                    Spacer()
                    Text("Off: ● \(s.off[0]) · ○ \(s.off[1])")
                }
                .font(.caption).foregroundStyle(.secondary)
                VStack(spacing: 3) {
                    HStack(spacing: 3) {
                        ForEach(topRow, id: \.self) { point in
                            pointView(point, top: true)
                        }
                    }
                    HStack(spacing: 3) {
                        ForEach(bottomRow, id: \.self) { point in
                            pointView(point, top: false)
                        }
                    }
                }
                HStack(spacing: 6) {
                    ForEach(Array(s.remaining.enumerated()), id: \.offset) { _, die in
                        Text("\(die)")
                            .font(.headline)
                            .dynamicTypeSize(...LargeText.insideFixedShape)
                            .frame(width: 30, height: 30)
                            .background(Color.white)
                            .foregroundStyle(Color.black)
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                            .overlay(
                                RoundedRectangle(cornerRadius: 6)
                                    .stroke(Color.black.opacity(0.3), lineWidth: 1)
                            )
                    }
                    Spacer()
                    if myTurn {
                        turnControls(s: s)
                    }
                }
            }
        }
        .onChange(of: game.lastSeq) { _, _ in selectedFrom = nil }
    }

    @ViewBuilder
    private func turnControls(s: BackgammonState) -> some View {
        if legal.contains(where: { $0.from == Backgammon.barFrom }) {
            Button(selectedFrom == Backgammon.barFrom ? "Entering…" : "Enter from the bar") {
                selectedFrom = selectedFrom == Backgammon.barFrom ? nil : Backgammon.barFrom
            }
            .buttonStyle(.glass)
        }
        if let from = selectedFrom,
           legal.contains(where: { $0.from == from && $0.to == Backgammon.offTo }) {
            Button("Bear off") {
                post(Backgammon.Move(from: from, to: Backgammon.offTo))
            }
            .buttonStyle(.glassProminent)
        }
        if !Backgammon.canMove(state: s) {
            Button("End turn") {
                selectedFrom = nil
                Task { await model.gameRoom.endBackgammonTurn(game: game) }
            }
            .buttonStyle(.glassProminent)
        } else if selectedFrom == nil {
            Text("Tap one of your checkers.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func pointView(_ point: Int, top: Bool) -> some View {
        let s = state!
        let v = s.points[point]
        let seat = v > 0 ? 0 : 1
        let n = abs(v)
        let isFrom = selectedFrom == point
        let isTarget = selectedFrom != nil
            && legal.contains { $0.from == selectedFrom && $0.to == point }
        return VStack(spacing: 1) {
            if !top && n > 5 {
                countBadge(n - 5)
            }
            if !top {
                Spacer(minLength: 0)
            }
            ForEach(0..<min(n, 5), id: \.self) { _ in
                checker(seat: seat)
            }
            if top && n > 5 {
                countBadge(n - 5)
            }
            if top {
                Spacer(minLength: 0)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: 118)
        .background(
            RoundedRectangle(cornerRadius: 4)
                .fill(point % 2 == 0
                    ? Color(red: 0.94, green: 0.89, blue: 0.81)
                    : Color(red: 0.62, green: 0.55, blue: 0.47))
                .opacity(isFrom ? 0.55 : 1)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 4)
                .stroke(isTarget ? Color.green : Color.clear, lineWidth: 2)
        )
        .onTapGesture { tap(point) }
    }

    private func countBadge(_ extra: Int) -> some View {
        Text("+\(extra)")
            .font(.caption2).fontWeight(.bold)
            .dynamicTypeSize(...DynamicTypeSize.large)
            .foregroundStyle(Color.black)
            .padding(.horizontal, 3)
            .background(Color.white.opacity(0.85))
            .clipShape(Capsule())
    }

    private func checker(seat: Int) -> some View {
        Circle()
            .fill(seat == 0
                ? Color(red: 0.16, green: 0.11, blue: 0.09)
                : Color(red: 0.99, green: 0.97, blue: 0.92))
            .frame(width: 20, height: 20)
            .overlay(
                Circle().stroke(Color.black.opacity(0.35), lineWidth: 1)
            )
    }

    private func tap(_ point: Int) {
        guard myTurn, let s = state else { return }
        if let from = selectedFrom,
           legal.contains(where: { $0.from == from && $0.to == point }) {
            post(Backgammon.Move(from: from, to: point))
            return
        }
        if Backgammon.count(s, point: point, seat: mySeat) > 0 {
            selectedFrom = selectedFrom == point ? nil : point
        }
    }

    private func post(_ move: Backgammon.Move) {
        selectedFrom = nil
        Task { await model.gameRoom.makeBackgammonMove(game: game, move: move) }
    }
}

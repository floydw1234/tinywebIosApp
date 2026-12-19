import SwiftUI

/// The Connect Four grid: the classic blue frame, red for
/// seat 0 and yellow for seat 1. Both players see the same
/// board — it stands between them like the real thing, so it
/// never flips. Tap a column to drop.
struct ConnectFourBoardView: View {
    @ObservedObject var model: AppModel
    let game: FoldedGame

    private var mySeat: Int {
        game.players.firstIndex {
            $0.caseInsensitiveCompare(model.myPubkeyHex ?? "") == .orderedSame
        } ?? -1
    }

    private var myTurn: Bool {
        !game.finished && mySeat >= 0 && game.seatToMove == mySeat
    }

    var body: some View {
        VStack(spacing: 6) {
            if let board = game.board {
                VStack(spacing: 4) {
                    ForEach(0..<ConnectFour.rows, id: \.self) { displayRow in
                        HStack(spacing: 4) {
                            ForEach(0..<ConnectFour.cols, id: \.self) { col in
                                cell(board: board, row: ConnectFour.rows - 1 - displayRow, col: col)
                            }
                        }
                    }
                }
                .padding(6)
                .background(Color(red: 0.15, green: 0.34, blue: 0.66))
                .clipShape(RoundedRectangle(cornerRadius: 10))
            }
            if myTurn {
                Text("Your move — tap a column to drop.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func cell(board: [Int], row: Int, col: Int) -> some View {
        let piece = board[row * ConnectFour.cols + col]
        return ZStack {
            Circle().fill(Color.white.opacity(0.92))
            if piece != ConnectFour.empty {
                Circle()
                    .fill(ConnectFour.seatOf(piece) == 0
                        ? Color(red: 0.85, green: 0.2, blue: 0.2)
                        : Color(red: 0.98, green: 0.8, blue: 0.15))
                    .padding(3)
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .onTapGesture {
            guard myTurn, ConnectFour.legalColumns(board: board).contains(col) else { return }
            Task { await model.gameRoom.makeConnectFourMove(game: game, column: col) }
        }
    }
}

import SwiftUI

/// The chess glyph for a piece code: outline glyphs for
/// White, filled glyphs for Black. (The filled pawn glyph
/// has an emoji presentation that ignores the text color,
/// so tinting one glyph set for both sides left White's
/// pawns black.)
func chessGlyph(_ piece: Int) -> String {
    let white = Chess.seatOf(piece) == 0
    switch Chess.kindOf(piece) {
    case Chess.pawn: return white ? "♙" : "♟"
    case Chess.knight: return white ? "♘" : "♞"
    case Chess.bishop: return white ? "♗" : "♝"
    case Chess.rook: return white ? "♖" : "♜"
    case Chess.queen: return white ? "♕" : "♛"
    case Chess.king: return white ? "♔" : "♚"
    default: return ""
    }
}

/// The 8×8 chess board. My pieces sit at the bottom; a
/// spectator sees White at the bottom. Tap a piece and its
/// legal targets light up; tap a target to move. Promotion
/// asks which piece, inline. Castling is the king's
/// two-square tap — it is simply one of his legal moves.
struct ChessBoardView: View {
    @ObservedObject var model: AppModel
    let game: FoldedGame
    @State private var selected: Int? = nil
    @State private var pendingPromo: Chess.Move? = nil

    private var mySeat: Int {
        game.players.firstIndex {
            $0.caseInsensitiveCompare(model.myPubkeyHex ?? "") == .orderedSame
        } ?? -1
    }

    private var myTurn: Bool {
        guard let state = game.chess else { return false }
        return !game.finished && mySeat >= 0 && state.seatToMove == mySeat
    }

    private var targets: [Chess.Move] {
        guard let state = game.chess, let selected, myTurn else { return [] }
        return Chess.legalMoves(state: state, from: selected)
    }

    private func tap(_ sq: Int) {
        guard let state = game.chess, myTurn else { return }
        if sq == selected {
            selected = nil
            pendingPromo = nil
            return
        }
        if selected != nil {
            let hits = targets.filter { $0.to == sq }
            if hits.count == 1 {
                post(hits[0])
                return
            }
            if hits.count > 1 {
                // Promotion: same from/to, four pieces to pick.
                pendingPromo = hits[0]
                return
            }
        }
        if Chess.seatOf(state.board[sq]) == mySeat {
            selected = sq
            pendingPromo = nil
        }
    }

    private func post(_ move: Chess.Move) {
        selected = nil
        pendingPromo = nil
        Task { await model.gameRoom.makeChessMove(game: game, move: move) }
    }

    var body: some View {
        VStack(spacing: 6) {
            if let state = game.chess {
                VStack(spacing: 0) {
                    ForEach(0..<8, id: \.self) { displayRow in
                        HStack(spacing: 0) {
                            ForEach(0..<8, id: \.self) { displayCol in
                                cell(state: state, displayRow: displayRow, displayCol: displayCol)
                            }
                        }
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary, lineWidth: 2))
            }
            if let pending = pendingPromo {
                WrappingRow(spacing: 10) {
                    Text("Promote to:").font(.subheadline).bold()
                    ForEach([Chess.queen, Chess.rook, Chess.bishop, Chess.knight], id: \.self) { kind in
                        Button {
                            post(Chess.Move(from: pending.from, to: pending.to, promo: kind))
                        } label: {
                            Text(chessGlyph(Chess.makePiece(seat: mySeat, kind: kind)))
                                .font(.title)
                                .foregroundStyle(mySeat == 0 ? Color.white : Color.black)
                                .shadow(color: mySeat == 0 ? .black : .white, radius: 1)
                        }
                        .buttonStyle(.glass)
                    }
                    Button("Cancel") { pendingPromo = nil }
                        .buttonStyle(.glass)
                }
            } else if myTurn {
                Text(selected == nil
                    ? "Your move — tap one of your pieces."
                    : "Tap a lit square to move.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .onChange(of: game.lastSeq) { _, _ in
            selected = nil
            pendingPromo = nil
        }
    }

    private func cell(state: ChessState, displayRow: Int, displayCol: Int) -> some View {
        let flip = mySeat == 1
        let row = flip ? displayRow : 7 - displayRow
        let col = flip ? 7 - displayCol : displayCol
        let sq = Chess.squareAt(file: col, rank: row)
        let piece = state.board[sq]
        let isSelected = selected == sq
        let targetMoves = targets.filter { $0.to == sq }
        let isTarget = !targetMoves.isEmpty
        let isCapture = isTarget && piece != Chess.empty
        let dark = (col + row) % 2 == 0
        let background: Color = isSelected
            ? Color(red: 0.55, green: 0.76, blue: 0.29)
            : (dark
                ? Color(red: 0.62, green: 0.55, blue: 0.45)
                : Color(red: 0.94, green: 0.89, blue: 0.78))
        return ZStack {
            Rectangle().fill(background)
            if isTarget && !isCapture {
                Circle()
                    .fill(Color(red: 0.2, green: 0.41, blue: 0.12).opacity(0.55))
                    .frame(width: 12, height: 12)
            }
            if piece != Chess.empty {
                Text(chessGlyph(piece))
                    .font(.system(size: 30))
                    .foregroundStyle(Chess.seatOf(piece) == 0 ? Color.white : Color.black)
                    .shadow(
                        color: Chess.seatOf(piece) == 0 ? .black : .white,
                        radius: 1, x: 0.5, y: 0.5
                    )
            }
            if isCapture {
                RoundedRectangle(cornerRadius: 4)
                    .stroke(Color(red: 0.75, green: 0.25, blue: 0.2), lineWidth: 3)
                    .padding(2)
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .onTapGesture { tap(sq) }
    }
}

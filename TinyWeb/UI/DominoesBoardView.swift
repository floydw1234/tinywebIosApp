import SwiftUI

/// The dominoes table: the chain across the middle, the
/// other player's tiles face down, and your hand below.
/// Tap one of your tiles, then tap the end it should land
/// on. When nothing matches, the draw and pass buttons
/// appear on their own.
struct DominoesBoardView: View {
    @ObservedObject var model: AppModel
    let game: FoldedGame
    @State private var selectedTile: Int? = nil

    private var mySeat: Int {
        game.players.firstIndex {
            $0.caseInsensitiveCompare(model.myPubkeyHex ?? "") == .orderedSame
        } ?? -1
    }

    private var myTurn: Bool {
        !game.finished && mySeat >= 0 && game.seatToMove == mySeat
    }

    var body: some View {
        VStack(spacing: 10) {
            if let d = game.domino {
                // Opponent: face-down tiles and a count.
                let otherSeat = mySeat == 0 ? 1 : 0
                if game.players.count == 2, d.hands.indices.contains(otherSeat) {
                    HStack(spacing: 3) {
                        ForEach(Array(d.hands[otherSeat].enumerated()), id: \.offset) { _ in
                            RoundedRectangle(cornerRadius: 3)
                                .fill(Color.secondary.opacity(0.5))
                                .frame(width: 12, height: 20)
                        }
                        Text(" \(d.hands[otherSeat].count) tiles")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                // The chain.
                if d.chain.isEmpty {
                    Text("No tiles down yet.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 4) {
                            ForEach(Array(d.chain.enumerated()), id: \.offset) { _, pair in
                                tileFace(pair[0], pair[1], small: true)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
                HStack {
                    Text("Boneyard: \(d.boneyard.count)")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    if let left = d.leftOpen, let right = d.rightOpen {
                        Text("Ends: \(left) · \(right)")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                // My hand and actions.
                if mySeat >= 0, d.hands.indices.contains(mySeat) {
                    let hand = d.hands[mySeat]
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(hand, id: \.self) { tile in
                                let f = Dominoes.faces(tile)
                                tileFace(f.0, f.1, small: false)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 6)
                                            .stroke(
                                                selectedTile == tile
                                                    ? Color.accentColor : Color.clear,
                                                lineWidth: 2
                                            )
                                    )
                                    .onTapGesture {
                                        if myTurn {
                                            selectedTile = selectedTile == tile ? nil : tile
                                        }
                                    }
                            }
                        }
                        .padding(.vertical, 2)
                    }
                    if myTurn {
                        controls(d: d)
                    }
                }
            }
        }
        .onChange(of: game.lastSeq) { _, _ in selectedTile = nil }
    }

    @ViewBuilder
    private func controls(d: DominoState) -> some View {
        let playable = d.playableTiles(seat: mySeat)
        if let tile = selectedTile, playable.contains(tile) {
            WrappingRow {
                if d.chain.isEmpty {
                    Button("Lead with it") {
                        play(Dominoes.Move(action: tile, end: 0))
                    }
                    .buttonStyle(.glassProminent)
                } else {
                    if d.canPlay(seat: mySeat, tile: tile, end: 0) {
                        Button("Play left") {
                            play(Dominoes.Move(action: tile, end: 0))
                        }
                        .buttonStyle(.glassProminent)
                    }
                    if d.canPlay(seat: mySeat, tile: tile, end: 1) {
                        Button("Play right") {
                            play(Dominoes.Move(action: tile, end: 1))
                        }
                        .buttonStyle(.glassProminent)
                    }
                }
                Button("Put it back") { selectedTile = nil }
                    .buttonStyle(.glass)
            }
        } else if playable.isEmpty {
            HStack(spacing: 8) {
                if !d.boneyard.isEmpty {
                    Button("Draw a tile") {
                        play(Dominoes.Move(action: Dominoes.drawAction))
                    }
                    .buttonStyle(.glassProminent)
                } else {
                    Button("Pass") {
                        play(Dominoes.Move(action: Dominoes.passAction))
                    }
                    .buttonStyle(.glassProminent)
                }
            }
        } else {
            Text("Your move — tap one of your tiles.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func play(_ move: Dominoes.Move) {
        selectedTile = nil
        Task { await model.gameRoom.makeDominoMove(game: game, move: move) }
    }

    private func tileFace(_ a: Int, _ b: Int, small: Bool) -> some View {
        HStack(spacing: 0) {
            Text("\(a)").frame(maxWidth: .infinity)
            Rectangle().fill(Color.secondary.opacity(0.4)).frame(width: 1)
            Text("\(b)").frame(maxWidth: .infinity)
        }
        .font(small ? .caption : .body)
        .fontWeight(.semibold)
        .dynamicTypeSize(...LargeText.insideFixedShape)
        .frame(width: small ? 40 : 52, height: small ? 26 : 36)
        .background(Color.white)
        .foregroundStyle(Color.black)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(Color.black.opacity(0.25), lineWidth: 1)
        )
    }
}

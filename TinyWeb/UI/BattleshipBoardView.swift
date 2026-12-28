import SwiftUI

/// Battleship: commit a fleet, trade shots, reveal at the
/// end. The fleet itself never leaves this phone until the
/// reveal — the board works from the local copy, and the
/// phone answers incoming shots truthfully on its own
/// during the game poll.
struct BattleshipBoardView: View {
    @ObservedObject var model: AppModel
    let game: FoldedGame
    @State private var draftSalt: Data? = nil

    private var mySeat: Int {
        game.players.firstIndex {
            $0.caseInsensitiveCompare(model.myPubkeyHex ?? "") == .orderedSame
        } ?? -1
    }

    private var draftFleet: [Battleship.Ship]? {
        draftSalt.map { Battleship.fleetFromSeed($0) }
    }

    var body: some View {
        VStack(spacing: 10) {
            if let bs = game.battleship {
                if mySeat >= 0 && bs.commits[mySeat] == nil {
                    placement(bs)
                } else if !bs.bothCommitted {
                    Text("Waiting for both captains to commit their fleets…")
                        .font(.callout).foregroundStyle(.secondary)
                    if let local = model.gameRoom.battleshipLocalFleet(gameIdHex: game.gameIdHex) {
                        oceanGrid(fleet: local.fleet, incoming: [])
                    }
                } else {
                    battle(bs)
                }
                if let cheat = bs.cheatSeat {
                    Text(cheat == mySeat
                        ? "Your reveal did not check out — the win goes to them."
                        : "Their reveal did not check out — the win is yours.")
                        .font(.caption).foregroundStyle(.red)
                }
            }
        }
        .onAppear {
            if draftSalt == nil {
                draftSalt = Data((0..<32).map { _ in UInt8.random(in: UInt8.min...UInt8.max) })
            }
        }
    }

    // MARK: - Placement

    private func placement(_ bs: BattleshipState) -> some View {
        VStack(spacing: 10) {
            if let fleet = draftFleet {
                oceanGrid(fleet: fleet, incoming: [])
                Text("Carrier 5 · Battleship 4 · Cruiser 3 · Submarine 3 · Destroyer 2")
                    .font(.caption).foregroundStyle(.secondary)
                WrappingRow {
                    Button("Shuffle") {
                        draftSalt = Data((0..<32).map { _ in UInt8.random(in: UInt8.min...UInt8.max) })
                    }
                    .buttonStyle(.glass)
                    Button("Commit this fleet") {
                        if let salt = draftSalt {
                            Task {
                                await model.gameRoom.commitBattleship(game: game, salt: salt, fleet: fleet)
                            }
                        }
                    }
                    .buttonStyle(.glassProminent)
                }
                Text("Your fleet stays on this phone, sealed by a hash, until the game ends.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if bs.commits.indices.contains(1 - mySeat), bs.commits[1 - mySeat] != nil {
                Text("They're ready when you are.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Battle

    private func battle(_ bs: BattleshipState) -> some View {
        VStack(spacing: 12) {
            targetGrid(bs)
            if let sunk = bs.shotsBy.indices.contains(mySeat)
                ? bs.shotsBy[mySeat].last(where: { $0.result == 2 })?.shipId
                : nil {
                Text("You sank their \(Battleship.shipNames[sunk])!")
                    .font(.callout).fontWeight(.semibold)
            }
            if let local = model.gameRoom.battleshipLocalFleet(gameIdHex: game.gameIdHex),
               bs.shotsBy.indices.contains(1 - mySeat) {
                Text("Your fleet").font(.subheadline).fontWeight(.semibold)
                oceanGrid(fleet: local.fleet, incoming: bs.shotsBy[1 - mySeat])
            } else if mySeat >= 0 {
                Text("Your fleet was kept on this phone only, and it's gone — this game can't be answered honestly anymore. Resigning is the clean exit.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            statusLine(bs)
        }
    }

    private func statusLine(_ bs: BattleshipState) -> some View {
        Group {
            if let pending = bs.pendingShot {
                if pending.shooter == mySeat {
                    Text("Shot away — waiting for their answer.")
                } else {
                    Text("They fired at \(coordinate(pending.shot.cell)) — your phone answers on its own.")
                }
            } else if bs.shooterToMove == mySeat {
                Text("Your shot — tap their waters.")
            } else if bs.bothCommitted {
                Text("Waiting for their shot.")
            }
        }
        .font(.caption).foregroundStyle(.secondary)
    }

    private func coordinate(_ cell: Int) -> String {
        let letters = "ABCDEFGHIJ"
        let row = cell / 10
        let col = cell % 10
        return "\(letters[letters.index(letters.startIndex, offsetBy: row)])\(col + 1)"
    }

    // MARK: - Grids

    private struct CellStyle {
        var fill: Color
        var mark: String? = nil
    }

    private func gridView(
        style: @escaping (Int) -> CellStyle, onTap: ((Int) -> Void)? = nil
    ) -> some View {
        VStack(spacing: 2) {
            ForEach(0..<10, id: \.self) { row in
                HStack(spacing: 2) {
                    ForEach(0..<10, id: \.self) { col in
                        let idx = row * 10 + col
                        let cell = style(idx)
                        ZStack {
                            RoundedRectangle(cornerRadius: 2).fill(cell.fill)
                            if let mark = cell.mark {
                                Text(mark)
                                    .font(.caption2).fontWeight(.bold)
                                    .dynamicTypeSize(...LargeText.insideFixedShape)
                                    .foregroundStyle(Color.white)
                            }
                        }
                        .aspectRatio(1, contentMode: .fit)
                        .onTapGesture { onTap?(idx) }
                    }
                }
            }
        }
    }

    private func targetGrid(_ bs: BattleshipState) -> some View {
        let shooter = mySeat >= 0 ? mySeat : 0
        let shots = bs.shotsBy.indices.contains(shooter) ? bs.shotsBy[shooter] : []
        let byCell = Dictionary(uniqueKeysWithValues: shots.map { ($0.cell, $0) })
        return gridView(style: { idx in
            guard let shot = byCell[idx], let result = shot.result else {
                return CellStyle(fill: Color(red: 0.72, green: 0.83, blue: 0.9))
            }
            switch result {
            case 0:
                return CellStyle(fill: Color(red: 0.85, green: 0.9, blue: 0.94), mark: "·")
            case 2:
                return CellStyle(fill: Color(red: 0.5, green: 0.08, blue: 0.08), mark: "✕")
            default:
                return CellStyle(fill: Color(red: 0.85, green: 0.25, blue: 0.2), mark: "✕")
            }
        }, onTap: { idx in
            if bs.shooterToMove == mySeat, byCell[idx] == nil {
                Task { await model.gameRoom.shootBattleship(game: game, cell: idx) }
            }
        })
    }

    private func oceanGrid(fleet: [Battleship.Ship], incoming: [BattleshipShot]) -> some View {
        let shipCells = Set(Battleship.allCells(fleet: fleet))
        let byCell = Dictionary(uniqueKeysWithValues: incoming.map { ($0.cell, $0) })
        return gridView(style: { idx in
            let isShip = shipCells.contains(idx)
            var style = CellStyle(
                fill: isShip
                    ? Color(red: 0.3, green: 0.5, blue: 0.47)
                    : Color(red: 0.72, green: 0.83, blue: 0.9)
            )
            if let shot = byCell[idx], let result = shot.result {
                style.mark = result == 0 ? "·" : "✕"
                if result > 0 {
                    style.fill = Color(red: 0.85, green: 0.25, blue: 0.2)
                }
            }
            return style
        })
    }
}

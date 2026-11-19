import Foundation

/// Battleship rules and the commit-reveal protocol,
/// mirroring the Android wire module. Fleets stay private
/// (committed by hash, revealed at the end); the fold
/// tracks shots and answers, and checks every answer when
/// a fleet is revealed.
public enum Battleship {
    public static let shipSizes = [5, 4, 3, 3, 2]
    public static let shipNames = ["Carrier", "Battleship", "Cruiser", "Submarine", "Destroyer"]
    public static let totalHits = 17
    public static let gridSide = 10

    public struct Ship: Equatable {
        public var start: Int // cell 0–99, row * 10 + col
        public var horizontal: Bool
        public init(start: Int, horizontal: Bool) {
            self.start = start
            self.horizontal = horizontal
        }
    }

    public static func cells(ship: Ship, size: Int) -> [Int] {
        (0..<size).map { ship.start + (ship.horizontal ? $0 : $0 * gridSide) }
    }

    public static func allCells(fleet: [Ship]) -> [Int] {
        fleet.enumerated().flatMap { cells(ship: $0.element, size: shipSizes[$0.offset]) }
    }

    /// Five ships, in bounds, no overlap.
    public static func isValidFleet(_ fleet: [Ship]) -> Bool {
        guard fleet.count == shipSizes.count else { return false }
        var used = Set<Int>()
        for (i, ship) in fleet.enumerated() {
            let size = shipSizes[i]
            let row = ship.start / gridSide
            let col = ship.start % gridSide
            if ship.horizontal {
                if col + size > gridSide { return false }
            } else if row + size > gridSide {
                return false
            }
            for cell in cells(ship: ship, size: size) {
                if !used.insert(cell).inserted { return false }
            }
        }
        return true
    }

    /// A deterministic fleet from a byte stream (the shuffle
    /// button seeds it locally; tests pin it). Tries
    /// placements in stream order until the fleet is valid.
    public static func fleetFromSeed(_ seed: Data) -> [Ship] {
        var stream: [UInt8] = []
        var counter: UInt32 = 0
        func nextByte() -> Int {
            if stream.isEmpty {
                var input = seed
                for i in 0..<4 {
                    input.append(UInt8((counter >> (8 * UInt32(i))) & 0xff))
                }
                stream = [UInt8](Digests.sha256(input))
                counter += 1
            }
            return Int(stream.removeFirst())
        }
        var fleet: [Ship] = []
        var used = Set<Int>()
        for size in shipSizes {
            var placed: Ship? = nil
            while placed == nil {
                let start = nextByte() % 100
                let horizontal = nextByte() % 2 == 0
                let candidate = Ship(start: start, horizontal: horizontal)
                let cs = cells(ship: candidate, size: size)
                let row = start / gridSide
                let col = start % gridSide
                let inBounds = horizontal ? col + size <= gridSide : row + size <= gridSide
                if inBounds && cs.allSatisfy({ !used.contains($0) }) {
                    placed = candidate
                    cs.forEach { used.insert($0) }
                }
            }
            fleet.append(placed!)
        }
        return fleet
    }

    // MARK: - Commitment

    /// Fleet bytes: per ship [start, horizontal 1/0].
    public static func fleetBytes(_ fleet: [Ship]) -> Data {
        var out = Data()
        for ship in fleet {
            out.append(UInt8(ship.start))
            out.append(ship.horizontal ? 1 : 0)
        }
        return out
    }

    public static func decodeFleet(_ bytes: Data) -> [Ship]? {
        guard bytes.count == shipSizes.count * 2 else { return nil }
        var fleet: [Ship] = []
        for i in 0..<shipSizes.count {
            let start = Int(bytes[bytes.startIndex + i * 2])
            let flag = bytes[bytes.startIndex + i * 2 + 1]
            guard flag <= 1 else { return nil }
            fleet.append(Ship(start: start, horizontal: flag == 1))
        }
        return fleet
    }

    /// SHA256("TWSHIP\0" ‖ gameId ‖ member ‖ salt ‖ fleet).
    public static func commitment(
        gameId: Data, member: Data, salt: Data, fleet: [Ship]
    ) -> Data {
        var input = Data("TWSHIP\0".utf8)
        input.append(gameId)
        input.append(member)
        input.append(salt)
        input.append(fleetBytes(fleet))
        return Digests.sha256(input)
    }

    // MARK: - Shot results

    /// The true result of a shot at `cell` against `fleet`,
    /// given the cells already hit: 0 miss, 1 hit, 2 sunk
    /// (with the ship's id).
    public static func trueResult(
        fleet: [Ship], cell: Int, priorHits: Set<Int>
    ) -> (result: Int, shipId: Int?) {
        for (i, ship) in fleet.enumerated() {
            let cs = cells(ship: ship, size: shipSizes[i])
            if cs.contains(cell) {
                let hits = priorHits.union([cell])
                if cs.allSatisfy({ hits.contains($0) }) {
                    return (2, i)
                }
                return (1, nil)
            }
        }
        return (0, nil)
    }

    /// Check every answer `defender` gave against the
    /// revealed fleet, replaying the shots in order. This
    /// is what makes the reveal binding: any lie in any
    /// answer shows up here.
    public static func answersAreTrue(
        state: BattleshipState, defender: Int, fleet: [Ship]
    ) -> Bool {
        var priorHits = Set<Int>()
        for shot in state.shotsBy[1 - defender] {
            guard let claimed = shot.result else { continue }
            let truth = trueResult(fleet: fleet, cell: shot.cell, priorHits: priorHits)
            if claimed != truth.result { return false }
            if truth.result == 2 && shot.shipId != truth.shipId { return false }
            if truth.result > 0 { priorHits.insert(shot.cell) }
        }
        return true
    }

    // MARK: - Payloads (move records; first byte is the action)

    public static let actionCommit = 1
    public static let actionShot = 2
    public static let actionAnswer = 3
    public static let actionReveal = 4

    public static func encodeCommit(_ hash: Data) -> Data {
        var out = Data([UInt8(actionCommit)])
        out.append(hash)
        return out
    }

    public static func encodeShot(cell: Int) -> Data {
        Data([UInt8(actionShot), UInt8(cell)])
    }

    public static func encodeAnswer(cell: Int, result: Int, shipId: Int? = nil) -> Data {
        var out = Data([UInt8(actionAnswer), UInt8(cell), UInt8(result)])
        if result == 2, let shipId {
            out.append(UInt8(shipId))
        }
        return out
    }

    public static func encodeReveal(salt: Data, fleet: [Ship]) -> Data {
        var out = Data([UInt8(actionReveal)])
        out.append(salt)
        out.append(fleetBytes(fleet))
        return out
    }
}

/// One shot and the answer it received (result nil while
/// unanswered; shipId set when the answer sank a ship).
public struct BattleshipShot: Equatable {
    public var cell: Int
    public var result: Int?
    public var shipId: Int?
    public init(cell: Int, result: Int? = nil, shipId: Int? = nil) {
        self.cell = cell
        self.result = result
        self.shipId = shipId
    }
}

/// The folded state of one battleship game.
public struct BattleshipState: Equatable {
    /// Commitment hashes per seat (nil until committed).
    public var commits: [Data?]
    /// Shots by shooter seat, in order.
    public var shotsBy: [[BattleshipShot]]
    /// Revealed fleets per seat (nil until revealed).
    public var reveals: [[Battleship.Ship]?]
    /// A seat whose reveal contradicted its commitment or
    /// its answers — the fold stops trusting it there.
    public var cheatSeat: Int?

    public init(
        commits: [Data?], shotsBy: [[BattleshipShot]],
        reveals: [[Battleship.Ship]?], cheatSeat: Int? = nil
    ) {
        self.commits = commits
        self.shotsBy = shotsBy
        self.reveals = reveals
        self.cheatSeat = cheatSeat
    }

    public var bothCommitted: Bool { commits.allSatisfy { $0 != nil } }

    /// The shot waiting for an answer, and who fired it.
    public var pendingShot: (shooter: Int, shot: BattleshipShot)? {
        for seat in 0..<2 {
            if let last = shotsBy[seat].last, last.result == nil {
                return (seat, last)
            }
        }
        return nil
    }

    /// Whose turn to shoot: seat 0 first, alternating once
    /// each shot is answered. Nil before both commits or
    /// while a shot waits for its answer.
    public var shooterToMove: Int? {
        guard bothCommitted, pendingShot == nil else { return nil }
        let answered = shotsBy.map { $0.count }
        return answered[0] <= answered[1] ? 0 : 1
    }

    /// Answered hits scored by a seat.
    public func hitsScored(by seat: Int) -> Int {
        shotsBy[seat].filter { ($0.result ?? 0) > 0 }.count
    }
}

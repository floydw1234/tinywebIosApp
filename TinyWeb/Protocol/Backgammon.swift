import Foundation

/// The folded state of one backgammon game. Points hold
/// signed counts: positive is seat 0, negative is seat 1.
public struct BackgammonState: Equatable {
    public var gameId: Data
    public var points: [Int] // 24
    public var bar: [Int] // per seat
    public var off: [Int] // borne off, per seat
    /// Die values drawn so far (two per turn, random access
    /// into the derived stream).
    public var diceIndex: Int
    /// Dice still to play this turn (four entries on doubles).
    public var remaining: [Int]
    public var seatToMove: Int

    public init(
        gameId: Data, points: [Int], bar: [Int], off: [Int],
        diceIndex: Int, remaining: [Int], seatToMove: Int
    ) {
        self.gameId = gameId
        self.points = points
        self.bar = bar
        self.off = off
        self.diceIndex = diceIndex
        self.remaining = remaining
        self.seatToMove = seatToMove
    }
}

/// Backgammon rules, mirroring the Android wire module.
/// Dice are derived from the game id (see Backgammon.die),
/// so both phones fold the same rolls from the same records.
public enum Backgammon {
    public static let barFrom = 24
    public static let offTo = 25
    public static let endTurnAction = 255

    public struct Move: Equatable {
        public var from: Int // 0–23, or barFrom
        public var to: Int // 0–23, or offTo
        public init(from: Int, to: Int) {
            self.from = from
            self.to = to
        }
    }

    // MARK: - Dice

    /// The index-th die of the game: a byte of
    /// SHA256(gameId ‖ block u32le) mod 6 + 1, where the
    /// block is index / 32. Random access — no stream state.
    public static func die(gameId: Data, index: Int) -> Int {
        let block = UInt32(index / 32)
        var input = gameId
        for i in 0..<4 {
            input.append(UInt8((block >> (8 * UInt32(i))) & 0xff))
        }
        let digest = Digests.sha256(input)
        return Int(digest[digest.startIndex + (index % 32)]) % 6 + 1
    }

    // MARK: - Setup

    public static func initialState(gameId: Data) -> BackgammonState {
        var points = [Int](repeating: 0, count: 24)
        // Seat 0 (positive): 2/5/3/5 on 23/12/7/5.
        points[23] = 2
        points[12] = 5
        points[7] = 3
        points[5] = 5
        // Seat 1 (negative), mirrored: 0/11/16/18.
        points[0] = -2
        points[11] = -5
        points[16] = -3
        points[18] = -5
        var s = BackgammonState(
            gameId: gameId, points: points, bar: [0, 0], off: [0, 0],
            diceIndex: 0, remaining: [], seatToMove: 0
        )
        s = drawDice(s)
        return s
    }

    /// Draw the next pair for the seat to move (four of a
    /// kind on doubles) and advance the stream by two.
    private static func drawDice(_ s: BackgammonState) -> BackgammonState {
        var s = s
        let d1 = die(gameId: s.gameId, index: s.diceIndex)
        let d2 = die(gameId: s.gameId, index: s.diceIndex + 1)
        s.diceIndex += 2
        s.remaining = d1 == d2 ? [d1, d1, d1, d1] : [d1, d2]
        return s
    }

    // MARK: - Geometry

    /// Checkers of `seat` on a point (0 if none or the
    /// opponent's).
    public static func count(_ state: BackgammonState, point: Int, seat: Int) -> Int {
        let v = state.points[point]
        return seat == 0 ? max(v, 0) : max(-v, 0)
    }

    private static func direction(seat: Int) -> Int { seat == 0 ? -1 : 1 }

    /// Distance travelled by a move for `seat`, or nil when
    /// the from/to pair is not a move in the seat's direction.
    private static func distance(seat: Int, from: Int, to: Int) -> Int? {
        if from == barFrom {
            // Entry: seat 0 lands on 24−d, seat 1 on d−1.
            return seat == 0 ? 24 - to : to + 1
        }
        if to == offTo {
            return seat == 0 ? from + 1 : 24 - from
        }
        let d = (to - from) * direction(seat: seat)
        return d > 0 ? d : nil
    }

    private static func destination(seat: Int, from: Int, die: Int) -> Int {
        if from == barFrom {
            return seat == 0 ? 24 - die : die - 1
        }
        let to = from + die * direction(seat: seat)
        if seat == 0 && to < 0 { return offTo }
        if seat == 1 && to > 23 { return offTo }
        return to
    }

    /// Can `seat` land on a point? Empty, its own, or a blot.
    private static func canLand(_ state: BackgammonState, point: Int, seat: Int) -> Bool {
        count(state, point: point, seat: 1 - seat) < 2
    }

    /// Every checker of `seat` is in the home board and none
    /// is on the bar — the bearing-off precondition.
    private static func allHome(_ state: BackgammonState, seat: Int) -> Bool {
        if state.bar[seat] > 0 { return false }
        let outside = seat == 0 ? [Int](6...23) : [Int](0...17)
        return outside.allSatisfy { count(state, point: $0, seat: seat) == 0 }
    }

    /// For an oversize bear-off: no checker of `seat` sits
    /// farther from the edge than `from` in the home board.
    private static func noneFartherHome(_ state: BackgammonState, seat: Int, from: Int) -> Bool {
        if seat == 0 {
            // Farther = higher point index within 0…5.
            guard from < 5 else { return true }
            return [Int]((from + 1)...5).allSatisfy {
                count(state, point: $0, seat: seat) == 0
            }
        }
        // Seat 1 home is 18…23; farther = lower index.
        guard from > 18 else { return true }
        return [Int](18..<(from)).allSatisfy {
            count(state, point: $0, seat: seat) == 0
        }
    }

    // MARK: - Legal moves

    /// Every legal (from, to) for the seat to move with the
    /// remaining dice, one entry per pair — when two dice
    /// could make the same move (oversize bear-off), the
    /// smaller die is the one it spends.
    public static func legalMoves(state: BackgammonState) -> [Move] {
        legalMovesWithDice(state: state).map { $0.move }
    }

    /// Legal moves with the die each one spends.
    public static func legalMovesWithDice(
        state: BackgammonState
    ) -> [(move: Move, die: Int)] {
        let seat = state.seatToMove
        var byPair: [String: (move: Move, die: Int)] = [:]
        func offer(_ move: Move, _ die: Int) {
            let key = "\(move.from)-\(move.to)"
            if let existing = byPair[key], existing.die <= die { return }
            byPair[key] = (move, die)
        }
        let dice = Array(Set(state.remaining)).sorted()
        if state.bar[seat] > 0 {
            // Bar checkers enter first, and only those.
            for d in dice {
                let to = destination(seat: seat, from: barFrom, die: d)
                if to >= 0 && to <= 23 && canLand(state, point: to, seat: seat) {
                    offer(Move(from: barFrom, to: to), d)
                }
            }
            return byPair.values.sorted { ($0.move.from, $0.move.to) < ($1.move.from, $1.move.to) }
        }
        for from in 0...23 where count(state, point: from, seat: seat) > 0 {
            for d in dice {
                let to = destination(seat: seat, from: from, die: d)
                if to == offTo {
                    guard allHome(state, seat: seat) else { continue }
                    let dist = distance(seat: seat, from: from, to: offTo)!
                    if d == dist || (d > dist && noneFartherHome(state, seat: seat, from: from)) {
                        offer(Move(from: from, to: offTo), d)
                    }
                } else if to >= 0 && to <= 23 && canLand(state, point: to, seat: seat) {
                    offer(Move(from: from, to: to), d)
                }
            }
        }
        return byPair.values.sorted { ($0.move.from, $0.move.to) < ($1.move.from, $1.move.to) }
    }

    public static func canMove(state: BackgammonState) -> Bool {
        !legalMoves(state: state).isEmpty
    }

    // MARK: - Applying

    /// Apply one legal move; nil when illegal. Spends the
    /// die, hits a blot, and when the dice run out hands the
    /// turn over with a fresh pair drawn.
    public static func apply(state: BackgammonState, move: Move) -> BackgammonState? {
        guard let found = legalMovesWithDice(state: state)
            .first(where: { $0.move == move }) else {
            return nil
        }
        let seat = state.seatToMove
        var s = state
        // Lift the checker.
        if move.from == barFrom {
            s.bar[seat] -= 1
        } else {
            s.points[move.from] += seat == 0 ? -1 : 1
        }
        // Set it down (hitting a blot on the way).
        if move.to == offTo {
            s.off[seat] += 1
        } else {
            if count(s, point: move.to, seat: 1 - seat) == 1 {
                s.points[move.to] = 0
                s.bar[1 - seat] += 1
            }
            s.points[move.to] += seat == 0 ? 1 : -1
        }
        // Spend the die; an empty hand passes the turn.
        if let idx = s.remaining.firstIndex(of: found.die) {
            s.remaining.remove(at: idx)
        }
        if s.remaining.isEmpty && winner(state: s) == nil {
            s.seatToMove = 1 - seat
            s = drawDice(s)
        }
        return s
    }

    /// End the turn early — legal only when no remaining die
    /// can move. Draws the next pair for the other seat.
    public static func endTurn(state: BackgammonState) -> BackgammonState? {
        if canMove(state: state) { return nil }
        var s = state
        s.seatToMove = 1 - s.seatToMove
        s.remaining = []
        return drawDice(s)
    }

    /// The seat that has borne off all 15, if any.
    public static func winner(state: BackgammonState) -> Int? {
        if state.off[0] == 15 { return 0 }
        if state.off[1] == 15 { return 1 }
        return nil
    }

    // MARK: - Move encoding (record payload)

    public static func encodeMove(_ move: Move) -> Data {
        Data([UInt8(move.from), UInt8(move.to)])
    }

    public static func decodeMove(_ bytes: Data) -> Move? {
        guard bytes.count == 2 else { return nil }
        let from = Int(bytes[bytes.startIndex])
        let to = Int(bytes[bytes.startIndex + 1])
        guard from <= barFrom, to <= offTo, from != offTo, to != barFrom else {
            return nil
        }
        return Move(from: from, to: to)
    }

    public static func encodeEndTurn() -> Data {
        Data([UInt8(endTurnAction)])
    }

    public static func isEndTurn(_ bytes: Data) -> Bool {
        bytes.count == 1 && Int(bytes[bytes.startIndex]) == endTurnAction
    }
}

import Foundation

/// Dominoes rules (draw game, double-six), mirroring the
/// Android wire module. The deal is derived from the game id
/// so both phones fold the same hands from the same records.
public enum Dominoes {
    public static let tileCount = 28
    public static let drawAction = 28
    public static let passAction = 29

    /// Canonical tile faces: id → (low, high), for high 0…6,
    /// for low 0…high.
    public static func faces(_ tileId: Int) -> (Int, Int) {
        var id = 0
        for high in 0...6 {
            for low in 0...high {
                if id == tileId { return (low, high) }
                id += 1
            }
        }
        return (0, 0)
    }

    public static func pipTotal(_ tileId: Int) -> Int {
        let f = faces(tileId)
        return f.0 + f.1
    }

    /// The deterministic deal: Fisher-Yates over the 28 tile
    /// ids, driven by SHA256(gameId ‖ counter) byte blocks.
    /// Returns seat 0's hand, seat 1's hand, and the boneyard
    /// (front first), 7 / 7 / 14.
    public static func deal(gameId: Data) -> (hand0: [Int], hand1: [Int], boneyard: [Int]) {
        var stream: [UInt8] = []
        var counter: UInt32 = 0
        func nextByte() -> Int {
            if stream.isEmpty {
                var input = gameId
                for i in 0..<4 {
                    input.append(UInt8((counter >> (8 * UInt32(i))) & 0xff))
                }
                stream = [UInt8](Digests.sha256(input))
                counter += 1
            }
            return Int(stream.removeFirst())
        }
        var tiles = [Int](0..<tileCount)
        for i in stride(from: tileCount - 1, through: 1, by: -1) {
            let j = nextByte() % (i + 1)
            tiles.swapAt(i, j)
        }
        return (
            Array(tiles[0..<7]),
            Array(tiles[7..<14]),
            Array(tiles[14..<tileCount])
        )
    }

    /// One move: play a tile on an end, draw, or pass.
    public struct Move: Equatable {
        public var action: Int // a tile id 0…27, drawAction, or passAction
        public var end: Int // 0 = left, 1 = right (play only)
        public init(action: Int, end: Int = 0) {
            self.action = action
            self.end = end
        }
        public var isPlay: Bool { action < tileCount }
    }

    public static func encodeMove(_ move: Move) -> Data {
        if move.isPlay {
            return Data([UInt8(move.action), UInt8(move.end)])
        }
        return Data([UInt8(move.action)])
    }

    public static func decodeMove(_ bytes: Data) -> Move? {
        guard let first = bytes.first else { return nil }
        let action = Int(first)
        if action == drawAction || action == passAction {
            return bytes.count == 1 ? Move(action: action) : nil
        }
        guard action < tileCount, bytes.count == 2 else { return nil }
        let end = Int(bytes[bytes.startIndex + 1])
        return end <= 1 ? Move(action: action, end: end) : nil
    }
}

/// The folded state of one dominoes game.
public struct DominoState: Equatable {
    /// Tile ids in each seat's hand.
    public var hands: [[Int]]
    /// Remaining boneyard tile ids, front = next draw.
    public var boneyard: [Int]
    /// The chain as displayed (leftPip, rightPip) pairs,
    /// left to right.
    public var chain: [[Int]]
    /// Passes in a row; two block the game.
    public var passes: Int

    public init(hands: [[Int]], boneyard: [Int], chain: [[Int]], passes: Int) {
        self.hands = hands
        self.boneyard = boneyard
        self.chain = chain
        self.passes = passes
    }

    public var leftOpen: Int? { chain.first?.first }
    public var rightOpen: Int? { chain.last?.last }

    /// True once a hand is empty or the game is blocked.
    public var isDecided: Bool {
        hands.contains { $0.isEmpty } || passes >= 2
    }

    /// The tiles in `seat`'s hand that can be played now.
    public func playableTiles(seat: Int) -> [Int] {
        guard seat < hands.count else { return [] }
        guard let left = leftOpen, let right = rightOpen else {
            return hands[seat] // empty chain: anything leads
        }
        return hands[seat].filter { tile in
            let f = Dominoes.faces(tile)
            return f.0 == left || f.1 == left || f.0 == right || f.1 == right
        }
    }

    public func canPlay(seat: Int, tile: Int, end: Int) -> Bool {
        guard hands.indices.contains(seat), hands[seat].contains(tile) else { return false }
        guard let left = leftOpen, let right = rightOpen else { return true }
        let f = Dominoes.faces(tile)
        let open = end == 0 ? left : right
        return f.0 == open || f.1 == open
    }

    /// Apply a legal move by `seat`. Play flips the turn,
    /// draw keeps it, pass flips it. Callers validate first
    /// (the fold and the UI share these checks).
    public func applying(_ move: Dominoes.Move, seat: Int) -> DominoState {
        var s = self
        if move.action == Dominoes.drawAction {
            if !s.boneyard.isEmpty {
                s.hands[seat].append(s.boneyard.removeFirst())
            }
            return s
        }
        if move.action == Dominoes.passAction {
            s.passes += 1
            return s
        }
        let tile = move.action
        s.hands[seat].removeAll { $0 == tile }
        let f = Dominoes.faces(tile)
        if s.chain.isEmpty {
            s.chain = [[f.0, f.1]]
        } else if move.end == 0 {
            let open = s.leftOpen!
            // The pip touching the chain sits on the right of
            // the placed tile.
            s.chain.insert(f.0 == open ? [f.1, f.0] : [f.0, f.1], at: 0)
        } else {
            let open = s.rightOpen!
            s.chain.append(f.0 == open ? [f.0, f.1] : [f.1, f.0])
        }
        s.passes = 0
        return s
    }

    /// Whether `move` by `seat` is legal in this state.
    public func isLegal(_ move: Dominoes.Move, seat: Int) -> Bool {
        if isDecided { return false }
        switch move.action {
        case Dominoes.drawAction:
            return !boneyard.isEmpty && playableTiles(seat: seat).isEmpty && !chain.isEmpty
        case Dominoes.passAction:
            return boneyard.isEmpty && playableTiles(seat: seat).isEmpty && !chain.isEmpty
        default:
            return canPlay(seat: seat, tile: move.action, end: move.end)
        }
    }

    /// The seat that won by emptying their hand, if any.
    public var emptiedWinner: Int? {
        hands.firstIndex { $0.isEmpty }
    }

    /// Blocked-game winner: lower pip total in hand; nil on
    /// a tie (a draw) or when the game is not blocked.
    public func blockedWinner() -> Int? {
        guard passes >= 2, emptiedWinner == nil else { return nil }
        let totals = hands.map { $0.reduce(0) { $0 + Dominoes.pipTotal($1) } }
        if totals[0] == totals[1] { return nil }
        return totals[0] < totals[1] ? 0 : 1
    }

    public var isBlockedDraw: Bool {
        passes >= 2 && emptiedWinner == nil && blockedWinner() == nil
    }
}

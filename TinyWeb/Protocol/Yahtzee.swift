import Foundation

/// Yahtzee (game_kind "yahtzee"), mirroring the bench
/// implementation in webui/src/utils/games.ts.
///
/// Wire encoding (version 1): every move record payload
/// starts with a version byte 0x01, then an action byte.
///   action 1 (roll):  [0x01, 1, holdMask, d1, d2, d3, d4, d5]
///     holdMask bits 0..4 mark dice kept from the previous
///     roll of this turn; the first roll of a turn must
///     carry holdMask 0. Dice are the five values AFTER
///     this roll, each 1..6; held positions must repeat
///     the previous roll's values (the engine verifies,
///     never generates).
///   action 2 (score): [0x01, 2, categoryId] (0..12)
///     Only the category is claimed; the score itself is
///     always recomputed from the turn's final dice and
///     the player's card.
///
/// The engine is pure and deterministic: dice arrive in
/// the records; replay validates each action and derives
/// turn, dice, scorecards, bonus chips and winner from
/// the chain alone.
public enum Yahtzee {
    public static let gameKind = "yahtzee"
    public static let version: UInt8 = 1
    public static let actionRoll: UInt8 = 1
    public static let actionScore: UInt8 = 2
    public static let diceCount = 5
    public static let rollsPerTurn = 3
    public static let categoriesPerPlayer = 13
    public static let upperBonusThreshold = 63
    public static let upperBonusPoints = 35
    public static let bonusChipPoints = 100

    /// Category ids 0..12; upper ids 0..5 score face id+1.
    public enum Category {
        public static let ones = 0
        public static let twos = 1
        public static let threes = 2
        public static let fours = 3
        public static let fives = 4
        public static let sixes = 5
        public static let threeOfAKind = 6
        public static let fourOfAKind = 7
        public static let fullHouse = 8
        public static let smallStraight = 9
        public static let largeStraight = 10
        public static let yahtzee = 11
        public static let chance = 12
    }

    public static let categoryNames = [
        "Ones", "Twos", "Threes", "Fours", "Fives", "Sixes",
        "Three of a Kind", "Four of a Kind", "Full House",
        "Small Straight", "Large Straight", "Yahtzee", "Chance",
    ]

    /// Lower section minus Yahtzee itself.
    private static let lowerCategories = [6, 7, 8, 9, 10, 12]

    public static func emptyScorecard() -> [Int?] {
        [Int?](repeating: nil, count: categoriesPerPlayer)
    }

    private static func diceCounts(_ dice: [Int]) -> [Int] {
        var counts = [Int](repeating: 0, count: 7)
        for d in dice where d >= 0 && d < counts.count { counts[d] += 1 }
        return counts
    }

    public static func isYahtzeeDice(_ dice: [Int]) -> Bool {
        dice.count == diceCount && dice.allSatisfy { $0 == dice[0] }
    }

    private static func diceSum(_ dice: [Int]) -> Int {
        dice.reduce(0, +)
    }

    /// Normal (non-joker) score of `dice` in `category`.
    private static func normalScore(dice: [Int], category: Int) -> Int {
        let counts = diceCounts(dice)
        let sum = diceSum(dice)
        if category >= 0 && category <= 5 {
            return counts[category + 1] * (category + 1)
        }
        switch category {
        case Category.threeOfAKind:
            return counts.contains { $0 >= 3 } ? sum : 0
        case Category.fourOfAKind:
            return counts.contains { $0 >= 4 } ? sum : 0
        case Category.fullHouse:
            // Five of a kind is NOT a full house here; it
            // counts only via joker.
            let sorted = counts.filter { $0 > 0 }.sorted()
            return sorted.count == 2 && sorted[0] == 2 && sorted[1] == 3 ? 25 : 0
        case Category.smallStraight:
            let faces = Set(dice)
            let runs = [[1, 2, 3, 4], [2, 3, 4, 5], [3, 4, 5, 6]]
            return runs.contains { run in run.allSatisfy { faces.contains($0) } } ? 30 : 0
        case Category.largeStraight:
            let faces = Set(dice).sorted()
            guard faces.count == 5 else { return 0 }
            return faces.enumerated().allSatisfy { $0.element == faces[0] + $0.offset } ? 40 : 0
        case Category.yahtzee:
            return isYahtzeeDice(dice) ? 50 : 0
        case Category.chance:
            return sum
        default:
            return 0
        }
    }

    /// Categories a Yahtzee (five equal dice) may legally
    /// score into when the Yahtzee box already holds 50
    /// (joker rule), or nil when no joker constraint
    /// applies (not a Yahtzee, or Yahtzee box open /
    /// scratched to 0).
    public static func jokerAllowedCategories(
        dice: [Int], card: [Int?]
    ) -> [Int]? {
        guard isYahtzeeDice(dice) else { return nil }
        guard card[Category.yahtzee] == 50 else { return nil }
        let matchingUpper = dice[0] - 1
        if card[matchingUpper] == nil { return [matchingUpper] }
        let openLower = lowerCategories.filter { card[$0] == nil }
        if !openLower.isEmpty { return openLower }
        return (0...5).filter { card[$0] == nil }
    }

    /// Score `dice` in `category` against `card`,
    /// applying the joker rule.
    public static func scoreCategory(
        dice: [Int], category: Int, card: [Int?] = emptyScorecard()
    ) -> Int {
        if isYahtzeeDice(dice) && card[Category.yahtzee] == 50 {
            let allowed = jokerAllowedCategories(dice: dice, card: card) ?? []
            if category == dice[0] - 1 { return 5 * dice[0] }
            if lowerCategories.contains(category) {
                if category == Category.fullHouse { return 25 }
                if category == Category.smallStraight { return 30 }
                if category == Category.largeStraight { return 40 }
                return diceSum(dice)
            }
            // Remaining legal joker case: scratch 0 in an
            // unused upper box when the matching upper and
            // every lower box are already filled.
            if category >= 0 && category <= 5 && allowed.contains(category) {
                return 0
            }
        }
        return normalScore(dice: dice, category: category)
    }

    /// Whether scoring `dice` into `category` violates
    /// the joker MUST rule.
    public static func violatesJokerRule(
        dice: [Int], category: Int, card: [Int?]
    ) -> Bool {
        guard let allowed = jokerAllowedCategories(dice: dice, card: card)
        else { return false }
        return !allowed.contains(category)
    }

    /// True when this score also earns a +100 bonus chip.
    public static func earnsBonusChip(dice: [Int], card: [Int?]) -> Bool {
        isYahtzeeDice(dice) && card[Category.yahtzee] == 50
    }

    public static func upperSubtotal(card: [Int?]) -> Int {
        (0...5).reduce(0) { $0 + (card[$1] ?? 0) }
    }

    public static func upperBonus(card: [Int?]) -> Int {
        let filled = (0...5).allSatisfy { card[$0] != nil }
        return filled && upperSubtotal(card: card) >= upperBonusThreshold
            ? upperBonusPoints
            : 0
    }

    public static func lowerSubtotal(card: [Int?]) -> Int {
        (6...12).reduce(0) { $0 + (card[$1] ?? 0) }
    }

    public static func totals(card: [Int?], bonusChips: Int) -> YahtzeeTotals {
        let upper = upperSubtotal(card: card)
        let bonus = upperBonus(card: card)
        let lower = lowerSubtotal(card: card)
        let bonusPoints = bonusChips * bonusChipPoints
        return YahtzeeTotals(
            upper: upper, upperBonus: bonus, lower: lower,
            bonusChips: bonusChips, bonusPoints: bonusPoints,
            grand: upper + bonus + lower + bonusPoints)
    }

    // MARK: - Wire encoding

    public enum Move: Equatable {
        case roll(dice: [Int], holdMask: Int)
        case score(category: Int)
    }

    /// [0x01, 1, holdMask, d1...d5]; nil on invalid dice
    /// or hold mask (the bench encoder throws there).
    public static func encodeRoll(dice: [Int], holdMask: Int = 0) -> Data? {
        guard dice.count == diceCount,
              dice.allSatisfy({ (1...6).contains($0) }),
              (0...0b11111).contains(holdMask) else { return nil }
        return Data([version, actionRoll, UInt8(holdMask)] + dice.map { UInt8($0) })
    }

    /// [0x01, 2, categoryId]; nil on an invalid category.
    public static func encodeScore(category: Int) -> Data? {
        guard (0...12).contains(category) else { return nil }
        return Data([version, actionScore, UInt8(category)])
    }

    public static func decodeMove(_ bytes: Data) -> Move? {
        let b = [UInt8](bytes)
        guard b.count >= 2, b[0] == version else { return nil }
        if b[1] == actionRoll {
            guard b.count == 8 else { return nil }
            let holdMask = Int(b[2])
            guard holdMask <= 0b11111 else { return nil }
            let dice = b[3..<8].map { Int($0) }
            guard dice.allSatisfy({ (1...6).contains($0) }) else { return nil }
            return .roll(dice: dice, holdMask: holdMask)
        }
        if b[1] == actionScore {
            guard b.count == 3 else { return nil }
            let category = Int(b[2])
            return category <= 12 ? .score(category: category) : nil
        }
        return nil
    }
}

/// One player's Yahtzee totals, bench `YahtzeeTotals`.
public struct YahtzeeTotals: Equatable {
    public var upper: Int
    public var upperBonus: Int
    public var lower: Int
    public var bonusChips: Int
    public var bonusPoints: Int
    public var grand: Int

    public init(
        upper: Int, upperBonus: Int, lower: Int,
        bonusChips: Int, bonusPoints: Int, grand: Int
    ) {
        self.upper = upper
        self.upperBonus = upperBonus
        self.lower = lower
        self.bonusChips = bonusChips
        self.bonusPoints = bonusPoints
        self.grand = grand
    }
}

public enum YahtzeeStatus: Equatable {
    case playing
    case finished
    case resigned
}

/// The folded state of one Yahtzee game: scorecards,
/// bonus chips, the current turn's dice and rolls, and
/// why each rejected action was rejected. Mirrors the
/// bench `foldYahtzee` replay, one record at a time.
public struct YahtzeeState: Equatable {
    public var scorecards: [[Int?]] // per seat, 13 slots
    public var bonusChips: [Int] // per seat
    public var scoresCompleted: Int
    public var rollsUsed: Int
    private var diceNow: [Int]?
    public var resignedBy: String? // member pubkey hex
    public var invalidReasons: [String]
    private var finishRecordSeen = false

    public init(playerCount: Int) {
        self.scorecards = (0..<max(playerCount, 0)).map { _ in
            Yahtzee.emptyScorecard()
        }
        self.bonusChips = [Int](repeating: 0, count: max(playerCount, 0))
        self.scoresCompleted = 0
        self.rollsUsed = 0
        self.diceNow = nil
        self.resignedBy = nil
        self.invalidReasons = []
    }

    public var playerCount: Int { scorecards.count }

    private var allCardsFull: Bool {
        playerCount > 0
            && scoresCompleted >= playerCount * Yahtzee.categoriesPerPlayer
    }

    private var isOver: Bool {
        resignedBy != nil || finishRecordSeen || allCardsFull
    }

    public var status: YahtzeeStatus {
        if resignedBy != nil { return .resigned }
        if allCardsFull || finishRecordSeen { return .finished }
        return .playing
    }

    /// Dice after the latest roll this turn; nil between
    /// turns and once the game is over.
    public var currentDice: [Int]? {
        status == .playing ? diceNow : nil
    }

    /// Seat to act; nil when the game is over.
    public var currentSeat: Int? {
        guard status == .playing, playerCount > 0 else { return nil }
        return scoresCompleted % playerCount
    }

    public var totals: [YahtzeeTotals] {
        scorecards.enumerated().map {
            Yahtzee.totals(card: $0.element, bonusChips: bonusChips[$0.offset])
        }
    }

    /// All tied seats on a finish; empty mid-game.
    public var winnerSeats: [Int] {
        guard status == .finished, playerCount > 0 else { return [] }
        let all = totals
        guard let best = all.map({ $0.grand }).max() else { return [] }
        return all.indices.filter { all[$0].grand == best }
    }

    /// Apply one resign record (ignored once over).
    public mutating func applyResign(actorHex: String) {
        guard !isOver else { return }
        resignedBy = actorHex.lowercased()
    }

    /// Apply one finish record (ignored once over).
    public mutating func applyFinish() {
        guard !isOver else { return }
        finishRecordSeen = true
    }

    /// Apply one move record. Returns true when the
    /// record counted (the fold then notes the actor).
    /// Rejected actions append their bench reason and
    /// change nothing.
    @discardableResult
    public mutating func applyMove(
        payload: Data, seat: Int?, seq: UInt64
    ) -> Bool {
        if isOver {
            invalidReasons.append(
                "seq \(seq): action after the game is finished")
            return false
        }
        guard let seat, scorecards.indices.contains(seat) else {
            invalidReasons.append("seq \(seq): actor is not a player")
            return false
        }
        let expectedSeat = playerCount == 0 ? -1 : scoresCompleted % playerCount
        guard seat == expectedSeat else {
            invalidReasons.append("seq \(seq): action out of turn")
            return false
        }
        guard let move = Yahtzee.decodeMove(payload) else {
            invalidReasons.append("seq \(seq): malformed Yahtzee payload")
            return false
        }
        switch move {
        case .roll(let dice, let holdMask):
            if rollsUsed >= Yahtzee.rollsPerTurn {
                invalidReasons.append(
                    "seq \(seq): roll when the player already used 3 rolls")
                return false
            }
            if rollsUsed == 0 && holdMask != 0 {
                invalidReasons.append(
                    "seq \(seq): first roll of a turn must have hold mask 0")
                return false
            }
            if rollsUsed > 0, let current = diceNow {
                var heldDiffer = false
                for i in 0..<Yahtzee.diceCount {
                    if holdMask & (1 << i) != 0 && dice[i] != current[i] {
                        heldDiffer = true
                    }
                }
                if heldDiffer {
                    invalidReasons.append(
                        "seq \(seq): held dice differ from the previous roll")
                    return false
                }
            }
            diceNow = dice
            rollsUsed += 1
            return true
        case .score(let category):
            guard rollsUsed > 0, let current = diceNow else {
                invalidReasons.append("seq \(seq): score before any roll")
                return false
            }
            if scorecards[seat][category] != nil {
                invalidReasons.append(
                    "seq \(seq): score into a used category")
                return false
            }
            if Yahtzee.violatesJokerRule(
                dice: current, category: category, card: scorecards[seat]) {
                invalidReasons.append(
                    "seq \(seq): score violates the joker MUST-score-upper rule")
                return false
            }
            if Yahtzee.earnsBonusChip(dice: current, card: scorecards[seat]) {
                bonusChips[seat] += 1
            }
            scorecards[seat][category] = Yahtzee.scoreCategory(
                dice: current, category: category, card: scorecards[seat])
            scoresCompleted += 1
            rollsUsed = 0
            diceNow = nil
            return true
        }
    }
}

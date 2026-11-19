import Foundation

/// One pairing in a bracket. Seeds are indexes into the
/// tournament's players list; a nil seed is a bye slot
/// (first round) or a feeder match not yet decided.
public struct BracketMatch: Equatable {
    public var seedA: Int?
    public var seedB: Int?
    public var winnerSeed: Int?
    public var matchGameIdHex: String?
    /// The linked match finished without a winner — the
    /// pairing needs a rematch.
    public var drew: Bool = false
    /// A first-round walkover: one seed had no opponent.
    /// Only the first round makes byes — in later rounds a
    /// missing seed means "not decided yet", never a bye.
    public var isBye: Bool = false

    public init(seedA: Int?, seedB: Int?, winnerSeed: Int? = nil,
                matchGameIdHex: String? = nil, drew: Bool = false,
                isBye: Bool = false) {
        self.seedA = seedA
        self.seedB = seedB
        self.winnerSeed = winnerSeed
        self.matchGameIdHex = matchGameIdHex
        self.drew = drew
        self.isBye = isBye
    }

    /// Who comes out of this pairing: the bye's present
    /// seed, or the match winner once known.
    public var advancingSeed: Int? { isBye ? (seedA ?? seedB) : winnerSeed }
}

/// The family cup: a single-elimination bracket over the
/// ordinary games. The tournament chain itself carries
/// only the setout (the bracket's game kind in its
/// payload, the seeds in its players); the matches are
/// regular games, and the bracket is a view computed
/// from them — the games are the truth.
public enum Tournament {
    /// Seed placement order for a bracket of `size`
    /// (a power of two): standard seeding, so the top
    /// seeds meet the bottom seeds and earn the byes.
    public static func seedOrder(size: Int) -> [Int] {
        switch size {
        case 2: return [0, 1]
        case 4: return [0, 3, 1, 2]
        default: return [0, 7, 3, 4, 1, 6, 2, 5] // 8
        }
    }

    public static func bracketSize(playerCount: Int) -> Int {
        var size = 2
        while size < playerCount { size *= 2 }
        return size
    }

    public static func firstRound(playerCount: Int) -> [BracketMatch] {
        let size = bracketSize(playerCount: playerCount)
        let order = seedOrder(size: size)
        var matches: [BracketMatch] = []
        for i in stride(from: 0, to: size, by: 2) {
            let a = order[i]
            let b = order[i + 1]
            let seedA = a < playerCount ? a : nil
            let seedB = b < playerCount ? b : nil
            matches.append(BracketMatch(
                seedA: seedA,
                seedB: seedB,
                isBye: (seedA == nil) != (seedB == nil)
            ))
        }
        return matches
    }

    /// Pair the advancing seeds of one round into the next.
    public static func nextRound(matches: [BracketMatch]) -> [BracketMatch] {
        var out: [BracketMatch] = []
        for i in stride(from: 0, to: matches.count, by: 2) {
            let a = matches[i].advancingSeed
            let b = i + 1 < matches.count ? matches[i + 1].advancingSeed : nil
            out.append(BracketMatch(seedA: a, seedB: b))
        }
        return out
    }

    /// The whole bracket, round by round, with each
    /// pairing linked to its match game and winners
    /// advanced. Linking rule (the same on every phone):
    /// candidates are games of the bracket kind between
    /// the paired players, set out at or after the
    /// tournament; a pairing takes the first candidate
    /// that finished with a winner, else the first
    /// unfinished candidate, else the latest draw.
    public static func linkAndAdvance(
        players: [String], bracketKind: String,
        createdAt: UInt64, games: [FoldedGame]
    ) -> [[BracketMatch]] {
        var rounds: [[BracketMatch]] = []
        var current = firstRound(playerCount: players.count)
        for _ in 0..<4 {
            for i in current.indices where !current[i].isBye {
                guard let a = current[i].seedA, let b = current[i].seedB,
                      players.indices.contains(a), players.indices.contains(b)
                else { continue }
                let pair = Set([players[a], players[b]])
                let candidates = games
                    .filter {
                        $0.gameKind == bracketKind
                            && Set($0.players) == pair
                            && $0.createdAt >= createdAt
                    }
                    .sorted { $0.createdAt < $1.createdAt }
                let chosen = candidates.first(where: {
                    $0.finished && $0.winnerHex != nil
                }) ?? candidates.first(where: { !$0.finished })
                    ?? candidates.last
                if let match = chosen {
                    current[i].matchGameIdHex = match.gameIdHex
                    if match.finished {
                        if let w = match.winnerHex {
                            current[i].winnerSeed =
                                w.caseInsensitiveCompare(players[a]) == .orderedSame ? a : b
                        } else {
                            current[i].drew = true
                        }
                    }
                }
            }
            rounds.append(current)
            if current.count <= 1 { break }
            current = nextRound(matches: current)
        }
        return rounds
    }

    /// The champion's seed, once the final is decided.
    public static func champion(rounds: [[BracketMatch]]) -> Int? {
        guard let final = rounds.last, final.count == 1 else { return nil }
        return final[0].advancingSeed
    }
}

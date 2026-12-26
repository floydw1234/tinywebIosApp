import Foundation

/// Crazy Eights, the first card game, and the second
/// commit-reveal game: both players commit a salt, both
/// reveal, and the deck is shuffled from the two salts
/// together — neither side chose or knew the deck before
/// both were locked in. A reveal that does not match its
/// commitment is a caught cheat, like battleship.
///
/// Cards are 0–51: suit = id / 13 (♠♥♦♣), rank = id % 13
/// (0 = A … 12 = K). Hands live in the fold (computed
/// from the deck); the app shows only your own, the same
/// family-box trust model as dominoes.
public enum CrazyEights {
    public static let handSize = 7

    /// Salt commitment: SHA256("TWSALT\0" ‖ game ‖ member ‖ salt).
    public static func saltCommitment(gameId: Data, member: Data, salt: Data) -> Data {
        var buf = Data()
        buf.append(Data("TWSALT\0".utf8))
        buf.append(gameId)
        buf.append(member)
        buf.append(salt)
        return Digests.sha256(buf)
    }

    // Payloads (every action is a "move" record):
    //   [1] + 32-byte salt hash   commit
    //   [2] + 32-byte salt        reveal
    //   [3, card, declaredSuit]  play (declaredSuit 255 = none)
    //   [4]                       draw
    //   [5]                       pass
    public static func encodeCommit(_ hash: Data) -> Data {
        var d = Data([1])
        d.append(hash)
        return d
    }
    public static func encodeReveal(_ salt: Data) -> Data {
        var d = Data([2])
        d.append(salt)
        return d
    }
    public static func encodePlay(card: Int, declaredSuit: Int?) -> Data {
        Data([3, UInt8(card), UInt8(declaredSuit ?? 255)])
    }
    public static func encodeDraw() -> Data { Data([4]) }
    public static func encodePass() -> Data { Data([5]) }

    public static func suit(of card: Int) -> Int { card / 13 }
    public static func rank(of card: Int) -> Int { card % 13 }
    public static func isEight(_ card: Int) -> Bool { rank(of: card) == 7 }

    /// The shuffle, shared with dominoes' stream: cards
    /// 0–51 Fisher-Yates'd by the byte stream of
    /// SHA256(seed ‖ counter u32le) blocks.
    public static func shuffledDeck(seed: Data) -> [Int] {
        var bytes: [UInt8] = []
        var counter: UInt32 = 0
        while bytes.count < 512 {
            var block = seed
            var le = counter.littleEndian
            withUnsafeBytes(of: &le) { block.append(contentsOf: $0) }
            bytes.append(contentsOf: Digests.sha256(block))
            counter += 1
        }
        var deck = Array(0..<52)
        var cursor = 0
        for i in stride(from: 51, through: 1, by: -1) {
            let span = i + 1
            var value = 0
            var bits = 0
            while bits < 32 {
                value = (value << 8) | Int(bytes[cursor])
                cursor += 1
                bits += 8
            }
            deck.swapAt(i, value % span)
        }
        return deck
    }

    /// The deck seed once both salts are revealed:
    /// SHA256(game_id ‖ salt0 ‖ salt1).
    public static func deckSeed(gameId: Data, salt0: Data, salt1: Data) -> Data {
        var buf = gameId
        buf.append(salt0)
        buf.append(salt1)
        return Digests.sha256(buf)
    }

    /// A new stock from the discard pile under its top card,
    /// when the stock runs out. The order is the shuffle of
    /// SHA256("TWRESHUFFLE\0" ‖ deck seed ‖ the cards, in pile
    /// order): nobody chooses it, both phones compute the same
    /// one, and each reshuffle differs because the pile it
    /// comes from does. Byte-for-byte the Android reshuffle.
    public static func reshuffled(deckSeed: Data, cards: [Int]) -> [Int] {
        var buf = Data("TWRESHUFFLE\u{0}".utf8)
        buf.append(deckSeed)
        buf.append(contentsOf: cards.map { UInt8($0) })
        let order = shuffledDeck(seed: Digests.sha256(buf))
        let keep = Set(cards)
        return order.filter { keep.contains($0) }
    }

    /// Can this card be played on the current suit / top rank?
    public static func canPlay(card: Int, currentSuit: Int, topRank: Int) -> Bool {
        isEight(card) || suit(of: card) == currentSuit || rank(of: card) == topRank
    }
}

/// The folded card table. Hands are full card lists (the
/// fold knows the deck); the UI filters to your own hand.
public struct CrazyEightsState: Equatable {
    public var commits: [Data?] = [nil, nil]
    public var salts: [Data?] = [nil, nil]
    public var hands: [[Int]] = [[], []]
    public var stock: [Int] = []        // draw order: first element is next
    public var discard: [Int] = []      // last element is the top card
    public var currentSuit: Int = 0     // declared suit after an 8
    public var consecutivePasses: Int = 0
    public var cheatSeat: Int? = nil
    /// Whose turn it is once dealt. Playing or passing
    /// hands it over; drawing keeps it (you may draw
    /// again, then play).
    public var turnSeat: Int = 0

    public init() {}

    public var bothRevealed: Bool { salts[0] != nil && salts[1] != nil }
    public var topCard: Int? { discard.last }
    public var topRank: Int { discard.last.map { CrazyEights.rank(of: $0) } ?? -1 }

    /// Drawing is possible while the stock has cards, or the
    /// pile under the top card can be shuffled into a new one.
    public var canDraw: Bool { !stock.isEmpty || discard.count > 1 }

    /// Cards the seat may legally play right now.
    public func playableCards(seat: Int) -> [Int] {
        guard let _ = topCard else { return [] }
        return hands[seat].filter {
            CrazyEights.canPlay(card: $0, currentSuit: currentSuit, topRank: topRank)
        }
    }

    /// Deal once both salts are in. Idempotent.
    public mutating func dealIfReady(gameId: Data) {
        guard bothRevealed, discard.isEmpty, hands[0].isEmpty else { return }
        let seed = CrazyEights.deckSeed(gameId: gameId, salt0: salts[0]!, salt1: salts[1]!)
        let deck = CrazyEights.shuffledDeck(seed: seed)
        hands[0] = Array(deck[0..<CrazyEights.handSize])
        hands[1] = Array(deck[CrazyEights.handSize..<(2 * CrazyEights.handSize)])
        discard = [deck[2 * CrazyEights.handSize]]
        currentSuit = CrazyEights.suit(of: discard[0])
        stock = Array(deck.dropFirst(2 * CrazyEights.handSize + 1))
    }

    /// Apply one action payload for `seat`. Returns false
    /// when illegal (the fold skips it, seq consumed).
    @discardableResult
    public mutating func apply(payload: Data, seat: Int, gameId: Data, players: [Data]) -> Bool {
        guard seat == 0 || seat == 1, cheatSeat == nil else { return false }
        let bytes = [UInt8](payload)
        guard let action = bytes.first else { return false }
        switch action {
        case 1:
            guard bytes.count == 33, commits[seat] == nil else { return false }
            commits[seat] = Data(bytes[1..<33])
            return true
        case 2:
            guard bytes.count == 33, let committed = commits[seat], salts[seat] == nil else { return false }
            let salt = Data(bytes[1..<33])
            let expect = CrazyEights.saltCommitment(gameId: gameId, member: players[seat], salt: salt)
            if expect != committed {
                cheatSeat = seat
                return true   // the record stands; the fold ends the game
            }
            salts[seat] = salt
            dealIfReady(gameId: gameId)
            return true
        case 3:
            guard bytes.count == 3, bothRevealed, topCard != nil else { return false }
            let card = Int(bytes[1])
            let declared = Int(bytes[2])
            guard hands[seat].contains(card),
                  CrazyEights.canPlay(card: card, currentSuit: currentSuit, topRank: topRank)
            else { return false }
            if CrazyEights.isEight(card) {
                guard (0...3).contains(declared) else { return false }
            } else {
                guard declared == 255 else { return false }
            }
            hands[seat].removeAll { $0 == card }
            discard.append(card)
            currentSuit = CrazyEights.isEight(card) ? declared : CrazyEights.suit(of: card)
            consecutivePasses = 0
            turnSeat = 1 - seat
            return true
        case 4:
            guard bothRevealed, topCard != nil, canDraw,
                  playableCards(seat: seat).isEmpty
            else { return false }
            if stock.isEmpty {
                // The top card stays; the rest of the pile becomes the stock.
                let seed = CrazyEights.deckSeed(gameId: gameId, salt0: salts[0]!, salt1: salts[1]!)
                stock = CrazyEights.reshuffled(deckSeed: seed, cards: Array(discard.dropLast()))
                discard = [discard.last!]
            }
            hands[seat].append(stock.removeFirst())
            consecutivePasses = 0
            return true
        // Passing stays legal on an empty stock, as it always
        // was, so recorded games fold as they did; the boards
        // offer it only when there is nothing left to shuffle.
        case 5:
            guard bothRevealed, topCard != nil, stock.isEmpty,
                  playableCards(seat: seat).isEmpty
            else { return false }
            consecutivePasses += 1
            turnSeat = 1 - seat
            return true
        default:
            return false
        }
    }

    /// True once both salts are in and the cards are dealt.
    /// Before that, either seat may commit or reveal in any
    /// order; after it, the fold enforces `turnSeat`.
    public var dealt: Bool { topCard != nil }
}

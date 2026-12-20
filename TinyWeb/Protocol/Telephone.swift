import Foundation

/// Drawing telephone: the party game. Each player owns a
/// book; books pass hand to hand, phrases become drawings
/// become phrases. There is no winner — when every book
/// has been through every hand it comes home, and the
/// books are the fun.
public enum Telephone {
    public static let minPlayers = 3
    /// The box seats at most 6 players at any game table.
    public static let maxPlayers = 6
    public static let maxPhraseLength = 140

    /// A phrase's length as every phone counts it: an emoji
    /// joined from several characters counts as all of them.
    public static func phraseLength(_ text: String) -> Int { text.unicodeScalars.count }

    // Payloads (every entry is a "move" record):
    //   [1] + UTF-8 phrase        a phrase entry
    //   [2] + 32-byte blob id     a drawing (PNG in the blob store)
    public static func encodePhrase(_ text: String) -> Data {
        var d = Data([1])
        d.append(Data(text.utf8))
        return d
    }
    public static func encodeDrawing(blobId: Data) -> Data {
        var d = Data([2])
        d.append(blobId)
        return d
    }
}

/// One entry in a book: who made it, and what it is.
public struct TelephoneEntry: Equatable {
    public var seat: Int
    public var isDrawing: Bool
    public var text: String?       // phrases
    public var blobIdHex: String?  // drawings

    public init(seat: Int, isDrawing: Bool, text: String?, blobIdHex: String?) {
        self.seat = seat
        self.isDrawing = isDrawing
        self.text = text
        self.blobIdHex = blobIdHex
    }
}

/// The folded books. In round r, book b sits with seat
/// (b + r) mod N, where r is how many entries the book
/// already has — so the holder of every book is always
/// determined, entries can land in any order, and each
/// (book, round) has exactly one rightful author.
public struct TelephoneState: Equatable {
    public var playerCount: Int
    public var books: [[TelephoneEntry]]

    public init(playerCount: Int) {
        self.playerCount = playerCount
        self.books = Array(repeating: [], count: max(0, playerCount))
    }

    public var isComplete: Bool {
        playerCount >= Telephone.minPlayers
            && books.allSatisfy { $0.count >= playerCount }
    }

    /// The book waiting in `seat`'s hands, if any: the
    /// lowest-indexed unfinished book whose next entry is
    /// theirs to make. Deterministic, so the phone showing
    /// the book and the fold crediting the entry agree.
    public func bookInHand(seat: Int) -> Int? {
        guard playerCount >= Telephone.minPlayers,
              playerCount <= Telephone.maxPlayers else { return nil }
        for b in books.indices where books[b].count < playerCount {
            if (b + books[b].count) % playerCount == seat { return b }
        }
        return nil
    }

    /// Books alternate phrase, drawing, phrase… — round 0
    /// is always a phrase.
    public func expectedIsDrawing(book: Int) -> Bool {
        books[book].count % 2 == 1
    }

    /// Apply one entry payload from `seat`. Returns false
    /// when it is not their book, not the right kind for
    /// the round, or malformed (the fold skips it).
    @discardableResult
    public mutating func apply(payload: Data, seat: Int) -> Bool {
        guard playerCount >= Telephone.minPlayers,
              playerCount <= Telephone.maxPlayers,
              seat >= 0, seat < playerCount,
              let book = bookInHand(seat: seat) else { return false }
        let wantDrawing = expectedIsDrawing(book: book)
        let bytes = [UInt8](payload)
        guard let action = bytes.first else { return false }
        switch action {
        case 1:
            guard !wantDrawing else { return false }
            let textData = payload.subdata(in: 1..<payload.count)
            guard let text = String(data: textData, encoding: .utf8),
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  Telephone.phraseLength(text) <= Telephone.maxPhraseLength else { return false }
            books[book].append(TelephoneEntry(
                seat: seat, isDrawing: false, text: text, blobIdHex: nil))
            return true
        case 2:
            guard wantDrawing, payload.count == 33 else { return false }
            let blob = payload.subdata(in: 1..<33)
            books[book].append(TelephoneEntry(
                seat: seat, isDrawing: true, text: nil, blobIdHex: blob.twHex))
            return true
        default:
            return false
        }
    }
}

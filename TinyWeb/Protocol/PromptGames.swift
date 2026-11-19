import Foundation

/// The prompt games — pictionary and charades share one
/// engine, mirroring the Android wire module. Each turn
/// one player performs the prompt (draws it, or acts it
/// on the lobby video) and the others guess in writing.
/// The prompt comes from the built-in pack by the derived
/// stream; every phone can derive it (the family-box
/// trust model) and guessers' screens simply never show
/// it. First right guess: guesser 50, performer 25.
public enum PromptGame {
    public static let turnsPerPlayer = 2
    public static let minPlayers = 3
    public static let maxPlayers = 6
    public static let guesserPoints = 50
    public static let performerPoints = 25

    public static let actionDrawing = 1
    public static let actionGuess = 2
    public static let actionGiveUp = 3

    public static func encodeDrawing(turn: Int, blobId: Data) -> Data {
        var data = Data([UInt8(actionDrawing), UInt8(turn)])
        data.append(blobId)
        return data
    }

    public static func encodeGuess(turn: Int, text: String) -> Data {
        var data = Data([UInt8(actionGuess), UInt8(turn)])
        data.append(Data(text.utf8))
        return data
    }

    public static func encodeGiveUp(turn: Int) -> Data {
        Data([UInt8(actionGiveUp), UInt8(turn)])
    }

    /// Guess matching: case and spacing do not matter.
    public static func normalize(_ text: String) -> String {
        text.lowercased()
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
    }
}

/// The folded state of one pictionary or charades game.
public struct PromptGameState: Equatable {
    /// This game's prompts, in turn order.
    public var prompts: [String]
    /// The turn being played; == prompts.count when over.
    public var turn: Int
    /// Running scores per seat.
    public var scores: [Int]
    /// Pictionary: the current turn's latest canvas, a
    /// blob id hex. Nil for charades and before the
    /// performer posts a first canvas.
    public var drawingBlobIdHex: String?
    /// This turn's wrong guesses, in order.
    public var turnGuesses: [(seat: Int, text: String)]

    public static func == (lhs: PromptGameState, rhs: PromptGameState) -> Bool {
        lhs.prompts == rhs.prompts && lhs.turn == rhs.turn
            && lhs.scores == rhs.scores
            && lhs.drawingBlobIdHex == rhs.drawingBlobIdHex
            && lhs.turnGuesses.count == rhs.turnGuesses.count
            && zip(lhs.turnGuesses, rhs.turnGuesses)
                .allSatisfy { $0.seat == $1.seat && $0.text == $1.text }
    }

    public init(playerCount: Int, prompts: [String]) {
        self.prompts = prompts
        self.turn = 0
        self.scores = Array(repeating: 0, count: playerCount)
        self.drawingBlobIdHex = nil
        self.turnGuesses = []
    }

    public var isOver: Bool { turn >= prompts.count }

    public var performerSeat: Int {
        guard !scores.isEmpty else { return 0 }
        return turn % scores.count
    }

    public var currentPrompt: String? {
        isOver ? nil : prompts[turn]
    }

    /// The winning seat when the game is over and the top
    /// score is unique; nil for a tie (a draw) or mid-game.
    public var winnerSeat: Int? {
        guard isOver, let top = scores.max() else { return nil }
        let leaders = scores.indices.filter { scores[$0] == top }
        return leaders.count == 1 ? leaders[0] : nil
    }

    private mutating func advanceTurn() {
        turn += 1
        drawingBlobIdHex = nil
        turnGuesses = []
    }

    /// Apply one move record. Returns true when the record
    /// counted (the fold then notes the actor). [drawings]
    /// is true for pictionary, false for charades.
    public mutating func apply(payload: Data, seat: Int, drawings: Bool) -> Bool {
        guard !isOver, seat >= 0, seat < scores.count,
              let action = payload.first.map({ Int($0) }) else { return false }
        let bytes = [UInt8](payload)
        guard bytes.count >= 2, Int(bytes[1]) == turn else { return false }
        switch action {
        case PromptGame.actionDrawing:
            guard drawings, seat == performerSeat, bytes.count == 34 else { return false }
            drawingBlobIdHex = payload.subdata(in: 2..<34).twHex
            return true
        case PromptGame.actionGuess:
            guard seat != performerSeat, bytes.count > 2 else { return false }
            guard let text = String(data: payload.subdata(in: 2..<payload.count), encoding: .utf8),
                  !PromptGame.normalize(text).isEmpty,
                  let prompt = currentPrompt else { return false }
            if PromptGame.normalize(text) == PromptGame.normalize(prompt) {
                scores[seat] += PromptGame.guesserPoints
                scores[performerSeat] += PromptGame.performerPoints
                advanceTurn()
            } else {
                turnGuesses.append((seat: seat, text: text))
            }
            return true
        case PromptGame.actionGiveUp:
            guard seat == performerSeat, bytes.count == 2 else { return false }
            advanceTurn()
            return true
        default:
            return false
        }
    }
}

import Foundation

/// Trivia night rules, mirroring the Android wire module.
/// Ten questions from the built-in pack, picked by the
/// derived stream so every phone asks the same questions
/// in the same order. A round closes when everyone has
/// answered, or when anyone closes it at least 30 seconds
/// after it opened. Correct is 100; the first correct
/// answer of the round earns 50 more.
public enum Trivia {
    public static let questionCount = 10
    public static let closeAfterSeconds: UInt64 = 30

    public static let actionAnswer = 1
    public static let actionClose = 3

    public static func encodeAnswer(round: Int, choice: Int) -> Data {
        Data([UInt8(actionAnswer), UInt8(round), UInt8(choice)])
    }

    public static func encodeClose(round: Int) -> Data {
        Data([UInt8(actionClose), UInt8(round)])
    }
}

/// The folded state of one trivia game.
public struct TriviaState: Equatable {
    /// Pack indexes of this game's questions, in order.
    public var questionIndices: [Int]
    /// The round being played; == questionCount when over.
    public var round: Int
    /// Choices per round per seat; -1 = no answer yet.
    public var answers: [[Int]]
    /// Running scores per seat.
    public var scores: [Int]
    /// When the current round opened (a record's time).
    public var roundOpenedAt: UInt64
    /// Whether each round has seen its first correct answer.
    public var firstCorrectTaken: [Bool]

    public init(playerCount: Int, questionIndices: [Int], openedAt: UInt64) {
        self.questionIndices = questionIndices
        self.round = 0
        self.answers = Array(
            repeating: Array(repeating: -1, count: playerCount),
            count: questionIndices.count)
        self.scores = Array(repeating: 0, count: playerCount)
        self.roundOpenedAt = openedAt
        self.firstCorrectTaken = Array(repeating: false, count: questionIndices.count)
    }

    public var isOver: Bool { round >= questionIndices.count }

    public var currentQuestion: TriviaQuestion? {
        guard !isOver else { return nil }
        return LivePack.trivia[questionIndices[round]]
    }

    public var answeredCount: Int {
        guard !isOver else { return 0 }
        return answers[round].filter { $0 >= 0 }.count
    }

    /// The winning seat when the game is over and the top
    /// score is unique; nil for a tie (a draw) or mid-game.
    public var winnerSeat: Int? {
        guard isOver, let top = scores.max() else { return nil }
        let leaders = scores.indices.filter { scores[$0] == top }
        return leaders.count == 1 ? leaders[0] : nil
    }

    /// Apply one move record. Returns true when the record
    /// counted (the fold then notes the actor).
    public mutating func apply(payload: Data, seat: Int, createdAt: UInt64) -> Bool {
        guard !isOver, seat >= 0, seat < scores.count,
              let action = payload.first.map({ Int($0) }) else { return false }
        let bytes = [UInt8](payload)
        switch action {
        case Trivia.actionAnswer:
            guard bytes.count == 3, Int(bytes[1]) == round else { return false }
            let choice = Int(bytes[2])
            guard choice < 4, answers[round][seat] == -1,
                  let question = currentQuestion else { return false }
            answers[round][seat] = choice
            if choice == question.answer {
                scores[seat] += 100
                if !firstCorrectTaken[round] {
                    firstCorrectTaken[round] = true
                    scores[seat] += 50
                }
            }
            if answers[round].allSatisfy({ $0 >= 0 }) {
                round += 1
                roundOpenedAt = createdAt
            }
            return true
        case Trivia.actionClose:
            guard bytes.count == 2, Int(bytes[1]) == round else { return false }
            guard createdAt >= roundOpenedAt + Trivia.closeAfterSeconds else { return false }
            round += 1
            roundOpenedAt = createdAt
            return true
        default:
            return false
        }
    }
}

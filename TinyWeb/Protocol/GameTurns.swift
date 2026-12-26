import Foundation

/// Whether a game waits for one player, by its own rules. Most games
/// have one seat to move; in some, several players act at once.
extension FoldedGame {
    public func waits(forMemberHex hex: String?) -> Bool {
        guard let hex, !finished, !gap, winnerHex == nil, decidedWinnerHex == nil, !decidedDraw,
              let seat = players.firstIndex(where: {
                  $0.caseInsensitiveCompare(hex) == .orderedSame
              }) else { return false }
        if let telephone { return telephone.bookInHand(seat: seat) != nil }
        if let trivia {
            return !trivia.isOver && trivia.answers[trivia.round][seat] == -1
        }
        if let promptGame {
            // Guessers may guess all turn long; only a first guess is
            // waited for, and only once there is a drawing to look at.
            if seat == promptGame.performerSeat {
                return gameKind != "pictionary" || promptGame.drawingBlobIdHex == nil
            }
            return gameKind == "pictionary" && promptGame.drawingBlobIdHex != nil
                && !promptGame.turnGuesses.contains { $0.seat == seat }
        }
        if let battleship, !battleship.bothCommitted { return battleship.commits[seat] == nil }
        if let crazyEights, !crazyEights.dealt {
            // The shuffle runs itself, but only while the game is open.
            if crazyEights.commits[seat] == nil { return true }
            return !crazyEights.commits.contains(nil) && crazyEights.salts[seat] == nil
        }
        // A tournament's own chain has no moves: its matches are games.
        if gameKind == "tournament" { return false }
        return seatToMove == seat
    }

    /// One seat moves at a time, so `seatToMove` names who.
    public var hasOneSeatToMove: Bool {
        telephone == nil && trivia == nil && promptGame == nil && gameKind != "tournament"
            && battleship?.bothCommitted != false && crazyEights?.dealt != false
    }
}

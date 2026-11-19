import Foundation

/// Checkers: American/English rules on the 32 dark squares,
/// byte-identical to the Android wire module. Squares are
/// numbered 0-31, row-major over the dark squares:
/// row = sq / 4; on even rows the dark columns are 1,3,5,7
/// and on odd rows 0,2,4,6. Seat 0 sits at the bottom
/// (rows 5-7, moves toward row 0) and moves first; seat 1
/// sits at the top (rows 0-2, moves toward row 7).
///
/// Rules: men move one diagonal step forward and capture by
/// jumping diagonally forward; kings move and capture one
/// diagonal step in any direction (no flying kings). Captures
/// are forced, a jump sequence must be completed in one move
/// (any maximal path may be chosen), and a man that reaches
/// the far rank is crowned and the turn ends at once — even
/// mid-jump. A move is the piece's whole path: from-square
/// first, then each landing square, which is exactly the
/// payload a "move" game record carries.
public enum Checkers {
    public static let empty = 0
    public static let seat0Man = 1
    public static let seat0King = 2
    public static let seat1Man = 3
    public static let seat1King = 4

    public static func seatOf(_ piece: Int) -> Int {
        switch piece {
        case seat0Man, seat0King: return 0
        case seat1Man, seat1King: return 1
        default: return -1
        }
    }

    public static func isKing(_ piece: Int) -> Bool {
        piece == seat0King || piece == seat1King
    }

    public static func rowOf(_ sq: Int) -> Int { sq / 4 }

    public static func colOf(_ sq: Int) -> Int {
        (sq % 4) * 2 + (rowOf(sq) % 2 == 0 ? 1 : 0)
    }

    /// The dark square at (row, col), or -1 for a light square
    /// or off the board.
    public static func squareAt(row: Int, col: Int) -> Int {
        guard (0...7).contains(row), (0...7).contains(col) else { return -1 }
        if (row + col) % 2 == 0 { return -1 }
        return row * 4 + (row % 2 == 0 ? (col - 1) / 2 : col / 2)
    }

    public static func initialBoard() -> [Int] {
        var board = [Int](repeating: empty, count: 32)
        for sq in 0...11 { board[sq] = seat1Man }
        for sq in 20...31 { board[sq] = seat0Man }
        return board
    }

    private static func dirsFor(_ piece: Int) -> [(Int, Int)] {
        if isKing(piece) { return [(-1, -1), (-1, 1), (1, -1), (1, 1)] }
        if seatOf(piece) == 0 { return [(-1, -1), (-1, 1)] }
        return [(1, -1), (1, 1)]
    }

    private static func crownedPiece(_ piece: Int) -> Int {
        seatOf(piece) == 0 ? seat0King : seat1King
    }

    /// Every maximal capture path for the piece on `sq`
    /// (empty when it has no capture).
    private static func capturePaths(board: [Int], sq: Int, piece: Int) -> [[Int]] {
        let seat = seatOf(piece)
        var out: [[Int]] = []
        for (dr, dc) in dirsFor(piece) {
            let mid = squareAt(row: rowOf(sq) + dr, col: colOf(sq) + dc)
            let land = squareAt(row: rowOf(sq) + 2 * dr, col: colOf(sq) + 2 * dc)
            if mid < 0 || land < 0 { continue }
            if seatOf(board[mid]) != 1 - seat || board[land] != empty { continue }
            var next = board
            next[sq] = empty
            next[mid] = empty
            let crowned = !isKing(piece) && (rowOf(land) == 0 || rowOf(land) == 7)
            next[land] = crowned ? crownedPiece(piece) : piece
            if crowned {
                out.append([sq, land])
            } else {
                let rest = capturePaths(board: next, sq: land, piece: piece)
                if rest.isEmpty {
                    out.append([sq, land])
                } else {
                    for r in rest { out.append([sq] + r) }
                }
            }
        }
        return out
    }

    /// All legal moves for `seat`: captures only, when any
    /// capture exists (forced capture). Each move is a full
    /// path.
    public static func legalMoves(board: [Int], seat: Int) -> [[Int]] {
        var captures: [[Int]] = []
        for sq in 0...31 {
            let piece = board[sq]
            if seatOf(piece) == seat {
                captures += capturePaths(board: board, sq: sq, piece: piece)
            }
        }
        if !captures.isEmpty { return captures }
        var quiet: [[Int]] = []
        for sq in 0...31 {
            let piece = board[sq]
            if seatOf(piece) != seat { continue }
            for (dr, dc) in dirsFor(piece) {
                let to = squareAt(row: rowOf(sq) + dr, col: colOf(sq) + dc)
                if to >= 0 && board[to] == empty {
                    quiet.append([sq, to])
                }
            }
        }
        return quiet
    }

    /// Apply a legal move path: jumped pieces are removed, a
    /// man reaching the far rank is crowned.
    public static func applyMove(board: [Int], path: [Int]) -> [Int] {
        precondition(path.count >= 2, "a move path has at least a from and a to square")
        var next = board
        var piece = next[path[0]]
        next[path[0]] = empty
        for i in 1..<path.count {
            let from = path[i - 1]
            let to = path[i]
            if abs(rowOf(to) - rowOf(from)) == 2 {
                let mid = squareAt(
                    row: (rowOf(to) + rowOf(from)) / 2,
                    col: (colOf(to) + colOf(from)) / 2
                )
                if mid >= 0 { next[mid] = empty }
            }
        }
        if !isKing(piece) && (rowOf(path.last!) == 0 || rowOf(path.last!) == 7) {
            piece = crownedPiece(piece)
        }
        next[path.last!] = piece
        return next
    }

    /// The seat that has won, given whose turn is next — or
    /// nil while the game is live. A side with no pieces, or
    /// no legal move on its turn, loses.
    public static func winner(board: [Int], seatToMove: Int) -> Int? {
        let has0 = board.contains { seatOf($0) == 0 }
        let has1 = board.contains { seatOf($0) == 1 }
        if !has0 { return 1 }
        if !has1 { return 0 }
        if legalMoves(board: board, seat: seatToMove).isEmpty { return 1 - seatToMove }
        return nil
    }

    /// The move-record payload: the path as one byte per square.
    public static func encodeMove(_ path: [Int]) -> Data {
        Data(path.map { UInt8($0) })
    }

    public static func decodeMove(_ bytes: Data) -> [Int] {
        bytes.map { Int($0) }
    }
}

import Foundation

/// Connect Four rules, mirroring the Android wire module:
/// drop a piece in a column, first four in a row wins.
/// Board = 42 cells, index row*7 + col, row 0 = the bottom
/// row. Pieces: 0 empty, 1 = seat 0, 2 = seat 1.
public enum ConnectFour {
    public static let empty = 0
    public static let cols = 7
    public static let rows = 6

    public static func piece(seat: Int) -> Int { seat + 1 }
    public static func seatOf(_ piece: Int) -> Int { piece - 1 }

    public static func initialBoard() -> [Int] {
        [Int](repeating: empty, count: cols * rows)
    }

    /// Columns that still have room, in order.
    public static func legalColumns(board: [Int]) -> [Int] {
        (0..<cols).filter { board[(rows - 1) * cols + $0] == empty }
    }

    /// The board after `seat` drops in `column` (assumed legal).
    public static func applyMove(board: [Int], column: Int, seat: Int) -> [Int] {
        var b = board
        for row in 0..<rows {
            let idx = row * cols + column
            if b[idx] == empty {
                b[idx] = piece(seat: seat)
                break
            }
        }
        return b
    }

    /// The seat with four in a row, if any. In a legally played
    /// game only the seat that just moved can have one.
    public static func winner(board: [Int]) -> Int? {
        // (dc, dr): across, up, both diagonals.
        for (dc, dr) in [(1, 0), (0, 1), (1, 1), (1, -1)] {
            for col in 0..<cols {
                for row in 0..<rows {
                    let p = board[row * cols + col]
                    if p == empty { continue }
                    let endCol = col + 3 * dc
                    let endRow = row + 3 * dr
                    if endCol < 0 || endCol >= cols || endRow < 0 || endRow >= rows {
                        continue
                    }
                    var all = true
                    for k in 1..<4 {
                        if board[(row + k * dr) * cols + (col + k * dc)] != p {
                            all = false
                            break
                        }
                    }
                    if all { return seatOf(p) }
                }
            }
        }
        return nil
    }

    public static func isFull(board: [Int]) -> Bool {
        legalColumns(board: board).isEmpty
    }

    // MARK: - Move encoding (record payload)

    public static func encodeMove(_ column: Int) -> Data {
        Data([UInt8(column)])
    }

    public static func decodeMove(_ bytes: Data) -> Int? {
        guard bytes.count == 1 else { return nil }
        let col = Int(bytes[bytes.startIndex])
        return col < cols ? col : nil
    }
}

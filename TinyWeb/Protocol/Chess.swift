import Foundation

/// A chess position: everything the fold needs to replay the
/// game and decide it. Squares 0–63 (rank*8 + file; rank 0 =
/// White's back rank, file 0 = a, so a1=0, e1=4, e8=60,
/// h8=63). Piece codes: 0 empty; White pawn 1, knight 2,
/// bishop 3, rook 4, queen 5, king 6; Black = kind + 8.
public struct ChessState: Equatable {
    public var board: [Int]
    public var seatToMove: Int // 0 = White, 1 = Black
    public var castling: Int // rights bitmask: 1 K, 2 Q, 4 k, 8 q
    public var enPassant: Int // square a pawn may capture onto, -1 = none
    public var halfmove: Int // plies since the last pawn move or capture

    public init(board: [Int], seatToMove: Int, castling: Int, enPassant: Int, halfmove: Int) {
        self.board = board
        self.seatToMove = seatToMove
        self.castling = castling
        self.enPassant = enPassant
        self.halfmove = halfmove
    }

    public static var initial: ChessState {
        var b = [Int](repeating: 0, count: 64)
        let back = [4, 2, 3, 5, 6, 3, 2, 4] // R N B Q K B N R
        for f in 0..<8 {
            b[f] = back[f] // White back rank
            b[8 + f] = Chess.pawn // White pawns
            b[48 + f] = Chess.pawn + 8 // Black pawns
            b[56 + f] = back[f] + 8 // Black back rank
        }
        return ChessState(board: b, seatToMove: 0, castling: 15, enPassant: -1, halfmove: 0)
    }

    /// Repetition key: pieces, turn, castling, en passant.
    public func positionKey() -> String {
        board.map(String.init).joined(separator: ",")
            + "|\(seatToMove)|\(castling)|\(enPassant)"
    }
}

/// Chess rules, mirroring the Android wire module exactly:
/// full legal move generation (castling, en passant,
/// promotion), check/checkmate/stalemate, insufficient
/// material, and the draw counters the fold tracks.
public enum Chess {
    public static let empty = 0
    public static let pawn = 1
    public static let knight = 2
    public static let bishop = 3
    public static let rook = 4
    public static let queen = 5
    public static let king = 6

    public struct Move: Equatable {
        public var from: Int
        public var to: Int
        public var promo: Int // 0, or the kind promoted to

        public init(from: Int, to: Int, promo: Int = 0) {
            self.from = from
            self.to = to
            self.promo = promo
        }
    }

    public enum Outcome: Equatable {
        case ongoing
        case checkmate(winnerSeat: Int)
        case draw
    }

    public static func seatOf(_ piece: Int) -> Int {
        piece == 0 ? -1 : (piece < 8 ? 0 : 1)
    }

    public static func kindOf(_ piece: Int) -> Int { piece & 7 }

    public static func makePiece(seat: Int, kind: Int) -> Int {
        seat == 0 ? kind : kind + 8
    }

    public static func fileOf(_ sq: Int) -> Int { sq & 7 }
    public static func rankOf(_ sq: Int) -> Int { sq >> 3 }
    public static func squareAt(file: Int, rank: Int) -> Int { rank * 8 + file }

    // MARK: - Attack detection

    public static func isAttacked(board: [Int], square: Int, bySeat: Int) -> Bool {
        let f = fileOf(square), r = rankOf(square)
        // Pawns attack from one rank behind their target.
        let pawnPiece = makePiece(seat: bySeat, kind: pawn)
        let pr = bySeat == 0 ? r - 1 : r + 1
        if pr >= 0 && pr < 8 {
            for df in [-1, 1] {
                let pf = f + df
                if pf >= 0 && pf < 8 && board[squareAt(file: pf, rank: pr)] == pawnPiece {
                    return true
                }
            }
        }
        let knightPiece = makePiece(seat: bySeat, kind: knight)
        for (df, dr) in [(1, 2), (2, 1), (-1, 2), (-2, 1), (1, -2), (2, -1), (-1, -2), (-2, -1)] {
            let nf = f + df, nr = r + dr
            if nf >= 0 && nf < 8 && nr >= 0 && nr < 8
                && board[squareAt(file: nf, rank: nr)] == knightPiece {
                return true
            }
        }
        let kingPiece = makePiece(seat: bySeat, kind: king)
        for df in -1...1 {
            for dr in -1...1 where df != 0 || dr != 0 {
                let nf = f + df, nr = r + dr
                if nf >= 0 && nf < 8 && nr >= 0 && nr < 8
                    && board[squareAt(file: nf, rank: nr)] == kingPiece {
                    return true
                }
            }
        }
        let bishopPiece = makePiece(seat: bySeat, kind: bishop)
        let rookPiece = makePiece(seat: bySeat, kind: rook)
        let queenPiece = makePiece(seat: bySeat, kind: queen)
        for (df, dr) in [(1, 1), (1, -1), (-1, 1), (-1, -1)] {
            if rayAttacks(board: board, from: square, df: df, dr: dr, pieces: [bishopPiece, queenPiece]) {
                return true
            }
        }
        for (df, dr) in [(1, 0), (-1, 0), (0, 1), (0, -1)] {
            if rayAttacks(board: board, from: square, df: df, dr: dr, pieces: [rookPiece, queenPiece]) {
                return true
            }
        }
        return false
    }

    private static func rayAttacks(
        board: [Int], from: Int, df: Int, dr: Int, pieces: [Int]
    ) -> Bool {
        var f = fileOf(from) + df, r = rankOf(from) + dr
        while f >= 0 && f < 8 && r >= 0 && r < 8 {
            let p = board[squareAt(file: f, rank: r)]
            if p != 0 { return pieces.contains(p) }
            f += df
            r += dr
        }
        return false
    }

    public static func isInCheck(board: [Int], seat: Int) -> Bool {
        let kingPiece = makePiece(seat: seat, kind: king)
        guard let ksq = board.firstIndex(of: kingPiece) else { return false }
        return isAttacked(board: board, square: ksq, bySeat: 1 - seat)
    }

    // MARK: - Move generation

    private static func addStep(
        _ moves: inout [Move], board: [Int], seat: Int, from: Int, f: Int, r: Int
    ) {
        guard f >= 0 && f < 8 && r >= 0 && r < 8 else { return }
        let to = squareAt(file: f, rank: r)
        if board[to] == 0 || seatOf(board[to]) == 1 - seat {
            moves.append(Move(from: from, to: to))
        }
    }

    private static func addPawnMove(
        _ moves: inout [Move], from: Int, to: Int, promoRank: Int
    ) {
        if rankOf(to) == promoRank {
            for kind in [queen, rook, bishop, knight] {
                moves.append(Move(from: from, to: to, promo: kind))
            }
        } else {
            moves.append(Move(from: from, to: to))
        }
    }

    private static func addCastling(
        _ moves: inout [Move], state: ChessState, seat: Int, from: Int
    ) {
        let board = state.board
        let home = seat == 0 ? 0 : 7
        guard from == squareAt(file: 4, rank: home) else { return }
        let enemy = 1 - seat
        if isAttacked(board: board, square: from, bySeat: enemy) { return }
        let rookPiece = makePiece(seat: seat, kind: rook)
        let ksBit = seat == 0 ? 1 : 4
        let qsBit = seat == 0 ? 2 : 8
        if state.castling & ksBit != 0,
           board[squareAt(file: 5, rank: home)] == 0,
           board[squareAt(file: 6, rank: home)] == 0,
           board[squareAt(file: 7, rank: home)] == rookPiece,
           !isAttacked(board: board, square: squareAt(file: 5, rank: home), bySeat: enemy),
           !isAttacked(board: board, square: squareAt(file: 6, rank: home), bySeat: enemy) {
            moves.append(Move(from: from, to: squareAt(file: 6, rank: home)))
        }
        if state.castling & qsBit != 0,
           board[squareAt(file: 3, rank: home)] == 0,
           board[squareAt(file: 2, rank: home)] == 0,
           board[squareAt(file: 1, rank: home)] == 0,
           board[squareAt(file: 0, rank: home)] == rookPiece,
           !isAttacked(board: board, square: squareAt(file: 3, rank: home), bySeat: enemy),
           !isAttacked(board: board, square: squareAt(file: 2, rank: home), bySeat: enemy) {
            moves.append(Move(from: from, to: squareAt(file: 2, rank: home)))
        }
    }

    public static func pseudoMoves(state: ChessState, seat: Int) -> [Move] {
        var moves: [Move] = []
        let board = state.board
        let dir = seat == 0 ? 1 : -1
        let startRank = seat == 0 ? 1 : 6
        let lastRank = seat == 0 ? 7 : 0
        for sq in 0..<64 where seatOf(board[sq]) == seat {
            let kind = kindOf(board[sq])
            let f = fileOf(sq), r = rankOf(sq)
            switch kind {
            case pawn:
                let oneR = r + dir
                guard oneR >= 0 && oneR < 8 else { continue }
                let one = squareAt(file: f, rank: oneR)
                if board[one] == 0 {
                    addPawnMove(&moves, from: sq, to: one, promoRank: lastRank)
                    if r == startRank {
                        let two = squareAt(file: f, rank: r + 2 * dir)
                        if board[two] == 0 {
                            moves.append(Move(from: sq, to: two))
                        }
                    }
                }
                for df in [-1, 1] {
                    let cf = f + df
                    guard cf >= 0 && cf < 8 else { continue }
                    let cap = squareAt(file: cf, rank: oneR)
                    if seatOf(board[cap]) == 1 - seat {
                        addPawnMove(&moves, from: sq, to: cap, promoRank: lastRank)
                    } else if cap == state.enPassant,
                              board[squareAt(file: cf, rank: r)]
                                == makePiece(seat: 1 - seat, kind: pawn) {
                        moves.append(Move(from: sq, to: cap))
                    }
                }
            case knight:
                for (df, dr) in [(1, 2), (2, 1), (-1, 2), (-2, 1), (1, -2), (2, -1), (-1, -2), (-2, -1)] {
                    addStep(&moves, board: board, seat: seat, from: sq, f: f + df, r: r + dr)
                }
            case king:
                for df in -1...1 {
                    for dr in -1...1 where df != 0 || dr != 0 {
                        addStep(&moves, board: board, seat: seat, from: sq, f: f + df, r: r + dr)
                    }
                }
                addCastling(&moves, state: state, seat: seat, from: sq)
            case bishop, rook, queen:
                var dirs: [(Int, Int)] = []
                if kind != rook { dirs += [(1, 1), (1, -1), (-1, 1), (-1, -1)] }
                if kind != bishop { dirs += [(1, 0), (-1, 0), (0, 1), (0, -1)] }
                for (df, dr) in dirs {
                    var nf = f + df, nr = r + dr
                    while nf >= 0 && nf < 8 && nr >= 0 && nr < 8 {
                        let to = squareAt(file: nf, rank: nr)
                        if board[to] == 0 {
                            moves.append(Move(from: sq, to: to))
                        } else {
                            if seatOf(board[to]) == 1 - seat {
                                moves.append(Move(from: sq, to: to))
                            }
                            break
                        }
                        nf += df
                        nr += dr
                    }
                }
            default:
                break
            }
        }
        return moves
    }

    /// Fully legal moves for the side to move: pseudo-legal
    /// moves that leave their own king safe.
    public static func legalMoves(state: ChessState) -> [Move] {
        let seat = state.seatToMove
        return pseudoMoves(state: state, seat: seat).filter {
            !isInCheck(board: apply(state: state, move: $0).board, seat: seat)
        }
    }

    /// Legal moves starting from one square (the board UI).
    public static func legalMoves(state: ChessState, from: Int) -> [Move] {
        legalMoves(state: state).filter { $0.from == from }
    }

    // MARK: - Applying moves

    public static func apply(state: ChessState, move: Move) -> ChessState {
        var s = state
        let piece = s.board[move.from]
        let seat = seatOf(piece)
        let kind = kindOf(piece)
        var isCapture = s.board[move.to] != 0
        // En passant: the captured pawn stands beside the mover.
        if kind == pawn && move.to == state.enPassant && !isCapture
            && fileOf(move.from) != fileOf(move.to) {
            let capSq = squareAt(file: fileOf(move.to), rank: rankOf(move.from))
            s.board[capSq] = 0
            isCapture = true
        }
        s.board[move.from] = 0
        s.board[move.to] = move.promo != 0
            ? makePiece(seat: seat, kind: move.promo)
            : piece
        // Castling: the rook hops over the king.
        if kind == king && abs(fileOf(move.to) - fileOf(move.from)) == 2 {
            let rank = rankOf(move.from)
            if fileOf(move.to) == 6 {
                s.board[squareAt(file: 5, rank: rank)] = s.board[squareAt(file: 7, rank: rank)]
                s.board[squareAt(file: 7, rank: rank)] = 0
            } else {
                s.board[squareAt(file: 3, rank: rank)] = s.board[squareAt(file: 0, rank: rank)]
                s.board[squareAt(file: 0, rank: rank)] = 0
            }
        }
        // Castling rights: lost when the king moves, when a
        // rook leaves its home square, or when one is captured
        // on it (a set right implies the rook is really there).
        var rights = s.castling
        if kind == king {
            rights &= seat == 0 ? ~3 : ~12
        }
        for (sq, bit) in [(0, 2), (7, 1), (56, 8), (63, 4)] {
            if move.from == sq || move.to == sq {
                rights &= ~bit
            }
        }
        s.castling = rights
        s.enPassant = (kind == pawn && abs(move.to - move.from) == 16)
            ? (move.from + move.to) / 2
            : -1
        s.halfmove = (kind == pawn || isCapture) ? 0 : s.halfmove + 1
        s.seatToMove = 1 - state.seatToMove
        return s
    }

    // MARK: - Deciding the game

    public static func insufficientMaterial(board: [Int]) -> Bool {
        var minors: [(seat: Int, kind: Int, color: Int)] = []
        for sq in 0..<64 {
            let p = board[sq]
            if p == 0 { continue }
            let kind = kindOf(p)
            if kind == pawn || kind == rook || kind == queen { return false }
            if kind == bishop || kind == knight {
                minors.append((seatOf(p), kind, (fileOf(sq) + rankOf(sq)) & 1))
            }
        }
        if minors.count <= 1 { return true }
        // K+B vs K+B with both bishops on the same color.
        if minors.count == 2,
           minors.allSatisfy({ $0.kind == bishop }),
           minors[0].seat != minors[1].seat,
           minors[0].color == minors[1].color {
            return true
        }
        return false
    }

    /// The position's verdict. `repetitions` is how many times
    /// this exact position (per positionKey) has occurred,
    /// including now — the fold counts as it replays.
    public static func outcome(state: ChessState, repetitions: Int) -> Outcome {
        if state.halfmove >= 100 { return .draw }
        if repetitions >= 3 { return .draw }
        if insufficientMaterial(board: state.board) { return .draw }
        if !legalMoves(state: state).isEmpty { return .ongoing }
        if isInCheck(board: state.board, seat: state.seatToMove) {
            return .checkmate(winnerSeat: 1 - state.seatToMove)
        }
        return .draw // stalemate
    }

    // MARK: - Move encoding (record payload)

    public static func encodeMove(_ move: Move) -> Data {
        var bytes: [UInt8] = [UInt8(move.from), UInt8(move.to)]
        if move.promo != 0 {
            bytes.append(UInt8(move.promo))
        }
        return Data(bytes)
    }

    public static func decodeMove(_ bytes: Data) -> Move? {
        guard bytes.count == 2 || bytes.count == 3 else { return nil }
        let from = Int(bytes[bytes.startIndex])
        let to = Int(bytes[bytes.startIndex + 1])
        let promo = bytes.count == 3 ? Int(bytes[bytes.startIndex + 2]) : 0
        guard from < 64 && to < 64 && [0, knight, bishop, rook, queen].contains(promo)
        else { return nil }
        return Move(from: from, to: to, promo: promo)
    }
}

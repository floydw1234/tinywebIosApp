import Foundation

/// Lowercase hex encode/decode mirroring `webui/src/utils/hex.ts`.
/// Used for pubkeys, codes and envelope hex on the JSON API.
public enum TinyWebHex {
    public enum HexError: Error, Equatable {
        case oddLength
        case invalidCharacter(position: Int)
    }

    public static func encode(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    public static func decode(_ hex: String) throws -> Data {
        let clean = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        guard clean.count % 2 == 0 else { throw HexError.oddLength }
        var out = Data()
        out.reserveCapacity(clean.count / 2)
        var index = clean.startIndex
        var position = 0
        while index < clean.endIndex {
            let next = clean.index(index, offsetBy: 2)
            guard let byte = UInt8(clean[index..<next], radix: 16) else {
                throw HexError.invalidCharacter(position: position)
            }
            out.append(byte)
            index = next
            position += 2
        }
        return out
    }

    /// First/last `chars` hex digits with an ellipsis, for display.
    public static func short(_ hex: String, chars: Int = 12) -> String {
        if hex.isEmpty { return "" }
        return hex.count > chars * 2 ? "\(hex.prefix(chars))…\(hex.suffix(chars))" : hex
    }
}

public extension Data {
    var twHex: String { TinyWebHex.encode(self) }
}

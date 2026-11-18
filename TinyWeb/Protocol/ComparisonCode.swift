import Foundation

/// The 6-digit code both phones show while someone joins: a
/// human comparison check (like Bluetooth pairing), not a
/// secret and not a credential. Both sides derive it here, in
/// this one shared place, from the enrollment's pairing-code
/// bytes (the 16 bytes of the hex code the pending entry
/// carries): the first 4 bytes of SHA256("TWJOIN\0" ||
/// code_bytes), read big-endian, mod 1,000,000, printed as 6
/// digits with leading zeros. The cryptographic presence
/// signature is unchanged and stays the actual proof; this
/// code only lets the two people check they are looking at
/// the same join before the parent presses Allow. The Android
/// app implements the identical derivation.
public enum ComparisonCode {
    /// Digits for the 16 pairing-code bytes, or nil when the
    /// bytes are not exactly 16 — never a guessed code.
    public static func digits(codeBytes: Data) -> String? {
        guard codeBytes.count == 16 else { return nil }
        let hash = Digests.sha256(Data("TWJOIN\0".utf8) + codeBytes)
        let value = hash.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        return String(format: "%06u", value % 1_000_000)
    }

    /// Digits for a pairing code carried as hex, or nil when it
    /// does not decode to exactly 16 bytes.
    public static func digits(forPairingCodeHex hex: String) -> String? {
        guard let bytes = try? TinyWebHex.decode(hex) else { return nil }
        return digits(codeBytes: bytes)
    }

    /// Parent side: digits for one pending entry.
    public static func digits(for pending: PendingJoiner) -> String? {
        digits(forPairingCodeHex: pending.code)
    }
}

public extension PendingJoiner {
    /// This pending entry's comparison code (parent side).
    var comparisonCode: String? { ComparisonCode.digits(for: self) }
}

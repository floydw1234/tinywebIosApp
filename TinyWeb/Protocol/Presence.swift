import CoreBluetooth
import Foundation

/// Bluetooth presence-proof joining (see SETUP_API.md
/// "POST /enroll/presence-challenge" and the presence proof under
/// "POST /enroll/approve"). Pure values and derivations live here;
/// the CoreBluetooth state machines live in
/// `PresenceAdvertiser` (joiner) and `PresenceScanner` (parent).
///
/// Connect-first design: the advertisement carries only the
/// service UUID (an iPhone peripheral cannot advertise service
/// data, and iOS may coalesce the scan-response callback that
/// would carry it). Identity is read over GATT after connecting:
/// the IDENTITY characteristic value is the 8-byte enrollment
/// token followed by the UTF-8 display name. The presence
/// transcript, digests, and server challenge/approve calls are
/// unchanged.
public enum Presence {
    /// Fixed service UUID both apps and both roles use.
    public static let serviceUUID = CBUUID(string: "8A7F544A-0001-4000-8000-4A4F494E0001")
    /// Read, identity of the joining person: 8 token bytes
    /// followed by the UTF-8 display name (see `identityValue`).
    /// Formerly the NAME characteristic; same UUID, new layout.
    public static let identityCharacteristicUUID = CBUUID(string: "8A7F544A-0002-4000-8000-4A4F494E0001")
    /// Parent writes the challenge (see `challengeWriteValue`).
    public static let challengeCharacteristicUUID = CBUUID(string: "8A7F544A-0003-4000-8000-4A4F494E0001")
    /// Joiner provides the signature here; the parent reads it.
    public static let responseCharacteristicUUID = CBUUID(string: "8A7F544A-0004-4000-8000-4A4F494E0001")

    public static let nonceSize = 32
    public static let signatureSize = 64
    /// Length of the enrollment token prefixing the identity value.
    public static let tokenSize = 8

    /// The enrollment's canonical id: the 32-byte `code_hash` —
    /// SHA256 of the normalized (trimmed, lowercased) pairing-code
    /// ASCII bytes. This is the `pairing_codes` primary key, the
    /// only enrollment identifier the node persists (the plaintext
    /// code is never stored server-side). Mirrors Rust
    /// `pairing_code_hash`.
    public static func enrollmentId(forPairingCode code: String) -> Data {
        let normalized = code.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return Digests.sha256(Data(normalized.utf8))
    }

    /// Enrollment token: the first 8 bytes of
    /// SHA256(enrollment_id). These are the exact bytes formerly
    /// placed in advertisement service data; they now travel as
    /// the prefix of the identity characteristic value, read over
    /// GATT after connecting.
    public static func token(enrollmentId: Data) -> Data {
        Digests.sha256(enrollmentId).prefix(tokenSize)
    }

    /// Enrollment token straight from a pairing code.
    public static func token(forPairingCode code: String) -> Data {
        token(enrollmentId: enrollmentId(forPairingCode: code))
    }

    /// Expected token for one pending enrollment. A
    /// hash-identified pending carries no raw code: its
    /// `codeHash` bytes are the enrollment id itself
    /// (`enrollmentId(forPairingCode:)` is SHA256 of the
    /// normalized code bytes, i.e. the code_hash), so the token
    /// is `token(enrollmentId:)` over those bytes — exactly
    /// `token(forPairingCode:)` for the same code. Otherwise the
    /// raw-code path, unchanged.
    public static func expectedToken(for pending: PendingJoiner) -> Data {
        if let codeHash = pending.codeHash,
           let hashBytes = try? TinyWebHex.decode(codeHash),
           hashBytes.count == 32 {
            return token(enrollmentId: hashBytes)
        }
        return token(forPairingCode: pending.code)
    }

    /// Identity characteristic value: token (8 bytes) followed by
    /// the UTF-8 display name. Nil when `token` is not 8 bytes.
    public static func identityValue(token: Data, displayName: String) -> Data? {
        guard token.count == tokenSize else { return nil }
        return token + Data(displayName.utf8)
    }

    /// Identity value for an enrollment id and display name.
    public static func identityValue(enrollmentId: Data, displayName: String) -> Data {
        token(enrollmentId: enrollmentId) + Data(displayName.utf8)
    }

    /// Identity value straight from a pairing code.
    public static func identityValue(forPairingCode code: String, displayName: String) -> Data {
        identityValue(enrollmentId: enrollmentId(forPairingCode: code), displayName: displayName)
    }

    /// Splits an identity value back into token and display name.
    /// Nil when the value is shorter than the token. The name is
    /// decoded lossily as UTF-8 and trimmed, as before.
    public static func parseIdentityValue(_ value: Data) -> PresenceIdentity? {
        guard value.count >= tokenSize else { return nil }
        let name = String(decoding: value.suffix(value.count - tokenSize), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return PresenceIdentity(token: value.prefix(tokenSize), displayName: name)
    }

    /// The slice of `value` a read at `offset` must return, or nil
    /// for an invalid offset (past the end). A read exactly at the
    /// end returns empty. Used by the peripheral so long values
    /// (token + a long name) survive long reads.
    public static func readSlice(_ value: Data, offset: Int) -> Data? {
        guard offset >= 0, offset <= value.count else { return nil }
        return value.subdata(in: offset..<value.count)
    }

    /// Matches an identity value read over GATT against the
    /// pending enrollments a screen is watching. When `inviteId`
    /// is given, only enrollments carrying that invite match
    /// (compared lowercased, as the server returns them). Returns
    /// the first pending enrollment whose expected token equals
    /// the identity's first 8 bytes, or nil on any mismatch.
    public static func matchPending(
        identityValue: Data, pending: [PendingJoiner], inviteId: String?
    ) -> PendingJoiner? {
        guard let identity = parseIdentityValue(identityValue) else { return nil }
        return matchPending(token: identity.token, pending: pending, inviteId: inviteId)
    }

    /// Token form of `matchPending(identityValue:pending:inviteId:)`.
    public static func matchPending(
        token: Data, pending: [PendingJoiner], inviteId: String?
    ) -> PendingJoiner? {
        guard token.count == tokenSize else { return nil }
        let wantedInvite = inviteId?.lowercased()
        return pending.first { candidate in
            if let wantedInvite, candidate.inviteId?.lowercased() != wantedInvite {
                return false
            }
            return expectedToken(for: candidate) == token
        }
    }

    /// The value the parent writes to the CHALLENGE
    /// characteristic: nonce_bytes (32) || parent_device_pubkey
    /// (32). The nonce alone cannot be signed — the presence
    /// transcript binds the parent device key, and Bluetooth is
    /// the only parent-to-joiner channel — so the key rides with
    /// the nonce in the same write.
    public static func challengeWriteValue(nonce: Data, parentDevicePubkey: Data) -> Data? {
        guard nonce.count == nonceSize, parentDevicePubkey.count == 32 else { return nil }
        return nonce + parentDevicePubkey
    }

    /// Splits a CHALLENGE write back into its two halves.
    public static func parseChallengeWrite(_ value: Data) -> (nonce: Data, parentDevicePubkey: Data)? {
        guard value.count == nonceSize + 32 else { return nil }
        return (value.prefix(nonceSize), value.suffix(32))
    }
}

/// Identity read from a joining phone over GATT: the enrollment
/// token and the display name that followed it.
public struct PresenceIdentity: Equatable {
    public var token: Data
    public var displayName: String

    public init(token: Data, displayName: String) {
        self.token = token
        self.displayName = displayName
    }
}

/// How close a nearby joiner sounds, in plain words. No numbers
/// are ever shown.
public enum RSSIBand: Equatable {
    case veryClose
    case nearby
    case weak

    /// Stronger than -60 is "Very close"; -75...-60 is "Nearby";
    /// weaker (or an unreadable reading) is the greyed band.
    public init(rssi: Int) {
        if rssi > -60, rssi < 0 {
            self = .veryClose
        } else if rssi >= -75, rssi < 0 {
            self = .nearby
        } else {
            self = .weak
        }
    }

    public var label: String {
        switch self {
        case .veryClose: return "Very close"
        case .nearby: return "Nearby"
        case .weak: return "Far"
        }
    }

    /// The weakest band is shown greyed.
    public var isWeak: Bool { self == .weak }
}

/// Bluetooth radio state, shared by both roles, in plain words.
public enum PresenceBluetoothState: Equatable {
    case unknown
    case ready
    case bluetoothOff
    case permissionDenied
    case unsupported
    case failed(String)

    /// Short plain-words label for status areas, e.g.
    /// "Bluetooth ready" or "Bluetooth is off".
    public var plainLabel: String {
        switch self {
        case .ready: return "Bluetooth ready"
        case .bluetoothOff: return "Bluetooth is off"
        case .permissionDenied: return "Bluetooth is off for TinyWeb"
        case .unsupported: return "Bluetooth not supported"
        case .unknown: return "Bluetooth starting"
        case .failed(let detail): return detail
        }
    }

    /// Line for the parent's approve screen, or nil when there is
    /// nothing to say.
    public var parentMessage: String? {
        switch self {
        case .bluetoothOff:
            return "Turn on Bluetooth to approve in person."
        case .permissionDenied:
            return "Bluetooth is off for TinyWeb. Open Settings, tap TinyWeb, and turn on Bluetooth, then come back here."
        case .unsupported:
            return "This phone cannot use Bluetooth to approve in person."
        case .failed(let detail):
            return detail
        case .unknown, .ready:
            return nil
        }
    }

    /// Line for the joiner's waiting screen, or nil when there is
    /// nothing to say.
    public var joinerMessage: String? {
        switch self {
        case .bluetoothOff:
            return "Turn on Bluetooth so a parent nearby can approve you."
        case .permissionDenied:
            return "Bluetooth is off for TinyWeb. Open Settings, tap TinyWeb, and turn on Bluetooth so a parent nearby can find you."
        case .unsupported:
            return "This phone cannot use Bluetooth to join in person. Show the code below to a parent instead."
        case .failed(let detail):
            return detail
        case .unknown, .ready:
            return nil
        }
    }
}

/// Plain-words answers for the ways a presence approval can fail
/// at the node. Nothing fails silently.
public enum PresenceFailure {
    /// Shown after a fresh challenge was already retried once.
    public static let tooLongMessage = "That took too long — try again."
    /// The node refused the joiner's signature.
    public static let notTogetherMessage =
        "The box could not confirm you were together. Try again side by side."

    /// True when fetching a fresh challenge and trying again
    /// could still work (the old challenge expired, was used,
    /// or never matched this enrollment).
    public static func isStaleChallenge(nodeMessage: String) -> Bool {
        nodeMessage.contains("Presence challenge expired")
            || nodeMessage.contains("Presence challenge already used")
            || nodeMessage.contains("No live presence challenge")
            || nodeMessage.contains("Presence nonce mismatch")
    }

    public static func isRefusedSignature(nodeMessage: String) -> Bool {
        nodeMessage.contains("Invalid presence signature")
    }

    /// The line to show for a node refusal of a presence
    /// approval, after any automatic retry. Nil when the
    /// message is not a presence failure.
    public static func message(nodeMessage: String) -> String? {
        if isRefusedSignature(nodeMessage: nodeMessage) { return notTogetherMessage }
        if isStaleChallenge(nodeMessage: nodeMessage) { return tooLongMessage }
        return nil
    }
}

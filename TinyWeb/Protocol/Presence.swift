import CoreBluetooth
import Foundation

/// Bluetooth presence-proof joining (see SETUP_API.md
/// "POST /enroll/presence-challenge" and the presence proof under
/// "POST /enroll/approve"). Pure values and derivations live here;
/// the CoreBluetooth state machines live in
/// `PresenceAdvertiser` (joiner) and `PresenceScanner` (parent).
public enum Presence {
    /// Fixed service UUID both apps and both roles use.
    public static let serviceUUID = CBUUID(string: "8A7F544A-0001-4000-8000-4A4F494E0001")
    /// Read, UTF-8 display name of the joining person.
    public static let nameCharacteristicUUID = CBUUID(string: "8A7F544A-0002-4000-8000-4A4F494E0001")
    /// Parent writes the challenge (see `challengeWriteValue`).
    public static let challengeCharacteristicUUID = CBUUID(string: "8A7F544A-0003-4000-8000-4A4F494E0001")
    /// Joiner provides the signature here; the parent reads it.
    public static let responseCharacteristicUUID = CBUUID(string: "8A7F544A-0004-4000-8000-4A4F494E0001")

    public static let nonceSize = 32
    public static let signatureSize = 64
    public static let serviceDataSize = 8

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

    /// Advertisement service-data for an enrollment: the first
    /// 8 bytes of SHA256(enrollment_id), so a parent can match a
    /// radio sighting to a pending enrollment it can see.
    public static func serviceData(enrollmentId: Data) -> Data {
        Digests.sha256(enrollmentId).prefix(serviceDataSize)
    }

    /// Advertisement service-data straight from a pairing code.
    public static func serviceData(forPairingCode code: String) -> Data {
        serviceData(enrollmentId: enrollmentId(forPairingCode: code))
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

    /// Line for the parent's approve screen, or nil when there is
    /// nothing to say.
    public var parentMessage: String? {
        switch self {
        case .bluetoothOff:
            return "Turn on Bluetooth to approve in person."
        case .permissionDenied:
            return "Bluetooth is off for TinyWeb. Open Settings, tap TinyWeb, and turn on Bluetooth, then come back here."
        case .unsupported:
            return "This phone cannot use Bluetooth to approve in person. Scan their code instead."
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

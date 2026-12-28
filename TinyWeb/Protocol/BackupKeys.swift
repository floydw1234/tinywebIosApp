import Foundation

/// Backup keys (brief BK2): every member can register one fresh
/// Ed25519 backup keypair with the family box. The backup private
/// key lives only in the member's encrypted backup file (see
/// `TinyWebBackupFile`); on a new phone it blesses that phone's
/// fresh device key so the box trusts it.
///
/// Server contract (BK1):
/// - `POST /members/backup-key` (TWREQUEST): register/replace.
/// - `GET /members/backup-key?member=<hex>`: registered state.
/// - `DELETE /members/backup-key`: remove (member themself).
/// - `POST /enroll/backup-approve` (unsigned): the backup key
///   blesses a new device key.

public enum BackupKeyError: Error, Equatable {
    /// The backup key must be a fresh keypair, not the member key.
    case backupKeyEqualsMemberKey
    case invalidBackupPubkeyLength
    case invalidMemberPubkeyLength
    case invalidDevicePubkeyLength
}

/// Body of `POST /members/backup-key`: the backup pubkey plus the
/// MEMBER key's signature over the TWBACKUPREG digest.
public struct BackupKeyRegistration: Codable, Equatable {
    public var backup_pubkey: String // hex, 32 bytes
    public var timestamp: UInt64 // unix seconds
    public var signature: String // hex, 64 bytes

    public init(backup_pubkey: String, timestamp: UInt64, signature: String) {
        self.backup_pubkey = backup_pubkey
        self.timestamp = timestamp
        self.signature = signature
    }

    /// Builds and signs a registration for `backupPubkey` with the
    /// member keypair. The backup key must differ from the member
    /// key (the box requires a fresh keypair).
    public static func make(
        member: TWSignKeyPair,
        backupPubkey: Data,
        timestamp: UInt64
    ) throws -> BackupKeyRegistration {
        guard backupPubkey.count == 32 else { throw BackupKeyError.invalidBackupPubkeyLength }
        guard member.publicKey.count == 32 else { throw BackupKeyError.invalidMemberPubkeyLength }
        guard backupPubkey != member.publicKey else { throw BackupKeyError.backupKeyEqualsMemberKey }
        let digest = try Digests.backupRegistrationDigest(
            memberPubkey: member.publicKey,
            backupPubkey: backupPubkey,
            timestamp: timestamp
        )
        let signature = try SodiumKit.signDetached(message: digest, secretKey: member.secretKey)
        return BackupKeyRegistration(
            backup_pubkey: backupPubkey.twHex,
            timestamp: timestamp,
            signature: signature.twHex
        )
    }
}

/// Registered backup-key state from `GET /members/backup-key`.
/// A missing/null `backup_pubkey` means no backup is registered.
public struct BackupKeyStatus: Codable, Equatable, CarriesCapabilities {
    public var backup_pubkey: String?
    public var updated_at: UInt64?
    public var capabilities: Capabilities?

    public init(
        backup_pubkey: String? = nil, updated_at: UInt64? = nil,
        capabilities: Capabilities? = nil
    ) {
        self.backup_pubkey = backup_pubkey
        self.updated_at = updated_at
        self.capabilities = capabilities
    }

    public var isRegistered: Bool {
        guard let backup_pubkey, !backup_pubkey.isEmpty else { return false }
        return true
    }

    private enum CodingKeys: String, CodingKey {
        case backup_pubkey, updated_at, capabilities
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        backup_pubkey = try c.decodeIfPresent(String.self, forKey: .backup_pubkey)
        updated_at = try c.decodeIfPresent(UInt64.self, forKey: .updated_at)
        capabilities = try c.decodeIfPresent(Capabilities.self, forKey: .capabilities)
    }
}

/// Body of `POST /enroll/backup-approve`: the new phone's device
/// key, blessed by the BACKUP key's signature over the
/// TWBACKUPBLESS digest. No TWREQUEST: the new phone has no
/// standing yet, the backup signature is the authorization.
public struct BackupBlessing: Codable, Equatable {
    public var member_pubkey: String // hex, 32 bytes
    public var device_pubkey: String // hex, 32 bytes
    public var device_label: String
    public var timestamp: UInt64 // unix seconds
    public var signature: String // hex, 64 bytes

    public init(
        member_pubkey: String, device_pubkey: String, device_label: String,
        timestamp: UInt64, signature: String
    ) {
        self.member_pubkey = member_pubkey
        self.device_pubkey = device_pubkey
        self.device_label = device_label
        self.timestamp = timestamp
        self.signature = signature
    }

    /// Builds and signs a blessing with the backup keypair.
    public static func make(
        memberPubkey: Data,
        devicePubkey: Data,
        deviceLabel: String,
        timestamp: UInt64,
        backup: TWSignKeyPair
    ) throws -> BackupBlessing {
        guard memberPubkey.count == 32 else { throw BackupKeyError.invalidMemberPubkeyLength }
        guard devicePubkey.count == 32 else { throw BackupKeyError.invalidDevicePubkeyLength }
        let digest = try Digests.backupBlessingDigest(
            memberPubkey: memberPubkey,
            devicePubkey: devicePubkey,
            deviceLabel: deviceLabel,
            timestamp: timestamp
        )
        let signature = try SodiumKit.signDetached(message: digest, secretKey: backup.secretKey)
        return BackupBlessing(
            member_pubkey: memberPubkey.twHex,
            device_pubkey: devicePubkey.twHex,
            device_label: deviceLabel,
            timestamp: timestamp,
            signature: signature.twHex
        )
    }
}

/// Success reply from `POST /enroll/backup-approve`. Decoded
/// tolerantly: only the success status matters to the recovery
/// flow, the keys echo what the request already carried.
public struct BackupApproveResult: Codable, Equatable {
    public var status: String?
    public var member_pubkey: String?
    public var device_pubkey: String?

    public init(status: String? = nil, member_pubkey: String? = nil, device_pubkey: String? = nil) {
        self.status = status
        self.member_pubkey = member_pubkey
        self.device_pubkey = device_pubkey
    }

    private enum CodingKeys: String, CodingKey {
        case status, member_pubkey, device_pubkey
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        status = try c.decodeIfPresent(String.self, forKey: .status)
        member_pubkey = try c.decodeIfPresent(String.self, forKey: .member_pubkey)
        device_pubkey = try c.decodeIfPresent(String.self, forKey: .device_pubkey)
    }
}

// MARK: - EnrollmentManager backup-key flows

public extension EnrollmentManager {
    /// Generates a fresh backup keypair and registers it with the
    /// box (`POST /members/backup-key`, member-signed). Returns
    /// the keypair: its private half belongs only in the encrypted
    /// backup file the caller must now have the member save.
    /// Re-registering replaces the box's record, so a backup file
    /// made for an earlier backup key stops working.
    func registerNewBackupKey() async throws -> TWSignKeyPair {
        let identity = try identity()
        let signed = client.withIdentity(identity)
        var backup = try SodiumKit.generateSignKeyPair()
        while backup.publicKey == identity.member.publicKey {
            backup = try SodiumKit.generateSignKeyPair()
        }
        let registration = try BackupKeyRegistration.make(
            member: identity.member,
            backupPubkey: backup.publicKey,
            timestamp: nowProvider()
        )
        _ = try await signed.registerBackupKey(registration)
        return backup
    }

    /// The box's registered backup-key state for our member
    /// (`GET /members/backup-key?member=`). A box with nothing
    /// registered answers with an empty state (or 404, which also
    /// reads as "none" here); other failures throw.
    func registeredBackupKey() async throws -> BackupKeyStatus {
        let identity = try identity()
        let signed = client.withIdentity(identity)
        do {
            return try await signed.getBackupKey(memberHex: identity.member.publicKey.twHex)
        } catch let error as TinyWebClientError where error.status == 404 {
            return BackupKeyStatus()
        }
    }

    /// Removes our registered backup key (`DELETE
    /// /members/backup-key`). Files already saved no
    /// longer set up a phone; they still hold the keys.
    func removeBackupKey() async throws {
        let identity = try identity()
        try await client.withIdentity(identity).deleteBackupKey()
    }

    /// Blesses a new device key with the backup key
    /// (`POST /enroll/backup-approve`, unsigned). Used by the
    /// recovery flow on a phone with no standing yet.
    func backupApprove(_ blessing: BackupBlessing) async throws -> BackupApproveResult {
        try await client.backupApprove(blessing)
    }
}

import CryptoKit
import Foundation

/// The ONE encrypted backup file a member saves (brief BK2).
///
/// File format (JSON, hex for every byte field):
/// ```
/// {
///   "kind": "tinyweb-backup",
///   "version": 1,
///   "member_pubkey": "<hex 32B>",
///   "backup_pubkey": "<hex 32B>",
///   "created_at": <unix seconds>,
///   "kdf":    {"algorithm": "PBKDF2-HMAC-SHA256",
///              "iterations": 210000, "salt": "<hex 16B>"},
///   "cipher": {"algorithm": "ChaCha20-Poly1305",
///              "nonce": "<hex 12B>",
///              "ciphertext": "<hex: encrypted bytes + 16B tag>"}
/// }
/// ```
/// The ChaCha20-Poly1305 plaintext is JSON
/// `{"member_seed": "<hex 32B>", "backup_seed": "<hex 32B>"}`
/// under a 32-byte key derived from the member's passphrase with
/// PBKDF2-HMAC-SHA256 (210,000 iterations). Only the two public
/// keys appear in the clear. Anyone with this file and the
/// passphrase can become the member — the UI says so plainly.

public enum BackupFileError: Error, Equatable {
    case emptyPassphrase
    case malformedFile(String)
    case unsupportedKind(String)
    case unsupportedVersion(Int)
    case unsupportedKDF(String)
    case unsupportedCipher(String)
    /// AEAD open failed: wrong passphrase or a damaged file.
    case decryptionFailed
    /// Decrypted keys do not match the file's public keys.
    case keyMismatch
    case invalidSeed(String)
}

public struct TinyWebBackupFile: Codable, Equatable {
    /// A file holds the member's own key and can be tried offline for as
    /// long as someone likes, so only the passphrase's length protects
    /// it. Files made with a shorter one still open.
    public static let minimumPassphrase = 12

    public static let kindValue = "tinyweb-backup"
    public static let currentVersion = 1
    public static let kdfAlgorithm = "PBKDF2-HMAC-SHA256"
    public static let cipherAlgorithm = "ChaCha20-Poly1305"
    /// PBKDF2 iterations for every newly made file (>= 200k).
    public static let defaultIterations = 210_000
    public static let saltByteCount = 16

    public struct KDF: Codable, Equatable {
        public var algorithm: String
        public var iterations: Int
        public var salt: String // hex

        public init(algorithm: String, iterations: Int, salt: String) {
            self.algorithm = algorithm
            self.iterations = iterations
            self.salt = salt
        }
    }

    public struct Cipher: Codable, Equatable {
        public var algorithm: String
        public var nonce: String // hex, 12 bytes
        public var ciphertext: String // hex, ciphertext + 16-byte tag

        public init(algorithm: String, nonce: String, ciphertext: String) {
            self.algorithm = algorithm
            self.nonce = nonce
            self.ciphertext = ciphertext
        }
    }

    public var kind: String
    public var version: Int
    public var member_pubkey: String // hex, 32 bytes
    public var backup_pubkey: String // hex, 32 bytes
    public var created_at: UInt64
    public var kdf: KDF
    public var cipher: Cipher

    public init(
        kind: String, version: Int, member_pubkey: String, backup_pubkey: String,
        created_at: UInt64, kdf: KDF, cipher: Cipher
    ) {
        self.kind = kind
        self.version = version
        self.member_pubkey = member_pubkey
        self.backup_pubkey = backup_pubkey
        self.created_at = created_at
        self.kdf = kdf
        self.cipher = cipher
    }

    private struct Plaintext: Codable, Equatable {
        var member_seed: String
        var backup_seed: String
    }

    // MARK: Make

    /// Encrypts the member + backup seeds under `passphrase`.
    /// Salt and nonce are random unless injected (tests).
    public static func make(
        member: TWSignKeyPair,
        backup: TWSignKeyPair,
        passphrase: String,
        createdAt: UInt64,
        iterations: Int = TinyWebBackupFile.defaultIterations,
        salt: Data? = nil,
        nonce: Data? = nil
    ) throws -> TinyWebBackupFile {
        guard !passphrase.isEmpty else { throw BackupFileError.emptyPassphrase }
        guard iterations > 0 else { throw BackupFileError.malformedFile("iterations") }
        let saltBytes = try salt ?? SodiumKit.randomBytes(count: saltByteCount)
        guard saltBytes.count == saltByteCount else {
            throw BackupFileError.malformedFile("salt")
        }
        let nonceBytes: Data
        if let nonce {
            guard nonce.count == 12 else { throw BackupFileError.malformedFile("nonce") }
            nonceBytes = nonce
        } else {
            nonceBytes = Data(ChaChaPoly.Nonce())
        }
        let plaintext = try JSONEncoder().encode(Plaintext(
            member_seed: member.seed.twHex,
            backup_seed: backup.seed.twHex
        ))
        let key = deriveKey(passphrase: passphrase, salt: saltBytes, iterations: iterations)
        let sealed = try ChaChaPoly.seal(
            plaintext, using: SymmetricKey(data: key),
            nonce: try ChaChaPoly.Nonce(data: nonceBytes)
        )
        var combined = sealed.ciphertext
        combined.append(sealed.tag)
        return TinyWebBackupFile(
            kind: kindValue,
            version: currentVersion,
            member_pubkey: member.publicKey.twHex,
            backup_pubkey: backup.publicKey.twHex,
            created_at: createdAt,
            kdf: KDF(algorithm: kdfAlgorithm, iterations: iterations, salt: saltBytes.twHex),
            cipher: Cipher(
                algorithm: cipherAlgorithm,
                nonce: nonceBytes.twHex,
                ciphertext: combined.twHex
            )
        )
    }

    // MARK: Open

    /// Decrypts the file with `passphrase` and returns both
    /// keypairs. Throws `decryptionFailed` for a wrong passphrase
    /// (or a damaged file) and `malformedFile`/`unsupported*` for
    /// a file that is not one of ours. The derived public keys
    /// must match the file's stated public keys.
    public func decrypt(passphrase: String) throws
        -> (member: TWSignKeyPair, backup: TWSignKeyPair)
    {
        guard !passphrase.isEmpty else { throw BackupFileError.emptyPassphrase }
        guard kind == Self.kindValue else { throw BackupFileError.unsupportedKind(kind) }
        guard version == Self.currentVersion else {
            throw BackupFileError.unsupportedVersion(version)
        }
        guard kdf.algorithm == Self.kdfAlgorithm else {
            throw BackupFileError.unsupportedKDF(kdf.algorithm)
        }
        guard cipher.algorithm == Self.cipherAlgorithm else {
            throw BackupFileError.unsupportedCipher(cipher.algorithm)
        }
        guard kdf.iterations > 0, kdf.iterations <= 10_000_000 else {
            throw BackupFileError.malformedFile("kdf.iterations")
        }
        let salt: Data
        let nonce: Data
        let combined: Data
        let memberPubkey: Data
        let backupPubkey: Data
        do {
            salt = try TinyWebHex.decode(kdf.salt)
            nonce = try TinyWebHex.decode(cipher.nonce)
            combined = try TinyWebHex.decode(cipher.ciphertext)
            memberPubkey = try TinyWebHex.decode(member_pubkey)
            backupPubkey = try TinyWebHex.decode(backup_pubkey)
        } catch {
            throw BackupFileError.malformedFile("hex field")
        }
        guard salt.count == Self.saltByteCount, nonce.count == 12,
              combined.count > 16,
              memberPubkey.count == 32, backupPubkey.count == 32 else {
            throw BackupFileError.malformedFile("field length")
        }
        let key = Self.deriveKey(passphrase: passphrase, salt: salt, iterations: kdf.iterations)
        let plaintextData: Data
        do {
            let box = try ChaChaPoly.SealedBox(
                nonce: try ChaChaPoly.Nonce(data: nonce),
                ciphertext: combined.dropLast(16),
                tag: combined.suffix(16)
            )
            plaintextData = try ChaChaPoly.open(box, using: SymmetricKey(data: key))
        } catch {
            throw BackupFileError.decryptionFailed
        }
        let plaintext: Plaintext
        do {
            plaintext = try JSONDecoder().decode(Plaintext.self, from: plaintextData)
        } catch {
            throw BackupFileError.decryptionFailed
        }
        let memberSeed: Data
        let backupSeed: Data
        do {
            memberSeed = try TinyWebHex.decode(plaintext.member_seed)
            backupSeed = try TinyWebHex.decode(plaintext.backup_seed)
        } catch {
            throw BackupFileError.decryptionFailed
        }
        guard memberSeed.count == 32 else { throw BackupFileError.invalidSeed("member_seed") }
        guard backupSeed.count == 32 else { throw BackupFileError.invalidSeed("backup_seed") }
        let member = try SodiumKit.signKeyPair(seed: memberSeed)
        let backup = try SodiumKit.signKeyPair(seed: backupSeed)
        guard member.publicKey == memberPubkey, backup.publicKey == backupPubkey else {
            throw BackupFileError.keyMismatch
        }
        return (member: member, backup: backup)
    }

    // MARK: Encoding

    /// The file as JSON data for Save to Files / the share sheet.
    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(self)
    }

    /// Parses backup-file JSON data. Throws `malformedFile` for
    /// anything that is not backup-file JSON.
    public static func decoded(from data: Data) throws -> TinyWebBackupFile {
        do {
            return try JSONDecoder().decode(TinyWebBackupFile.self, from: data)
        } catch {
            throw BackupFileError.malformedFile("not a tinyweb backup file")
        }
    }

    // MARK: PBKDF2-HMAC-SHA256

    /// PBKDF2 (RFC 2898) with HMAC-SHA256, deriving a 32-byte key.
    public static func deriveKey(passphrase: String, salt: Data, iterations: Int) -> Data {
        pbkdf2SHA256(
            password: Data(passphrase.utf8), salt: salt,
            iterations: iterations, keyLength: 32
        )
    }

    static func pbkdf2SHA256(password: Data, salt: Data, iterations: Int, keyLength: Int) -> Data {
        let key = SymmetricKey(data: password)
        var derived = Data()
        var blockIndex: UInt32 = 1
        while derived.count < keyLength {
            var first = salt
            var indexBE = blockIndex.bigEndian
            first.append(Data(bytes: &indexBE, count: 4))
            var u = Data(HMAC<SHA256>.authenticationCode(for: first, using: key))
            var block = u
            if iterations > 1 {
                for _ in 1..<iterations {
                    u = Data(HMAC<SHA256>.authenticationCode(for: u, using: key))
                    for i in block.indices { block[i] ^= u[i] }
                }
            }
            derived.append(block)
            blockIndex += 1
        }
        return Data(derived.prefix(keyLength))
    }
}

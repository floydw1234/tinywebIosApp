import Foundation
import Sodium
import Clibsodium

/// The ONLY file in the app that imports Sodium / Clibsodium.
///
/// Mirrors `webui/src/utils/encryption.ts` and the libsodium calls in
/// `webui/src/utils/keystore.ts` / `groupSession.ts` byte-for-byte.
///
/// Note on Clibsodium: the high-level `Sodium` API does not expose
/// Ed25519-to-Curve25519 conversion, nor XChaCha20-Poly1305 IETF
/// encryption under a caller-supplied nonce (its AEAD encrypt always
/// draws a random nonce, which cannot reproduce the group KAT). Those
/// two primitives are called through Clibsodium — the C library from
/// the same swift-sodium package — here and nowhere else.
public enum SodiumKitError: Error, Equatable {
    case notInitialized
    case invalidSeedLength
    case invalidPublicKeyLength
    case invalidSecretKeyLength
    case invalidSignatureLength
    case invalidNonceLength
    case invalidKeyLength
    case emptyPlaintext
    case plaintextTooLarge
    case noRecipients
    case tooManyRecipients
    case ciphertextTooLarge
    case recipientNotFound
    case recipientIndexOutOfBounds
    case boxSealFailed
    case boxOpenFailed
    case secretBoxSealFailed
    case secretBoxOpenFailed
    case aeadSealFailed
    case aeadOpenFailed
    case conversionFailed
    case keypairFailed
    case signFailed
    case randomFailed
}

/// An Ed25519 keypair derived from a 32-byte seed (libsodium
/// `crypto_sign_seed_keypair`). `secretKey` is the 64-byte
/// seed||pubkey form; only the 32-byte `seed` is ever stored.
public struct TWSignKeyPair: Equatable {
    public let publicKey: Data
    public let secretKey: Data
    public let seed: Data

    public init(publicKey: Data, secretKey: Data, seed: Data) {
        self.publicKey = publicKey
        self.secretKey = secretKey
        self.seed = seed
    }
}

/// A Curve25519 box keypair (libsodium `crypto_box_keypair`), used
/// for the ephemeral keypair in payload encryption.
public struct TWBoxKeyPair: Equatable {
    public let publicKey: Data
    public let secretKey: Data

    public init(publicKey: Data, secretKey: Data) {
        self.publicKey = publicKey
        self.secretKey = secretKey
    }
}

/// Mirror of the TS `EncryptedPayload` in encryption.ts.
public struct EncryptedPayload: Equatable {
    public var ciphertext: Data
    public var nonce: Data
    public var encryptedKeys: [Data]
    public var keyNonces: [Data]
    public var ephemeralPubkey: Data
    public var numRecipients: Int

    public init(
        ciphertext: Data,
        nonce: Data,
        encryptedKeys: [Data],
        keyNonces: [Data],
        ephemeralPubkey: Data,
        numRecipients: Int
    ) {
        self.ciphertext = ciphertext
        self.nonce = nonce
        self.encryptedKeys = encryptedKeys
        self.keyNonces = keyNonces
        self.ephemeralPubkey = ephemeralPubkey
        self.numRecipients = numRecipients
    }

    public static var empty: EncryptedPayload {
        EncryptedPayload(
            ciphertext: Data(),
            nonce: Data(),
            encryptedKeys: [],
            keyNonces: [],
            ephemeralPubkey: Data(),
            numRecipients: 0
        )
    }
}

public enum SodiumKit {
    public static let maxPlaintextSize = 2048
    public static let maxRecipients = 50
    public static let encryptedKeySize = 48

    private static let sodium = Sodium()

    /// Triggers libsodium initialization (idempotent; `Sodium()`
    /// already runs `sodium_init` once on first use).
    @discardableResult
    public static func initialize() -> Bool {
        _ = sodium
        return true
    }

    // MARK: - Random

    public static func randomBytes(count: Int) throws -> Data {
        guard let bytes = sodium.randomBytes.buf(length: count) else {
            throw SodiumKitError.randomFailed
        }
        return Data(bytes)
    }

    // MARK: - Ed25519 keypairs, sign, verify

    /// Derives the Ed25519 keypair for a 32-byte seed
    /// (`crypto_sign_seed_keypair`). Store only the seed.
    public static func signKeyPair(seed: Data) throws -> TWSignKeyPair {
        guard seed.count == 32 else { throw SodiumKitError.invalidSeedLength }
        guard let pair = sodium.sign.keyPair(seed: [UInt8](seed)) else {
            throw SodiumKitError.keypairFailed
        }
        return TWSignKeyPair(
            publicKey: Data(pair.publicKey),
            secretKey: Data(pair.secretKey),
            seed: seed
        )
    }

    /// Generates a fresh Ed25519 keypair from a random seed.
    public static func generateSignKeyPair() throws -> TWSignKeyPair {
        let seed = try randomBytes(count: 32)
        return try signKeyPair(seed: seed)
    }

    /// Generates a fresh Curve25519 box keypair (`crypto_box_keypair`).
    public static func boxKeyPair() throws -> TWBoxKeyPair {
        guard let pair = sodium.box.keyPair() else {
            throw SodiumKitError.keypairFailed
        }
        return TWBoxKeyPair(publicKey: Data(pair.publicKey), secretKey: Data(pair.secretKey))
    }

    /// Detached Ed25519 signature (`crypto_sign_detached`).
    /// `secretKey` is the 64-byte libsodium secret key.
    public static func signDetached(message: Data, secretKey: Data) throws -> Data {
        guard secretKey.count == 64 else { throw SodiumKitError.invalidSecretKeyLength }
        guard let signature = sodium.sign.signature(message: [UInt8](message), secretKey: [UInt8](secretKey)) else {
            throw SodiumKitError.signFailed
        }
        return Data(signature)
    }

    /// Verifies a detached Ed25519 signature.
    public static func verifyDetached(signature: Data, message: Data, publicKey: Data) -> Bool {
        guard publicKey.count == 32, signature.count == 64 else { return false }
        return sodium.sign.verify(
            message: [UInt8](message),
            publicKey: [UInt8](publicKey),
            signature: [UInt8](signature)
        )
    }

    // MARK: - Ed25519 -> Curve25519 conversion

    /// `crypto_sign_ed25519_pk_to_curve25519`.
    public static func curve25519PublicKey(fromEd25519PublicKey publicKey: Data) throws -> Data {
        guard publicKey.count == 32 else { throw SodiumKitError.invalidPublicKeyLength }
        var out = [UInt8](repeating: 0, count: 32)
        let edBytes = [UInt8](publicKey)
        guard crypto_sign_ed25519_pk_to_curve25519(&out, edBytes) == 0 else {
            throw SodiumKitError.conversionFailed
        }
        return Data(out)
    }

    /// `crypto_sign_ed25519_sk_to_curve25519`. `secretKey` is the
    /// 64-byte libsodium secret key (seed||pubkey).
    public static func curve25519SecretKey(fromEd25519SecretKey secretKey: Data) throws -> Data {
        guard secretKey.count == 64 else { throw SodiumKitError.invalidSecretKeyLength }
        var out = [UInt8](repeating: 0, count: 32)
        let edBytes = [UInt8](secretKey)
        guard crypto_sign_ed25519_sk_to_curve25519(&out, edBytes) == 0 else {
            throw SodiumKitError.conversionFailed
        }
        return Data(out)
    }

    // MARK: - Payload encryption (mirror of encryption.ts)

    /// Encrypts `plaintext` for multiple recipients, exactly as
    /// `encryptPayloadMulti` in encryption.ts: a random 32-byte
    /// symmetric key sealed with secretbox (XSalsa20-Poly1305,
    /// 24-byte nonce); the symmetric key wrapped per recipient with
    /// box (X25519 + XSalsa20-Poly1305, 24-byte nonce) under an
    /// ephemeral box keypair.
    ///
    /// - Parameter recipientCurve25519Pubkeys: X25519 public keys,
    ///   converted from Ed25519 (see
    ///   `curve25519PublicKey(fromEd25519PublicKey:)`), in header order.
    public static func encryptPayload(
        plaintext: Data,
        recipientCurve25519Pubkeys: [Data]
    ) throws -> EncryptedPayload {
        if plaintext.isEmpty { throw SodiumKitError.emptyPlaintext }
        if plaintext.count > maxPlaintextSize { throw SodiumKitError.plaintextTooLarge }
        if recipientCurve25519Pubkeys.isEmpty { throw SodiumKitError.noRecipients }
        if recipientCurve25519Pubkeys.count > maxRecipients { throw SodiumKitError.tooManyRecipients }
        for key in recipientCurve25519Pubkeys where key.count != 32 {
            throw SodiumKitError.invalidPublicKeyLength
        }

        let ephemeral = try boxKeyPair()
        let symmetricKey = try randomBytes(count: 32)
        let messageNonce = try randomBytes(count: 24)
        let ciphertext = try secretBoxSeal(message: plaintext, secretKey: symmetricKey, nonce: messageNonce)

        var encryptedKeys: [Data] = []
        var keyNonces: [Data] = []
        for recipientPubkey in recipientCurve25519Pubkeys {
            let keyNonce = try randomBytes(count: 24)
            let wrapped = try boxSeal(
                message: symmetricKey,
                recipientPublicKey: recipientPubkey,
                senderSecretKey: ephemeral.secretKey,
                nonce: keyNonce
            )
            encryptedKeys.append(wrapped)
            keyNonces.append(keyNonce)
        }

        return EncryptedPayload(
            ciphertext: ciphertext,
            nonce: messageNonce,
            encryptedKeys: encryptedKeys,
            keyNonces: keyNonces,
            ephemeralPubkey: ephemeral.publicKey,
            numRecipients: recipientCurve25519Pubkeys.count
        )
    }

    /// Convenience: converts Ed25519 recipient pubkeys, then encrypts.
    public static func encryptPayload(
        plaintext: Data,
        recipientEd25519Pubkeys: [Data]
    ) throws -> EncryptedPayload {
        let converted = try recipientEd25519Pubkeys.map {
            try curve25519PublicKey(fromEd25519PublicKey: $0)
        }
        return try encryptPayload(plaintext: plaintext, recipientCurve25519Pubkeys: converted)
    }

    /// Decrypts a payload addressed to us, exactly as `decryptPayload`
    /// in encryption.ts: our recipient index is found by comparing
    /// CONVERTED pubkeys in header order.
    ///
    /// - Parameter recipientCurve25519Pubkeys: X25519 public keys in
    ///   the same order as the payload's wrapped keys (converted
    ///   header recipients).
    public static func decryptPayload(
        _ payload: EncryptedPayload,
        recipientCurve25519Pubkeys: [Data],
        ourCurve25519PublicKey: Data,
        ourCurve25519SecretKey: Data
    ) throws -> Data {
        if recipientCurve25519Pubkeys.isEmpty { throw SodiumKitError.noRecipients }
        if payload.ciphertext.count > maxPlaintextSize + 16 {
            throw SodiumKitError.ciphertextTooLarge
        }
        guard ourCurve25519PublicKey.count == 32 else { throw SodiumKitError.invalidPublicKeyLength }
        guard ourCurve25519SecretKey.count == 32 else { throw SodiumKitError.invalidSecretKeyLength }

        var recipientIndex: Int? = nil
        for (index, candidate) in recipientCurve25519Pubkeys.enumerated() {
            if sodium.utils.equals([UInt8](candidate), [UInt8](ourCurve25519PublicKey)) {
                recipientIndex = index
                break
            }
        }
        guard let index = recipientIndex else { throw SodiumKitError.recipientNotFound }
        guard index < payload.encryptedKeys.count, index < payload.keyNonces.count else {
            throw SodiumKitError.recipientIndexOutOfBounds
        }

        let symmetricKey = try boxOpen(
            authenticatedCipherText: payload.encryptedKeys[index],
            senderPublicKey: payload.ephemeralPubkey,
            recipientSecretKey: ourCurve25519SecretKey,
            nonce: payload.keyNonces[index]
        )
        return try secretBoxOpen(
            authenticatedCipherText: payload.ciphertext,
            secretKey: symmetricKey,
            nonce: payload.nonce
        )
    }

    /// Convenience: converts Ed25519 keys, then decrypts. `ourKeyPair`
    /// is our Ed25519 identity keypair.
    public static func decryptPayload(
        _ payload: EncryptedPayload,
        recipientEd25519Pubkeys: [Data],
        ourKeyPair: TWSignKeyPair
    ) throws -> Data {
        let recipients = try recipientEd25519Pubkeys.map {
            try curve25519PublicKey(fromEd25519PublicKey: $0)
        }
        let ourPublic = try curve25519PublicKey(fromEd25519PublicKey: ourKeyPair.publicKey)
        let ourSecret = try curve25519SecretKey(fromEd25519SecretKey: ourKeyPair.secretKey)
        return try decryptPayload(
            payload,
            recipientCurve25519Pubkeys: recipients,
            ourCurve25519PublicKey: ourPublic,
            ourCurve25519SecretKey: ourSecret
        )
    }

    // MARK: - Single box wrap (group share root-key wrap shape)

    /// Wraps one 32-byte key to a recipient device with box under a
    /// fresh ephemeral keypair, as in groupSession.ts `wrapRootKey`.
    /// The recipient pubkey is given in Ed25519 form and converted.
    public static func wrapKey(
        _ key: Data,
        recipientEd25519PublicKey: Data
    ) throws -> (ephemeralPubkey: Data, keyNonce: Data, wrappedKey: Data) {
        let curvePublic = try curve25519PublicKey(fromEd25519PublicKey: recipientEd25519PublicKey)
        let ephemeral = try boxKeyPair()
        let keyNonce = try randomBytes(count: 24)
        let wrapped = try boxSeal(
            message: key,
            recipientPublicKey: curvePublic,
            senderSecretKey: ephemeral.secretKey,
            nonce: keyNonce
        )
        return (ephemeralPubkey: ephemeral.publicKey, keyNonce: keyNonce, wrappedKey: wrapped)
    }

    /// Reverses `wrapKey` with our Ed25519 device keypair.
    public static func unwrapKey(
        wrappedKey: Data,
        keyNonce: Data,
        ephemeralPubkey: Data,
        ourKeyPair: TWSignKeyPair
    ) throws -> Data {
        let ourSecret = try curve25519SecretKey(fromEd25519SecretKey: ourKeyPair.secretKey)
        return try boxOpen(
            authenticatedCipherText: wrappedKey,
            senderPublicKey: ephemeralPubkey,
            recipientSecretKey: ourSecret,
            nonce: keyNonce
        )
    }

    // MARK: - XChaCha20-Poly1305 IETF AEAD (group sessions)

    /// `crypto_aead_xchacha20poly1305_ietf_encrypt` with a
    /// caller-supplied 24-byte nonce. Returns ciphertext||tag
    /// (16-byte tag).
    public static func aeadSeal(
        message: Data,
        key: Data,
        nonce: Data,
        additionalData: Data
    ) throws -> Data {
        guard key.count == 32 else { throw SodiumKitError.invalidKeyLength }
        guard nonce.count == 24 else { throw SodiumKitError.invalidNonceLength }
        let messageBytes = [UInt8](message)
        let additionalBytes = [UInt8](additionalData)
        var ciphertext = [UInt8](repeating: 0, count: messageBytes.count + 16)
        var ciphertextLength: UInt64 = 0
        let result = crypto_aead_xchacha20poly1305_ietf_encrypt(
            &ciphertext,
            &ciphertextLength,
            messageBytes,
            UInt64(messageBytes.count),
            additionalBytes,
            UInt64(additionalBytes.count),
            nil,
            [UInt8](nonce),
            [UInt8](key)
        )
        guard result == 0 else { throw SodiumKitError.aeadSealFailed }
        return Data(ciphertext.prefix(Int(ciphertextLength)))
    }

    /// `crypto_aead_xchacha20poly1305_ietf_decrypt`.
    public static func aeadOpen(
        ciphertext: Data,
        key: Data,
        nonce: Data,
        additionalData: Data
    ) throws -> Data {
        guard key.count == 32 else { throw SodiumKitError.invalidKeyLength }
        guard nonce.count == 24 else { throw SodiumKitError.invalidNonceLength }
        guard ciphertext.count >= 16 else { throw SodiumKitError.aeadOpenFailed }
        let ciphertextBytes = [UInt8](ciphertext)
        let additionalBytes = [UInt8](additionalData)
        var message = [UInt8](repeating: 0, count: ciphertextBytes.count - 16)
        var messageLength: UInt64 = 0
        let result = crypto_aead_xchacha20poly1305_ietf_decrypt(
            &message,
            &messageLength,
            nil,
            ciphertextBytes,
            UInt64(ciphertextBytes.count),
            additionalBytes,
            UInt64(additionalBytes.count),
            [UInt8](nonce),
            [UInt8](key)
        )
        guard result == 0 else { throw SodiumKitError.aeadOpenFailed }
        return Data(message.prefix(Int(messageLength)))
    }

    // MARK: - secretbox / box primitives with explicit nonces

    /// `crypto_secretbox_easy` with an explicit 24-byte nonce.
    public static func secretBoxSeal(message: Data, secretKey: Data, nonce: Data) throws -> Data {
        guard secretKey.count == 32 else { throw SodiumKitError.invalidKeyLength }
        guard nonce.count == 24 else { throw SodiumKitError.invalidNonceLength }
        guard let sealed = sodium.secretBox.seal(
            message: [UInt8](message),
            secretKey: [UInt8](secretKey),
            nonce: [UInt8](nonce)
        ) else {
            throw SodiumKitError.secretBoxSealFailed
        }
        return Data(sealed)
    }

    /// `crypto_secretbox_open_easy` with an explicit 24-byte nonce.
    public static func secretBoxOpen(authenticatedCipherText: Data, secretKey: Data, nonce: Data) throws -> Data {
        guard secretKey.count == 32 else { throw SodiumKitError.invalidKeyLength }
        guard nonce.count == 24 else { throw SodiumKitError.invalidNonceLength }
        guard let opened = sodium.secretBox.open(
            authenticatedCipherText: [UInt8](authenticatedCipherText),
            secretKey: [UInt8](secretKey),
            nonce: [UInt8](nonce)
        ) else {
            throw SodiumKitError.secretBoxOpenFailed
        }
        return Data(opened)
    }

    /// `crypto_box_easy` with an explicit 24-byte nonce. Returns the
    /// authenticated ciphertext only (no nonce prefix).
    public static func boxSeal(
        message: Data,
        recipientPublicKey: Data,
        senderSecretKey: Data,
        nonce: Data
    ) throws -> Data {
        guard recipientPublicKey.count == 32 else { throw SodiumKitError.invalidPublicKeyLength }
        guard senderSecretKey.count == 32 else { throw SodiumKitError.invalidSecretKeyLength }
        guard nonce.count == 24 else { throw SodiumKitError.invalidNonceLength }
        guard let sealed = sodium.box.seal(
            message: [UInt8](message),
            recipientPublicKey: [UInt8](recipientPublicKey),
            senderSecretKey: [UInt8](senderSecretKey),
            nonce: [UInt8](nonce)
        ) else {
            throw SodiumKitError.boxSealFailed
        }
        return Data(sealed)
    }

    /// `crypto_box_open_easy` with an explicit 24-byte nonce.
    public static func boxOpen(
        authenticatedCipherText: Data,
        senderPublicKey: Data,
        recipientSecretKey: Data,
        nonce: Data
    ) throws -> Data {
        guard senderPublicKey.count == 32 else { throw SodiumKitError.invalidPublicKeyLength }
        guard recipientSecretKey.count == 32 else { throw SodiumKitError.invalidSecretKeyLength }
        guard nonce.count == 24 else { throw SodiumKitError.invalidNonceLength }
        guard let opened = sodium.box.open(
            authenticatedCipherText: [UInt8](authenticatedCipherText),
            senderPublicKey: [UInt8](senderPublicKey),
            recipientSecretKey: [UInt8](recipientSecretKey),
            nonce: [UInt8](nonce)
        ) else {
            throw SodiumKitError.boxOpenFailed
        }
        return Data(opened)
    }
}

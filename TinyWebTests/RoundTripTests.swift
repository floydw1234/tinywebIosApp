import XCTest
import CryptoKit
@testable import TinyWeb

final class RoundTripTests: XCTestCase {

    override func setUp() {
        super.setUp()
        SodiumKit.initialize()
    }

    // MARK: - Protobuf Message round trip

    func testMessageRoundTrip() throws {
        let sender = twFill(0x01, 32)
        let recipientA = twFill(0x02, 32)
        let recipientB = twFill(0x03, 32)
        let message = Message(
            header: MessageHeader(
                version: 1,
                timestamp: 1_700_000_000,
                senderPubkey: sender,
                recipientsPubkey: [recipientA, recipientB],
                groupId: twFill(0x04, 16)
            ),
            payloadNonce: twFill(0x05, 24),
            ephemeralPubkey: twFill(0x06, 32),
            payloadCiphertext: Data("ciphertext-bytes".utf8),
            keywraps: [
                KeyWrap(recipientPubkey: recipientA, keyNonce: twFill(0x07, 24), wrappedKey: twFill(0x08, 48)),
                KeyWrap(recipientPubkey: recipientB, keyNonce: twFill(0x09, 24), wrappedKey: twFill(0x0A, 48)),
            ],
            signature: twFill(0x0B, 64),
            sessionId: Data(),
            messageIndex: 0
        )

        let decoded = try Message(decoding: message.encoded())
        XCTAssertEqual(decoded, message)
        XCTAssertEqual(decoded.header.groupId, twFill(0x04, 16))

        let list = MessageList(messages: [message], totalCount: 1)
        let decodedList = try MessageList(decoding: list.encoded())
        XCTAssertEqual(decodedList, list)
    }

    func testMessageFromEncryptedPayloadAlignsKeywraps() throws {
        let alice = try SodiumKit.signKeyPair(seed: twFill(0x21, 32))
        let bob = try SodiumKit.signKeyPair(seed: twFill(0x22, 32))
        let payload = try SodiumKit.encryptPayload(
            plaintext: Data("hello".utf8),
            recipientEd25519Pubkeys: [alice.publicKey, bob.publicKey]
        )
        let header = MessageHeader(
            version: 1,
            timestamp: 1_700_000_000,
            senderPubkey: alice.publicKey,
            recipientsPubkey: [alice.publicKey, bob.publicKey],
            groupId: nil
        )
        let message = Message(
            header: header,
            encryptedPayload: payload,
            signature: twFill(0x0B, 64)
        )
        let decoded = try Message(decoding: message.encoded())
        XCTAssertEqual(decoded.encryptedPayload, payload)
    }

    // MARK: - Protobuf Envelope round trip

    func testEnvelopeRoundTrip() throws {
        let envelope = Envelope(
            header: EnvelopeHeader(
                version: 1,
                contentType: 25,
                schemaVersion: 1,
                timestamp: 1_700_000_000,
                senderPubkey: twFill(0x11, 32),
                recipientsPubkey: [twFill(0x12, 32)],
                groupId: twFill(0x13, 16)
            ),
            payloadNonce: Data(repeating: 0, count: 24),
            ephemeralPubkey: twFill(0x14, 32),
            payloadCiphertext: Data("share-bytes-in-the-clear".utf8),
            keywraps: [
                KeyWrap(
                    recipientPubkey: twFill(0x12, 32),
                    keyNonce: twFill(0x15, 24),
                    wrappedKey: twFill(0x16, 48)
                )
            ],
            signature: twFill(0x17, 64)
        )

        let decoded = try Envelope(decoding: envelope.encoded())
        XCTAssertEqual(decoded, envelope)
    }

    func testGroupKeyShareGroupMessageAndMetadataRoundTrip() throws {
        let share = GroupKeyShare(
            groupId: twFill(0x22, 16),
            sessionId: twFill(0x33, 16),
            senderMemberPubkey: twFill(0x44, 32),
            senderDevicePubkey: twFill(0x55, 32),
            recipientMemberPubkey: twFill(0x66, 32),
            recipientDevicePubkey: twFill(0x77, 32),
            createdAt: 1_700_000_000,
            wrappedKeyHash: Digests.sha256(Data("wrapped".utf8)),
            signature: twFill(0x18, 64)
        )
        XCTAssertEqual(try GroupKeyShare(decoding: share.encoded()), share)
        XCTAssertEqual(
            try Digests.groupShareDigest(share: share),
            try Digests.groupShareDigest(
                groupId: share.groupId,
                sessionId: share.sessionId,
                senderMemberPubkey: share.senderMemberPubkey,
                senderDevicePubkey: share.senderDevicePubkey,
                recipientMemberPubkey: share.recipientMemberPubkey,
                recipientDevicePubkey: share.recipientDevicePubkey,
                createdAt: share.createdAt,
                wrappedKeyHash: share.wrappedKeyHash
            )
        )

        let groupMessage = GroupMessage(
            text: "hi group",
            groupId: twFill(0x22, 16),
            mediaRef: Data(),
            replyToTimestamp: 42
        )
        XCTAssertEqual(try GroupMessage(decoding: groupMessage.encoded()), groupMessage)

        let metadata = ConversationMetadata(
            groupId: twFill(0x22, 16),
            senderMemberPubkey: twFill(0x44, 32),
            recipientMemberPubkeys: [twFill(0x66, 32), twFill(0x77, 32)],
            messageTimestamp: 1_700_000_000,
            sessionId: twFill(0x33, 16),
            messageIndex: 7
        )
        XCTAssertEqual(try ConversationMetadata(decoding: metadata.encoded()), metadata)
    }

    // MARK: - Device cert digest + sign + verify

    func testDeviceCertificateDigestSignVerify() throws {
        let member = try SodiumKit.signKeyPair(seed: twFill(0x31, 32))
        let device = try SodiumKit.signKeyPair(seed: twFill(0x32, 32))

        let digest = try Digests.deviceCertificateDigest(
            memberPubkey: member.publicKey,
            devicePubkey: device.publicKey,
            label: "Test iPhone",
            issuedAt: 1_700_000_000,
            expiresAt: 0
        )
        let signature = try SodiumKit.signDetached(message: digest, secretKey: member.secretKey)
        XCTAssertTrue(
            SodiumKit.verifyDetached(signature: signature, message: digest, publicKey: member.publicKey)
        )
        XCTAssertFalse(
            SodiumKit.verifyDetached(signature: signature, message: digest, publicKey: device.publicKey)
        )

        let cert = DeviceCertificate(
            memberPubkey: member.publicKey,
            devicePubkey: device.publicKey,
            label: "Test iPhone",
            issuedAt: 1_700_000_000,
            expiresAt: 0,
            signature: signature
        )
        let decoded = try DeviceCertificate(decoding: cert.encoded())
        XCTAssertEqual(decoded, cert)
        XCTAssertEqual(try Digests.deviceCertificateDigest(cert: decoded), digest)
        XCTAssertTrue(
            SodiumKit.verifyDetached(
                signature: decoded.signature,
                message: try Digests.deviceCertificateDigest(cert: decoded),
                publicKey: decoded.memberPubkey
            )
        )
    }

    // MARK: - Payload encrypt -> decrypt round trip

    func testPayloadEncryptDecryptRoundTrip() throws {
        let alice = try SodiumKit.signKeyPair(seed: twFill(0x41, 32))
        let bob = try SodiumKit.signKeyPair(seed: twFill(0x42, 32))
        let plaintext = Data("hello tinyweb".utf8)

        let payload = try SodiumKit.encryptPayload(
            plaintext: plaintext,
            recipientEd25519Pubkeys: [alice.publicKey, bob.publicKey]
        )
        XCTAssertEqual(payload.numRecipients, 2)
        XCTAssertEqual(payload.encryptedKeys.count, 2)
        XCTAssertEqual(payload.keyNonces.count, 2)
        XCTAssertEqual(payload.nonce.count, 24)
        XCTAssertEqual(payload.ephemeralPubkey.count, 32)
        for wrapped in payload.encryptedKeys {
            XCTAssertEqual(wrapped.count, SodiumKit.encryptedKeySize)
        }

        // Round trip through the explicit converted-key API as well.
        let bobCurvePublic = try SodiumKit.curve25519PublicKey(fromEd25519PublicKey: bob.publicKey)
        let bobCurveSecret = try SodiumKit.curve25519SecretKey(fromEd25519SecretKey: bob.secretKey)
        let aliceCurvePublic = try SodiumKit.curve25519PublicKey(fromEd25519PublicKey: alice.publicKey)

        let openedByBob = try SodiumKit.decryptPayload(
            payload,
            recipientCurve25519Pubkeys: [aliceCurvePublic, bobCurvePublic],
            ourCurve25519PublicKey: bobCurvePublic,
            ourCurve25519SecretKey: bobCurveSecret
        )
        XCTAssertEqual(openedByBob, plaintext)

        let openedByAlice = try SodiumKit.decryptPayload(
            payload,
            recipientEd25519Pubkeys: [alice.publicKey, bob.publicKey],
            ourKeyPair: alice
        )
        XCTAssertEqual(openedByAlice, plaintext)

        // A non-recipient must not be able to open the payload.
        let carol = try SodiumKit.signKeyPair(seed: twFill(0x43, 32))
        XCTAssertThrowsError(
            try SodiumKit.decryptPayload(
                payload,
                recipientEd25519Pubkeys: [alice.publicKey, bob.publicKey],
                ourKeyPair: carol
            )
        ) { error in
            XCTAssertEqual(error as? SodiumKitError, .recipientNotFound)
        }

        // Wrap/unwrap of a single key (the group-share shape).
        let rootKey = twFill(0x51, 32)
        let wrap = try SodiumKit.wrapKey(rootKey, recipientEd25519PublicKey: bob.publicKey)
        let unwrapped = try SodiumKit.unwrapKey(
            wrappedKey: wrap.wrappedKey,
            keyNonce: wrap.keyNonce,
            ephemeralPubkey: wrap.ephemeralPubkey,
            ourKeyPair: bob
        )
        XCTAssertEqual(unwrapped, rootKey)
    }

    func testPayloadLimitsMirrorEncryptionTS() throws {
        let alice = try SodiumKit.signKeyPair(seed: twFill(0x61, 32))
        XCTAssertThrowsError(
            try SodiumKit.encryptPayload(plaintext: Data(), recipientEd25519Pubkeys: [alice.publicKey])
        ) { XCTAssertEqual($0 as? SodiumKitError, .emptyPlaintext) }
        XCTAssertThrowsError(
            try SodiumKit.encryptPayload(
                plaintext: Data(repeating: 1, count: SodiumKit.maxPlaintextSize + 1),
                recipientEd25519Pubkeys: [alice.publicKey]
            )
        ) { XCTAssertEqual($0 as? SodiumKitError, .plaintextTooLarge) }
        XCTAssertThrowsError(
            try SodiumKit.encryptPayload(plaintext: Data("x".utf8), recipientEd25519Pubkeys: [])
        ) { XCTAssertEqual($0 as? SodiumKitError, .noRecipients) }
        XCTAssertThrowsError(
            try SodiumKit.encryptPayload(
                plaintext: Data("x".utf8),
                recipientEd25519Pubkeys: Array(repeating: alice.publicKey, count: SodiumKit.maxRecipients + 1)
            )
        ) { XCTAssertEqual($0 as? SodiumKitError, .tooManyRecipients) }
    }

    // MARK: - Request digest against a hand-computed expectation

    func testRequestDigestHandComputedExpectation() {
        let pubkey = twFill(0x44, 32)

        // Hand-computed: literal domain bytes and field order built
        // here in the test, hashed with CryptoKit directly — no
        // Digests helpers involved in the expectation.
        var expectedInput = Data([84, 87, 82, 69, 81, 85, 69, 83, 84, 0]) // "TWREQUEST\0"
        expectedInput.append(Data("GET".utf8))
        expectedInput.append(Data("/users".utf8))
        // Query empty: omitted entirely.
        expectedInput.append(Data("1700000000".utf8))
        expectedInput.append(pubkey)
        expectedInput.append(Data(SHA256.hash(data: Data())))
        let expected = Data(SHA256.hash(data: expectedInput))

        let digest = Digests.requestDigest(
            method: "GET",
            path: "/users",
            query: "",
            timestamp: "1700000000",
            memberPubkey: pubkey
        )
        XCTAssertEqual(digest, expected)
        XCTAssertEqual(
            twHex(digest),
            "42d0047dfbd44aeddb34703675caa2b781e7f4c39fc452b2b5566521ebb374a4"
        )

        // Non-empty query IS included, between path and timestamp.
        var withQuery = Data([84, 87, 82, 69, 81, 85, 69, 83, 84, 0])
        withQuery.append(Data("GET".utf8))
        withQuery.append(Data("/users".utf8))
        withQuery.append(Data("user=ab&limit=50".utf8))
        withQuery.append(Data("1700000000".utf8))
        withQuery.append(pubkey)
        withQuery.append(Data(SHA256.hash(data: Data())))
        let digestWithQuery = Digests.requestDigest(
            method: "GET",
            path: "/users",
            query: "user=ab&limit=50",
            timestamp: "1700000000",
            memberPubkey: pubkey
        )
        XCTAssertEqual(digestWithQuery, Data(SHA256.hash(data: withQuery)))
        XCTAssertEqual(
            twHex(digestWithQuery),
            "e1cda68ac5c0f753c07d5de557fd41726f81fe2f9f2db40c2ac35fc27b89b93f"
        )
    }

    func testRequestDigestBoundToBody() {
        let pubkey = twFill(0x44, 32)
        let empty = Digests.requestDigest(
            method: "GET", path: "/users", query: "", timestamp: "1",
            memberPubkey: pubkey, body: Data()
        )
        XCTAssertEqual(empty, Digests.sha256(Digests.concat([
            Data("TWREQUEST\0".utf8),
            Data("GET".utf8),
            Data("/users".utf8),
            Data("1".utf8),
            pubkey,
            Digests.sha256(Data()),
        ])))

        let bodyA = Data(#"{"a":1}"#.utf8)
        let bodyB = Data(#"{"a":2}"#.utf8)
        let digestA = Digests.requestDigest(
            method: "POST", path: "/messages", query: "", timestamp: "1700000000",
            memberPubkey: pubkey, body: bodyA
        )
        let digestB = Digests.requestDigest(
            method: "POST", path: "/messages", query: "", timestamp: "1700000000",
            memberPubkey: pubkey, body: bodyB
        )
        XCTAssertNotEqual(digestA, digestB)
        XCTAssertNotEqual(digestA, empty)
    }

    func testRequestDigestWithNonceHandComputedExpectation() throws {
        let pubkey = twFill(0x44, 32)
        let nonce = twFill(0x99, 16)
        let body = Data(#"{"a":1}"#.utf8)

        // Hand-computed: the 16 raw nonce bytes sit after the
        // pubkey and before the body hash — built here with
        // CryptoKit directly, no Digests helpers in the expectation.
        var expectedInput = Data([84, 87, 82, 69, 81, 85, 69, 83, 84, 0]) // "TWREQUEST\0"
        expectedInput.append(Data("POST".utf8))
        expectedInput.append(Data("/messages".utf8))
        expectedInput.append(Data("1700000000".utf8))
        expectedInput.append(pubkey)
        expectedInput.append(nonce)
        expectedInput.append(Data(SHA256.hash(data: body)))
        let expected = Data(SHA256.hash(data: expectedInput))

        let digest = Digests.requestDigest(
            method: "POST",
            path: "/messages",
            query: "",
            timestamp: "1700000000",
            memberPubkey: pubkey,
            body: body,
            nonce: nonce
        )
        XCTAssertEqual(digest, expected)
        XCTAssertEqual(
            twHex(digest),
            "83bedcd2567200a70a954b87ff6a7651ba13c1cd1258841737db182b6dfaf246"
        )

        // Without a nonce the digest is exactly the legacy one,
        // and it differs from the nonce-bearing digest.
        let legacy = Digests.requestDigest(
            method: "POST",
            path: "/messages",
            query: "",
            timestamp: "1700000000",
            memberPubkey: pubkey,
            body: body
        )
        XCTAssertNotEqual(digest, legacy)

        // Two signatures of the same request differ when only the
        // nonce differs (Ed25519 is deterministic, so the nonce is
        // the sole source of difference).
        let keyPair = try SodiumKit.signKeyPair(seed: twFill(0x71, 32))
        let otherNonce = twFill(0x98, 16)
        let digestA = Digests.requestDigest(
            method: "POST", path: "/messages", query: "",
            timestamp: "1700000000", memberPubkey: pubkey,
            body: body, nonce: nonce
        )
        let digestB = Digests.requestDigest(
            method: "POST", path: "/messages", query: "",
            timestamp: "1700000000", memberPubkey: pubkey,
            body: body, nonce: otherNonce
        )
        XCTAssertNotEqual(digestA, digestB)
        let signatureA = try SodiumKit.signDetached(message: digestA, secretKey: keyPair.secretKey)
        let signatureB = try SodiumKit.signDetached(message: digestB, secretKey: keyPair.secretKey)
        XCTAssertNotEqual(signatureA, signatureB)
        XCTAssertTrue(SodiumKit.verifyDetached(
            signature: signatureA, message: digestA, publicKey: keyPair.publicKey))
        XCTAssertTrue(SodiumKit.verifyDetached(
            signature: signatureB, message: digestB, publicKey: keyPair.publicKey))
        XCTAssertFalse(SodiumKit.verifyDetached(
            signature: signatureA, message: digestB, publicKey: keyPair.publicKey))
    }

    // MARK: - Sign/verify + conversion sanity

    func testSignVerifyAndConversionSanity() throws {
        let keyPair = try SodiumKit.signKeyPair(seed: twFill(0x71, 32))
        XCTAssertEqual(keyPair.publicKey.count, 32)
        XCTAssertEqual(keyPair.secretKey.count, 64)
        XCTAssertEqual(keyPair.seed, twFill(0x71, 32))

        let message = Data("digest-bytes".utf8)
        let signature = try SodiumKit.signDetached(message: message, secretKey: keyPair.secretKey)
        XCTAssertEqual(signature.count, 64)
        XCTAssertTrue(
            SodiumKit.verifyDetached(signature: signature, message: message, publicKey: keyPair.publicKey)
        )

        let curvePublic = try SodiumKit.curve25519PublicKey(fromEd25519PublicKey: keyPair.publicKey)
        let curveSecret = try SodiumKit.curve25519SecretKey(fromEd25519SecretKey: keyPair.secretKey)
        XCTAssertEqual(curvePublic.count, 32)
        XCTAssertEqual(curveSecret.count, 32)

        // The same seed must derive the same keypair deterministically.
        let again = try SodiumKit.signKeyPair(seed: twFill(0x71, 32))
        XCTAssertEqual(again, keyPair)
    }
}

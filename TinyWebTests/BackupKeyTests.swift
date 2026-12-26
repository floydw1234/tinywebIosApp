import XCTest
@testable import TinyWeb

/// Backup keys (brief BK2): digest known-answer vectors, the
/// encrypted backup file, and the registration/blessing request
/// shapes. If a digest vector ever disagrees here, the brief
/// says STOP and report — never adjust the vector.
final class BackupKeyTests: XCTestCase {

    override func setUp() {
        super.setUp()
        SodiumKit.initialize()
    }

    // MARK: Fixtures

    private func byteRange(_ range: Range<Int>) -> Data {
        Data(range.map { UInt8($0) })
    }

    private func fixtureMemberKeyPair() throws -> TWSignKeyPair {
        try SodiumKit.signKeyPair(seed: byteRange(0..<32))
    }

    private func fixtureBackupKeyPair() throws -> TWSignKeyPair {
        try SodiumKit.signKeyPair(seed: byteRange(32..<64))
    }

    // MARK: Digest known-answer vectors (brief BK2)

    func testBackupRegistrationDigestVector() throws {
        let digest = try Digests.backupRegistrationDigest(
            memberPubkey: byteRange(0..<32),
            backupPubkey: byteRange(32..<64),
            timestamp: 1_700_000_000
        )
        XCTAssertEqual(
            digest.twHex,
            "7ab493af6bedef5ac5e04494fae7111b8d92eb366ca6db1abd0529292ff7f4d0"
        )
    }

    func testBackupBlessingDigestVector() throws {
        let digest = try Digests.backupBlessingDigest(
            memberPubkey: byteRange(0..<32),
            devicePubkey: byteRange(64..<96),
            deviceLabel: "Test Phone",
            timestamp: 1_700_000_000
        )
        XCTAssertEqual(
            digest.twHex,
            "5a00c774ba9c0636849ce2e349183cc546bc25462d7f47b1889a621d646cde7c"
        )
    }

    // MARK: PBKDF2-HMAC-SHA256 known vector

    func testPBKDF2KnownVector() {
        // RFC-style vector: password "password", salt "salt", 1 iteration.
        let key = TinyWebBackupFile.pbkdf2SHA256(
            password: Data("password".utf8), salt: Data("salt".utf8),
            iterations: 1, keyLength: 32
        )
        XCTAssertEqual(
            key.twHex,
            "120fb6cffcf8b32c43e7225256c4f837a86548c92ccc35480805987cb70be17b"
        )
        XCTAssertGreaterThanOrEqual(TinyWebBackupFile.defaultIterations, 200_000)
    }

    // MARK: Backup file round trip

    private func fixtureFile(
        passphrase: String = "correct horse battery staple"
    ) throws -> (file: TinyWebBackupFile, member: TWSignKeyPair, backup: TWSignKeyPair) {
        let member = try fixtureMemberKeyPair()
        let backup = try fixtureBackupKeyPair()
        let file = try TinyWebBackupFile.make(
            member: member, backup: backup, passphrase: passphrase,
            createdAt: 1_700_000_000, iterations: 1_000,
            salt: Data(repeating: 0xA1, count: 16),
            nonce: Data(repeating: 0xB2, count: 12)
        )
        return (file, member, backup)
    }

    func testBackupFileEncryptDecryptRoundTrip() throws {
        let (file, member, backup) = try fixtureFile()
        let data = try file.encoded()
        // The seeds themselves never appear in the clear.
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(text.contains(member.seed.twHex))
        XCTAssertFalse(text.contains(backup.seed.twHex))
        XCTAssertTrue(text.contains(member.publicKey.twHex))
        XCTAssertTrue(text.contains(backup.publicKey.twHex))

        let parsed = try TinyWebBackupFile.decoded(from: data)
        XCTAssertEqual(parsed.kdf.algorithm, "PBKDF2-HMAC-SHA256")
        XCTAssertEqual(parsed.cipher.algorithm, "ChaCha20-Poly1305")
        let opened = try parsed.decrypt(passphrase: "correct horse battery staple")
        XCTAssertEqual(opened.member.seed, member.seed)
        XCTAssertEqual(opened.member.publicKey, member.publicKey)
        XCTAssertEqual(opened.backup.seed, backup.seed)
        XCTAssertEqual(opened.backup.publicKey, backup.publicKey)
    }

    func testBackupFileWrongPassphraseRejected() throws {
        let (file, _, _) = try fixtureFile()
        XCTAssertThrowsError(try file.decrypt(passphrase: "wrong passphrase")) { error in
            XCTAssertEqual(error as? BackupFileError, .decryptionFailed)
        }
    }

    func testBackupFileRejectsWrongFile() throws {
        XCTAssertThrowsError(try TinyWebBackupFile.decoded(from: Data("not json".utf8))) { error in
            guard case BackupFileError.malformedFile = error else {
                return XCTFail("expected malformedFile, got \(error)")
            }
        }
        XCTAssertThrowsError(
            try TinyWebBackupFile.decoded(from: Data(#"{"kind":"other"}"#.utf8))
        )
    }

    func testBackupFileTamperedCiphertextRejected() throws {
        let (file, _, _) = try fixtureFile()
        var tampered = file
        var cipherBytes = try TinyWebHex.decode(tampered.cipher.ciphertext)
        cipherBytes[0] ^= 0xFF
        tampered.cipher.ciphertext = cipherBytes.twHex
        XCTAssertThrowsError(try tampered.decrypt(passphrase: "correct horse battery staple")) { error in
            XCTAssertEqual(error as? BackupFileError, .decryptionFailed)
        }
    }

    // MARK: Registration request body shape

    func testRegistrationBodyShapeAndSignatureVerifies() throws {
        let member = try fixtureMemberKeyPair()
        let backup = try fixtureBackupKeyPair()
        let registration = try BackupKeyRegistration.make(
            member: member, backupPubkey: backup.publicKey, timestamp: 1_700_000_000
        )
        let data = try JSONEncoder().encode(registration)
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(object.keys), ["backup_pubkey", "timestamp", "signature"])
        XCTAssertEqual(object["backup_pubkey"] as? String, backup.publicKey.twHex)
        XCTAssertEqual((object["timestamp"] as? NSNumber)?.uint64Value, 1_700_000_000)

        let digest = try Digests.backupRegistrationDigest(
            memberPubkey: member.publicKey,
            backupPubkey: backup.publicKey,
            timestamp: 1_700_000_000
        )
        let signature = try TinyWebHex.decode(
            try XCTUnwrap(object["signature"] as? String))
        XCTAssertTrue(SodiumKit.verifyDetached(
            signature: signature, message: digest, publicKey: member.publicKey))
    }

    func testRegistrationRejectsMemberKeyAsBackup() throws {
        let member = try fixtureMemberKeyPair()
        XCTAssertThrowsError(
            try BackupKeyRegistration.make(
                member: member, backupPubkey: member.publicKey, timestamp: 1)
        ) { error in
            XCTAssertEqual(error as? BackupKeyError, .backupKeyEqualsMemberKey)
        }
    }

    func testBlessingBodyShapeAndSignatureVerifies() throws {
        let member = try fixtureMemberKeyPair()
        let backup = try fixtureBackupKeyPair()
        let device = try SodiumKit.signKeyPair(seed: byteRange(64..<96))
        let blessing = try BackupBlessing.make(
            memberPubkey: member.publicKey,
            devicePubkey: device.publicKey,
            deviceLabel: "Test Phone",
            timestamp: 1_700_000_000,
            backup: backup
        )
        let data = try JSONEncoder().encode(blessing)
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(
            Set(object.keys),
            ["member_pubkey", "device_pubkey", "device_label", "timestamp", "signature"])
        let digest = try Digests.backupBlessingDigest(
            memberPubkey: member.publicKey,
            devicePubkey: device.publicKey,
            deviceLabel: "Test Phone",
            timestamp: 1_700_000_000
        )
        let signature = try TinyWebHex.decode(
            try XCTUnwrap(object["signature"] as? String))
        XCTAssertTrue(SodiumKit.verifyDetached(
            signature: signature, message: digest, publicKey: backup.publicKey))
        XCTAssertFalse(SodiumKit.verifyDetached(
            signature: signature, message: digest, publicKey: member.publicKey))
    }

    // MARK: Client requests over a stub transport

    private func stubClient(
        handler: @escaping (URLRequest) -> (status: Int, body: Data)
    ) -> TinyWebClient {
        TinyWebClient(
            configuration: TinyWebClientConfiguration(
                baseURL: URL(string: "https://node.test/api")!,
                apiKey: "unit-test-key"
            ),
            transport: { request in
                let reply = stubTurn.withLock { handler(request) }
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: reply.status,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"]
                )!
                return (reply.body, response)
            },
            now: { Date(timeIntervalSince1970: 1_700_000_000) }
        )
    }

    func testClientRegisterBackupKeyRequest() async throws {
        let member = try fixtureMemberKeyPair()
        let backup = try fixtureBackupKeyPair()
        let device = try SodiumKit.signKeyPair(seed: byteRange(64..<96))
        let identity = TinyWebIdentity(member: member, device: device)
        var captured: URLRequest?
        let client = stubClient { request in
            captured = request
            return (200, Data(#"{"backup_pubkey":"aa","updated_at":1700000000}"#.utf8))
        }.withIdentity(identity)

        let registration = try BackupKeyRegistration.make(
            member: member, backupPubkey: backup.publicKey, timestamp: 1_700_000_000)
        _ = try await client.registerBackupKey(registration)

        let request = try XCTUnwrap(captured)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertTrue((request.url?.path ?? "").hasSuffix("/members/backup-key"))
        // TWREQUEST headers ride on the request.
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-User-Pubkey"), member.publicKey.twHex)
        XCTAssertNotNil(request.value(forHTTPHeaderField: "X-Signature"))
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Timestamp"), "1700000000")
        let body = try XCTUnwrap(request.httpBody)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(object["backup_pubkey"] as? String, backup.publicKey.twHex)
        XCTAssertEqual((object["timestamp"] as? NSNumber)?.uint64Value, 1_700_000_000)
        let digest = try Digests.backupRegistrationDigest(
            memberPubkey: member.publicKey, backupPubkey: backup.publicKey,
            timestamp: 1_700_000_000)
        let signature = try TinyWebHex.decode(try XCTUnwrap(object["signature"] as? String))
        XCTAssertTrue(SodiumKit.verifyDetached(
            signature: signature, message: digest, publicKey: member.publicKey))
    }

    func testClientGetAndDeleteBackupKey() async throws {
        let member = try fixtureMemberKeyPair()
        let device = try SodiumKit.signKeyPair(seed: byteRange(64..<96))
        var requests: [URLRequest] = []
        let client = stubClient { request in
            requests.append(request)
            if request.httpMethod == "DELETE" {
                return (200, Data(#"{"status":"removed"}"#.utf8))
            }
            return (200, Data(
                #"{"backup_pubkey":"abcd","updated_at":1700000001}"#.utf8))
        }.withIdentity(TinyWebIdentity(member: member, device: device))

        let status = try await client.getBackupKey(memberHex: member.publicKey.twHex)
        XCTAssertTrue(status.isRegistered)
        XCTAssertEqual(status.backup_pubkey, "abcd")
        XCTAssertEqual(status.updated_at, 1_700_000_001)
        try await client.deleteBackupKey()
        XCTAssertEqual(requests.map(\.httpMethod), ["GET", "DELETE"])
        XCTAssertTrue((requests[0].url?.query ?? "").contains("member=\(member.publicKey.twHex)"))

        let empty = stubClient { _ in
            (200, Data(#"{"backup_pubkey":null,"updated_at":null}"#.utf8))
        }.withIdentity(TinyWebIdentity(member: member, device: device))
        let none = try await empty.getBackupKey(memberHex: member.publicKey.twHex)
        XCTAssertFalse(none.isRegistered)
    }

    // MARK: AppModel recovery flow

    @MainActor
    private func makeModel(client: TinyWebClient) -> AppModel {
        let store = InMemoryEnrollmentStore()
        let manager = EnrollmentManager(store: store, client: client, now: { 1_700_000_000 })
        let sessions = GroupSessionManager(
            identityProvider: { try manager.identity() },
            stateFileURL: FileManager.default.temporaryDirectory
                .appendingPathComponent("tw-backup-\(UUID().uuidString).json")
        )
        return AppModel(
            enrollmentManager: manager,
            groupSessions: sessions,
            configuration: client.configuration
        )
    }

    private func recoveryFixture() throws -> (data: Data, member: TWSignKeyPair) {
        let member = try fixtureMemberKeyPair()
        let backup = try fixtureBackupKeyPair()
        let file = try TinyWebBackupFile.make(
            member: member, backup: backup, passphrase: "open sesame",
            createdAt: 1_700_000_000, iterations: 1_000,
            salt: Data(repeating: 0xA1, count: 16),
            nonce: Data(repeating: 0xB2, count: 12)
        )
        return (try file.encoded(), member)
    }

    @MainActor
    func testRecoveryRefusedByBoxKeepsNothing() async throws {
        let (data, _) = try recoveryFixture()
        let client = stubClient { request in
            if (request.url?.path ?? "").hasSuffix("/enroll/backup-approve") {
                return (403, Data(#"{"error":"backup key not registered"}"#.utf8))
            }
            return (404, Data(#"{"error":"unexpected"}"#.utf8))
        }
        let phone = PhoneModel(first: makeModel(client: client))
        await phone.model.backup.recoverWithBackup(
            fileData: data, passphrase: "open sesame", displayName: "William")
        XCTAssertNotNil(phone.model.backup.backupRecoveryError)
        XCTAssertFalse(phone.model.isEnrolled)
        XCTAssertTrue(phone.model.families.isEmpty)
        XCTAssertNil(phone.model.meta)
        XCTAssertEqual(phone.model.shellRoute, .startGate)
    }

    @MainActor
    func testRecoveryWrongPassphraseKeepsNothing() async throws {
        let (data, _) = try recoveryFixture()
        let client = stubClient { _ in (404, Data(#"{"error":"unexpected"}"#.utf8)) }
        let phone = PhoneModel(first: makeModel(client: client))
        await phone.model.backup.recoverWithBackup(
            fileData: data, passphrase: "nope", displayName: "William")
        XCTAssertNotNil(phone.model.backup.backupRecoveryError)
        XCTAssertFalse(phone.model.isEnrolled)
        XCTAssertTrue(phone.model.families.isEmpty)
    }

    @MainActor
    func testRecoverySuccessEnrollsAsMember() async throws {
        let (data, member) = try recoveryFixture()
        var approveBody: [String: Any]?
        let client = stubClient { request in
            if (request.url?.path ?? "").hasSuffix("/enroll/backup-approve") {
                if let body = request.httpBody {
                    approveBody = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
                }
                return (200, Data(#"{"status":"approved"}"#.utf8))
            }
            return (404, Data(#"{"error":"unexpected"}"#.utf8))
        }
        let phone = PhoneModel(first: makeModel(client: client))
        await phone.model.backup.recoverWithBackup(
            fileData: data, passphrase: "open sesame", displayName: "William")
        XCTAssertNil(phone.model.backup.backupRecoveryError)
        XCTAssertTrue(phone.model.isEnrolled)
        XCTAssertEqual(phone.model.myPubkeyHex, member.publicKey.twHex)
        XCTAssertEqual(phone.model.shellRoute, .house)
        // The blessing carried the restored member key and a fresh
        // device key, signed by the backup key.
        let body = try XCTUnwrap(approveBody)
        XCTAssertEqual(body["member_pubkey"] as? String, member.publicKey.twHex)
        let deviceHex = try XCTUnwrap(body["device_pubkey"] as? String)
        XCTAssertEqual(deviceHex.count, 64)
        XCTAssertNotNil(body["device_label"] as? String)
        XCTAssertNotNil(body["signature"] as? String)
    }
}

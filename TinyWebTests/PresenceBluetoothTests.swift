import XCTest
@testable import TinyWeb

/// Bluetooth presence-proof joining: transcript known-answer
/// vectors (byte-identical to the Rust server's
/// `identity::presence_digest`), service-data derivation, RSSI
/// bands, and the presence-challenge / approve field shapes
/// against a stub transport. No network, no Keychain, no radio.
final class PresenceBluetoothTests: XCTestCase {

    private let fixedNow: UInt64 = 1_700_000_000

    override func setUp() {
        super.setUp()
        SodiumKit.initialize()
    }

    // MARK: Fixtures

    private func stubClient(
        handler: @escaping (URLRequest) -> (status: Int, body: Data)
    ) -> TinyWebClient {
        TinyWebClient(
            configuration: TinyWebClientConfiguration(
                baseURL: URL(string: "https://node.test/api")!,
                apiKey: "unit-test-key"
            ),
            transport: { request in
                let reply = handler(request)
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

    private func jsonBody(of request: URLRequest) throws -> [String: Any] {
        let body = try XCTUnwrap(request.httpBody)
        let object = try JSONSerialization.jsonObject(with: body)
        return try XCTUnwrap(object as? [String: Any])
    }

    private func makeParent(
        store: InMemoryEnrollmentStore
    ) throws -> (member: TWSignKeyPair, device: TWSignKeyPair) {
        let member = try SodiumKit.generateSignKeyPair()
        let device = try SodiumKit.generateSignKeyPair()
        try store.saveMemberSeed(member.seed)
        try store.saveDeviceSeed(device.seed)
        try store.saveMeta(EnrollmentMeta(
            displayName: "Parent",
            deviceLabel: "Parent iPhone",
            memberPubkey: member.publicKey.twHex,
            devicePubkey: device.publicKey.twHex,
            phase: .enrolled
        ))
        return (member, device)
    }

    // MARK: Transcript known-answer vectors
    //
    // Independent vectors (python3 hashlib):
    //   SHA256("TWPRESENCE\0" || nonce || enrollment_id || parent)
    // with nonce = bytes 0x00..0x1f, enrollment_id = 0x20..0x3f,
    // parent = 0x40..0x5f. This is the transcript the Rust node
    // verifies in `identity::presence_digest` (SETUP_API.md).

    func testPresenceDigestKnownAnswer() throws {
        let nonce = Data((0..<32).map { UInt8($0) })
        let enrollmentId = Data((32..<64).map { UInt8($0) })
        let parentKey = Data((64..<96).map { UInt8($0) })
        let digest = try Digests.presenceDigest(
            nonce: nonce, enrollmentId: enrollmentId, parentDevicePubkey: parentKey)
        XCTAssertEqual(
            digest.twHex,
            "02af4625e286f6cb36aba485e221c3dacbaf156ccbfe8eac43c1ca45d6d2a326")
    }

    func testPresenceDigestKnownAnswerFills() throws {
        let digest = try Digests.presenceDigest(
            nonce: Data(repeating: 0xAA, count: 32),
            enrollmentId: Data(repeating: 0xBB, count: 32),
            parentDevicePubkey: Data(repeating: 0xCC, count: 32))
        XCTAssertEqual(
            digest.twHex,
            "ca6e679bdee439aa8475815fc9145f901360564b6e25b085a822f79ab8b2bd49")
    }

    /// The enrollment_id is the pairing code_hash: SHA256 of the
    /// normalized (trimmed, lowercased) pairing-code bytes.
    func testEnrollmentIdFromPairingCodeKnownAnswer() {
        let fromUpper = Presence.enrollmentId(
            forPairingCode: "0123456789ABCDEF0123456789ABCDEF")
        XCTAssertEqual(
            fromUpper.twHex,
            "3eb1bd439947eb762998e566ccc2e099c791118b2f40579cc4f7da2b5061b7f9")
        let fromPaddedLower = Presence.enrollmentId(
            forPairingCode: "  0123456789abcdef0123456789abcdef\n")
        XCTAssertEqual(fromPaddedLower, fromUpper)
    }

    /// Full transcript built from a pairing code, the way the
    /// joiner builds it on a CHALLENGE write.
    func testPresenceDigestFromPairingCodeKnownAnswer() throws {
        let nonce = Data((0..<32).map { UInt8($0) })
        let parentKey = Data((64..<96).map { UInt8($0) })
        let enrollmentId = Presence.enrollmentId(
            forPairingCode: "0123456789ABCDEF0123456789ABCDEF")
        let digest = try Digests.presenceDigest(
            nonce: nonce, enrollmentId: enrollmentId, parentDevicePubkey: parentKey)
        XCTAssertEqual(
            digest.twHex,
            "e3fe1fce19270b3ce4c20b8668b6b94c1d4ef98f0beb56c40336c1905f5a5227")
    }

    func testPresenceDigestRejectsBadLengths() {
        XCTAssertThrowsError(try Digests.presenceDigest(
            nonce: Data(repeating: 0xAA, count: 31),
            enrollmentId: Data(repeating: 0xBB, count: 32),
            parentDevicePubkey: Data(repeating: 0xCC, count: 32)
        )) { XCTAssertEqual($0 as? DigestError, .invalidNonceLength) }
        XCTAssertThrowsError(try Digests.presenceDigest(
            nonce: Data(repeating: 0xAA, count: 32),
            enrollmentId: Data(repeating: 0xBB, count: 31),
            parentDevicePubkey: Data(repeating: 0xCC, count: 32)
        )) { XCTAssertEqual($0 as? DigestError, .invalidEnrollmentIdLength) }
        XCTAssertThrowsError(try Digests.presenceDigest(
            nonce: Data(repeating: 0xAA, count: 32),
            enrollmentId: Data(repeating: 0xBB, count: 32),
            parentDevicePubkey: Data(repeating: 0xCC, count: 31)
        )) { XCTAssertEqual($0 as? DigestError, .invalidDevicePubkeyLength) }
    }

    // MARK: Service-data derivation

    func testServiceDataKnownAnswer() {
        let enrollmentId = Data((32..<64).map { UInt8($0) })
        let serviceData = Presence.serviceData(enrollmentId: enrollmentId)
        XCTAssertEqual(serviceData.count, 8)
        XCTAssertEqual(serviceData.twHex, "72dbb7336c767800")
        let fillData = Presence.serviceData(
            enrollmentId: Data(repeating: 0xBB, count: 32))
        XCTAssertEqual(fillData.twHex, "4ca14526b2751b64")
    }

    func testServiceDataFromPairingCodeKnownAnswer() {
        let serviceData = Presence.serviceData(
            forPairingCode: "0123456789ABCDEF0123456789ABCDEF")
        XCTAssertEqual(serviceData.twHex, "ed11014c1d5b43f1")
    }

    // MARK: RSSI bands

    func testRSSIBandMapping() {
        XCTAssertEqual(RSSIBand(rssi: -30), .veryClose)
        XCTAssertEqual(RSSIBand(rssi: -59), .veryClose)
        XCTAssertEqual(RSSIBand(rssi: -60), .nearby)
        XCTAssertEqual(RSSIBand(rssi: -75), .nearby)
        XCTAssertEqual(RSSIBand(rssi: -76), .weak)
        XCTAssertEqual(RSSIBand(rssi: -95), .weak)
        XCTAssertEqual(RSSIBand(rssi: 127), .weak)
        XCTAssertEqual(RSSIBand.veryClose.label, "Very close")
        XCTAssertEqual(RSSIBand.nearby.label, "Nearby")
        XCTAssertTrue(RSSIBand.weak.isWeak)
        XCTAssertFalse(RSSIBand.nearby.isWeak)
    }

    // MARK: GATT challenge value

    func testChallengeWriteValueRoundTrip() {
        let nonce = Data(repeating: 0x11, count: 32)
        let parentKey = Data(repeating: 0x22, count: 32)
        let written = Presence.challengeWriteValue(
            nonce: nonce, parentDevicePubkey: parentKey)
        let value = written ?? Data()
        XCTAssertEqual(value.count, 64)
        let parsed = Presence.parseChallengeWrite(value)
        XCTAssertEqual(parsed?.nonce, nonce)
        XCTAssertEqual(parsed?.parentDevicePubkey, parentKey)
        XCTAssertNil(Presence.challengeWriteValue(
            nonce: Data(repeating: 0x11, count: 31), parentDevicePubkey: parentKey))
        XCTAssertNil(Presence.parseChallengeWrite(Data(repeating: 0x11, count: 32)))
        XCTAssertNil(Presence.parseChallengeWrite(Data(repeating: 0x11, count: 63)))
    }

    // MARK: Presence challenge request shape (mocked transport)

    func testPresenceChallengeRequestIsSignedAndDecodes() async throws {
        let store = InMemoryEnrollmentStore()
        let parent = try makeParent(store: store)
        let nonceHex = String(repeating: "ab", count: 32)
        var captured: URLRequest?
        let client = stubClient { request in
            captured = request
            return (200, Data(
                "{\"nonce\":\"\(nonceHex)\",\"expires_at\":1700000120}".utf8))
        }
        let manager = EnrollmentManager(
            store: store, client: client, now: { self.fixedNow })

        let challenge = try await manager.presenceChallenge(code: "pairingcode42")

        XCTAssertEqual(challenge.nonce, nonceHex)
        XCTAssertEqual(challenge.expires_at, 1_700_000_120)
        let request = try XCTUnwrap(captured)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertTrue(request.url?.path.hasSuffix("/enroll/presence-challenge") == true)
        XCTAssertEqual(
            request.value(forHTTPHeaderField: "X-User-Pubkey"),
            parent.member.publicKey.twHex)
        let signatureHeader = try XCTUnwrap(
            request.value(forHTTPHeaderField: "X-Signature"))
        XCTAssertEqual(signatureHeader.count, 128)
        let fields = try jsonBody(of: request)
        XCTAssertEqual(Set(fields.keys), ["code"])
        XCTAssertEqual(fields["code"] as? String, "pairingcode42")
    }

    func testPresenceChallengeWithoutIdentityIsPlainRefusal() async throws {
        let client = stubClient { _ in
            (200, Data("{\"nonce\":\"aa\",\"expires_at\":1}".utf8))
        }
        let manager = EnrollmentManager(
            store: InMemoryEnrollmentStore(), client: client, now: { self.fixedNow })
        do {
            _ = try await manager.presenceChallenge(code: "pairingcode42")
            XCTFail("expected a not-enrolled refusal")
        } catch let error as ApproveJoinError {
            XCTAssertEqual(error, .notEnrolled)
        }
    }

    // MARK: Approve field shape with presence (mocked transport)

    private func pendingJoiner(
        memberHex: String, deviceHex: String, certHashHex: String
    ) -> PendingJoiner {
        PendingJoiner(
            code: "pairingcode42",
            displayName: "Alex",
            deviceLabel: "Kid iPhone",
            memberPubkey: memberHex,
            devicePubkey: deviceHex,
            certHash: certHashHex,
            expiresAt: 1_700_000_600
        )
    }

    func testApproveWithPresenceSendsPresenceFields() async throws {
        let store = InMemoryEnrollmentStore()
        let parent = try makeParent(store: store)
        let joinerMember = try SodiumKit.generateSignKeyPair()
        let joinerDevice = try SodiumKit.generateSignKeyPair()
        let certHash = Data(repeating: 0x33, count: 32)
        let pending = pendingJoiner(
            memberHex: joinerMember.publicKey.twHex,
            deviceHex: joinerDevice.publicKey.twHex,
            certHashHex: certHash.twHex)
        let nonceHex = String(repeating: "ab", count: 32)
        let presenceSignatureHex = String(repeating: "cd", count: 64)
        var captured: URLRequest?
        let client = stubClient { request in
            captured = request
            return (200, Data("""
                {"status":"approved","member_pubkey":"\(joinerMember.publicKey.twHex)",\
                "device_pubkey":"\(joinerDevice.publicKey.twHex)","approver":"parent"}
                """.utf8))
        }
        let manager = EnrollmentManager(
            store: store, client: client, now: { self.fixedNow })

        let result = try await manager.approvePendingJoin(
            pending,
            presenceNonceHex: nonceHex,
            presenceSignatureHex: presenceSignatureHex)

        XCTAssertEqual(result.status, "approved")
        let request = try XCTUnwrap(captured)
        XCTAssertTrue(request.url?.path.hasSuffix("/enroll/approve") == true)
        let fields = try jsonBody(of: request)
        XCTAssertEqual(Set(fields.keys), [
            "code", "timestamp", "signature",
            "approver_member_pubkey", "approver_device_pubkey",
            "presence_nonce", "presence_signature",
        ])
        XCTAssertEqual(fields["presence_nonce"] as? String, nonceHex)
        XCTAssertEqual(fields["presence_signature"] as? String, presenceSignatureHex)
        XCTAssertEqual(fields["approver_device_pubkey"] as? String,
                       parent.device.publicKey.twHex)
        // The approval signature still verifies over the
        // enrollment approval digest with the parent device key.
        let signatureHex = try XCTUnwrap(fields["signature"] as? String)
        let signature = try TinyWebHex.decode(signatureHex)
        let digest = try Digests.enrollmentApprovalDigest(
            memberPubkey: joinerMember.publicKey,
            devicePubkey: joinerDevice.publicKey,
            certHash: certHash, timestamp: fixedNow)
        XCTAssertTrue(SodiumKit.verifyDetached(
            signature: signature, message: digest, publicKey: parent.device.publicKey))
    }

    /// A node refusal of a presence approval surfaces unchanged,
    /// and the refused request still carried the proof.
    func testApproveWithPresenceSurfacesNodeRefusal() async throws {
        let store = InMemoryEnrollmentStore()
        _ = try makeParent(store: store)
        let joinerMember = try SodiumKit.generateSignKeyPair()
        let joinerDevice = try SodiumKit.generateSignKeyPair()
        let pending = pendingJoiner(
            memberHex: joinerMember.publicKey.twHex,
            deviceHex: joinerDevice.publicKey.twHex,
            certHashHex: Data(repeating: 0x33, count: 32).twHex)
        var captured: URLRequest?
        let client = stubClient { request in
            captured = request
            return (403, Data(#"{"error":"Approver is not an enrolled member"}"#.utf8))
        }
        let manager = EnrollmentManager(
            store: store, client: client, now: { self.fixedNow })

        do {
            _ = try await manager.approvePendingJoin(
                pending,
                presenceNonceHex: String(repeating: "ab", count: 32),
                presenceSignatureHex: String(repeating: "cd", count: 64))
            XCTFail("expected the 403 to surface")
        } catch let error as TinyWebClientError {
            XCTAssertEqual(error, .node(
                status: 403, message: "Approver is not an enrolled member"))
        }
        let request = try XCTUnwrap(captured)
        let fields = try jsonBody(of: request)
        XCTAssertEqual(fields["presence_nonce"] as? String,
                       String(repeating: "ab", count: 32))
        XCTAssertEqual(fields["presence_signature"] as? String,
                       String(repeating: "cd", count: 64))
    }

    // MARK: Joiner signing

    func testJoinerSignsVerifiablePresenceProof() throws {
        let store = InMemoryEnrollmentStore()
        let member = try SodiumKit.generateSignKeyPair()
        let device = try SodiumKit.generateSignKeyPair()
        try store.saveMemberSeed(member.seed)
        try store.saveDeviceSeed(device.seed)
        let pairingCode = "0123456789abcdef0123456789abcdef"
        try store.saveMeta(EnrollmentMeta(
            displayName: "Alex",
            deviceLabel: "Kid iPhone",
            memberPubkey: member.publicKey.twHex,
            devicePubkey: device.publicKey.twHex,
            phase: .pending,
            code: pairingCode,
            expiresAt: 1_700_000_600
        ))
        let client = stubClient { _ in (404, Data(#"{"error":"unexpected"}"#.utf8)) }
        let manager = EnrollmentManager(
            store: store, client: client, now: { self.fixedNow })

        let advertised = try manager.presenceServiceData()
        XCTAssertEqual(advertised, Presence.serviceData(forPairingCode: pairingCode))
        let servedName = try manager.presenceDisplayName()
        XCTAssertEqual(servedName, "Alex")

        let nonce = Data((0..<32).map { UInt8($0) })
        let parentKey = Data((64..<96).map { UInt8($0) })
        let signature = try manager.signPresenceProof(
            nonce: nonce, parentDevicePubkey: parentKey)
        XCTAssertEqual(signature.count, 64)
        let digest = try Digests.presenceDigest(
            nonce: nonce,
            enrollmentId: Presence.enrollmentId(forPairingCode: pairingCode),
            parentDevicePubkey: parentKey)
        XCTAssertTrue(SodiumKit.verifyDetached(
            signature: signature, message: digest, publicKey: device.publicKey))
        XCTAssertFalse(SodiumKit.verifyDetached(
            signature: signature, message: digest, publicKey: member.publicKey))
        // A different parent device key is a different transcript.
        let otherDigest = try Digests.presenceDigest(
            nonce: nonce,
            enrollmentId: Presence.enrollmentId(forPairingCode: pairingCode),
            parentDevicePubkey: Data(repeating: 0x99, count: 32))
        XCTAssertFalse(SodiumKit.verifyDetached(
            signature: signature, message: otherDigest, publicKey: device.publicKey))
    }

    // MARK: Plain failure wording

    func testPresenceFailureWording() {
        XCTAssertTrue(PresenceFailure.isStaleChallenge(
            nodeMessage: "Presence challenge expired"))
        XCTAssertTrue(PresenceFailure.isStaleChallenge(
            nodeMessage: "No live presence challenge"))
        XCTAssertTrue(PresenceFailure.isStaleChallenge(
            nodeMessage: "Presence nonce mismatch"))
        XCTAssertFalse(PresenceFailure.isStaleChallenge(
            nodeMessage: "Invalid presence signature"))
        XCTAssertEqual(
            PresenceFailure.message(nodeMessage: "Invalid presence signature"),
            "The box could not confirm you were together. Try again side by side.")
        XCTAssertEqual(
            PresenceFailure.message(nodeMessage: "Presence challenge expired"),
            "That took too long — try again.")
        XCTAssertNil(PresenceFailure.message(nodeMessage: "Internal error"))
        XCTAssertEqual(
            PresenceBluetoothState.bluetoothOff.parentMessage,
            "Turn on Bluetooth to approve in person.")
        let deniedParent = PresenceBluetoothState.permissionDenied.parentMessage ?? ""
        XCTAssertTrue(deniedParent.contains("Settings"))
        XCTAssertTrue(deniedParent.contains("TinyWeb"))
        let deniedJoiner = PresenceBluetoothState.permissionDenied.joinerMessage ?? ""
        XCTAssertTrue(deniedJoiner.contains("Settings"))
    }
}

import XCTest
@testable import TinyWeb

/// Bluetooth presence-proof joining: transcript known-answer
/// vectors (byte-identical to the Rust server's
/// `identity::presence_digest`), identity token + value layout,
/// the pending-enrollment matcher, RSSI bands, and the
/// presence-challenge / approve field shapes against a stub
/// transport. No network, no Keychain, no radio.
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

    // MARK: Identity token derivation (formerly advertisement service-data)

    func testTokenKnownAnswer() {
        let enrollmentId = Data((32..<64).map { UInt8($0) })
        let token = Presence.token(enrollmentId: enrollmentId)
        XCTAssertEqual(token.count, 8)
        XCTAssertEqual(token.twHex, "72dbb7336c767800")
        let fillData = Presence.token(
            enrollmentId: Data(repeating: 0xBB, count: 32))
        XCTAssertEqual(fillData.twHex, "4ca14526b2751b64")
    }

    func testTokenFromPairingCodeKnownAnswer() {
        let token = Presence.token(
            forPairingCode: "0123456789ABCDEF0123456789ABCDEF")
        XCTAssertEqual(token.twHex, "ed11014c1d5b43f1")
    }

    /// Fixed vector: the code_hash of
    /// "0123456789ABCDEF0123456789ABCDEF" is its enrollment id
    /// (SHA256 of the normalized code bytes). A hash-identified
    /// pending's expected token must equal the token derived
    /// from the raw code, so the joiner's advertised identity
    /// still matches.
    func testExpectedTokenFromCodeHashMatchesPairingCodeToken() {
        let codeHash = "3eb1bd439947eb762998e566ccc2e099c791118b2f40579cc4f7da2b5061b7f9"
        XCTAssertEqual(
            Presence.enrollmentId(
                forPairingCode: "0123456789ABCDEF0123456789ABCDEF").twHex,
            codeHash)
        let pending = PendingJoiner(
            code: "", displayName: "Alex", deviceLabel: "Kid iPhone",
            memberPubkey: String(repeating: "a", count: 64),
            devicePubkey: String(repeating: "b", count: 64),
            certHash: String(repeating: "c", count: 64),
            expiresAt: 1_700_000_600, inviteId: nil, codeHash: codeHash)
        XCTAssertTrue(pending.isHashIdentified)
        XCTAssertEqual(Presence.expectedToken(for: pending).twHex, "ed11014c1d5b43f1")
        XCTAssertEqual(
            Presence.expectedToken(for: pending),
            Presence.token(forPairingCode: "0123456789ABCDEF0123456789ABCDEF"))
        // Normalization is part of the vector: case and padding
        // of the raw code do not change the hash or the token.
        XCTAssertEqual(
            Presence.expectedToken(for: pending),
            Presence.token(forPairingCode: "  0123456789abcdef0123456789abcdef\n"))
        let identity = Presence.identityValue(
            forPairingCode: "0123456789ABCDEF0123456789ABCDEF", displayName: "Alex")
        XCTAssertEqual(
            Presence.matchPending(identityValue: identity, pending: [pending], inviteId: nil)?.codeHash,
            codeHash)
    }

    // MARK: Identity characteristic value layout

    func testIdentityValueLayoutTokenPlusNameRoundTrip() {
        let enrollmentId = Data((32..<64).map { UInt8($0) })
        let value = Presence.identityValue(enrollmentId: enrollmentId, displayName: "Alex")
        XCTAssertEqual(value.count, 8 + 4)
        XCTAssertEqual(value.prefix(8).twHex, "72dbb7336c767800")
        XCTAssertEqual(String(decoding: value.suffix(4), as: UTF8.self), "Alex")
        let parsed = Presence.parseIdentityValue(value)
        XCTAssertEqual(parsed?.token.twHex, "72dbb7336c767800")
        XCTAssertEqual(parsed?.displayName, "Alex")
        // Empty name and short values.
        let tokenOnly = Presence.identityValue(enrollmentId: enrollmentId, displayName: "")
        XCTAssertEqual(tokenOnly.count, 8)
        XCTAssertEqual(Presence.parseIdentityValue(tokenOnly)?.displayName, "")
        XCTAssertNil(Presence.parseIdentityValue(Data(repeating: 0x01, count: 7)))
        XCTAssertNil(Presence.identityValue(token: Data(repeating: 0x01, count: 7), displayName: "Alex"))
    }

    func testIdentityValueLongNameSurvivesOffsetReads() {
        let longName = String(repeating: "A", count: 56) // 8 + 56 = 64-byte value
        let value = Presence.identityValue(
            token: Data(repeating: 0xAB, count: 8), displayName: longName) ?? Data()
        XCTAssertEqual(value.count, 64)
        XCTAssertEqual(Presence.readSlice(value, offset: 0), value)
        XCTAssertEqual(Presence.readSlice(value, offset: 8), Data(longName.utf8))
        XCTAssertEqual(Presence.readSlice(value, offset: 63), Data([0x41]))
        XCTAssertEqual(Presence.readSlice(value, offset: 64), Data())
        XCTAssertNil(Presence.readSlice(value, offset: 65))
        // Reassembling slices yields the original value.
        var joined = Data()
        var offset = 0
        while let slice = Presence.readSlice(value, offset: offset), !slice.isEmpty {
            joined.append(slice.prefix(20)); offset += min(20, slice.count)
            if slice.count <= 20 { break }
        }
        XCTAssertEqual(joined, value)
    }

    // MARK: Matcher against pending enrollments

    private func matcherPending(code: String, inviteId: String?, name: String) -> PendingJoiner {
        PendingJoiner(
            code: code, displayName: name, deviceLabel: "Kid iPhone",
            memberPubkey: String(repeating: "a", count: 64),
            devicePubkey: String(repeating: "b", count: 64),
            certHash: String(repeating: "c", count: 64),
            expiresAt: 1_700_000_600, inviteId: inviteId)
    }

    func testMatcherMatchesTokenAndRejectsMismatch() {
        let invite = "0123456789abcdef0123456789abcdef"
        let alex = matcherPending(code: "pair-alex", inviteId: invite, name: "Alex")
        let sam = matcherPending(code: "pair-sam", inviteId: invite, name: "Sam")
        let identity = Presence.identityValue(forPairingCode: "pair-alex", displayName: "Alex")
        XCTAssertEqual(
            Presence.matchPending(identityValue: identity, pending: [alex, sam], inviteId: invite)?.code,
            "pair-alex")
        XCTAssertEqual(
            Presence.matchPending(identityValue: identity, pending: [alex, sam], inviteId: nil)?.code,
            "pair-alex")
        var flipped = identity; flipped[0] ^= 0xFF
        XCTAssertNil(Presence.matchPending(identityValue: flipped, pending: [alex, sam], inviteId: invite))
        XCTAssertNil(Presence.matchPending(identityValue: Data(repeating: 0, count: 4), pending: [alex], inviteId: invite))
    }

    func testMatcherHonoursInviteFilter() {
        let invite = "0123456789abcdef0123456789abcdef"
        let other = "fedcba9876543210fedcba9876543210"
        let alex = matcherPending(code: "pair-alex", inviteId: invite, name: "Alex")
        let identity = Presence.identityValue(forPairingCode: "pair-alex", displayName: "Alex")
        XCTAssertNil(Presence.matchPending(identityValue: identity, pending: [alex], inviteId: other))
        XCTAssertEqual(
            Presence.matchPending(identityValue: identity, pending: [alex], inviteId: invite)?.code,
            "pair-alex")
    }

    // MARK: Scanner candidate does not need advertisement service data

    func testScannerCandidateIgnoresAdvertisementServiceData() {
        let id = UUID()
        // A discovery is created from id + RSSI alone; there is no
        // service-data field to consult.
        let candidate = PresenceScanner.candidate(id: id, rssi: -55)
        XCTAssertEqual(candidate.id, id)
        XCTAssertEqual(candidate.rssi, -55)
        XCTAssertNil(candidate.name)
        XCTAssertNil(candidate.identityToken)
        XCTAssertFalse(candidate.isIdentityVerified)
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

    /// A hash-identified pending mints its challenge with
    /// `code_hash`, never an (empty) raw code.
    func testPresenceChallengeForHashPendingSendsCodeHash() async throws {
        let store = InMemoryEnrollmentStore()
        let parent = try makeParent(store: store)
        let codeHash = "86d54ff8342d2812326a985e02e33bf3c112732a1abac2d4a93c494e070946f9"
        let pending = PendingJoiner(
            code: "", displayName: "Alex", deviceLabel: "Kid iPhone",
            memberPubkey: String(repeating: "a", count: 64),
            devicePubkey: String(repeating: "b", count: 64),
            certHash: String(repeating: "c", count: 64),
            expiresAt: 1_700_000_600, codeHash: codeHash)
        let nonceHex = String(repeating: "ab", count: 32)
        var captured: URLRequest?
        let client = stubClient { request in
            captured = request
            return (200, Data(
                "{\"nonce\":\"\(nonceHex)\",\"expires_at\":1700000120}".utf8))
        }
        let manager = EnrollmentManager(
            store: store, client: client, now: { self.fixedNow })

        let challenge = try await manager.presenceChallenge(for: pending)

        XCTAssertEqual(challenge.nonce, nonceHex)
        let request = try XCTUnwrap(captured)
        XCTAssertTrue(request.url?.path.hasSuffix("/enroll/presence-challenge") == true)
        XCTAssertEqual(
            request.value(forHTTPHeaderField: "X-User-Pubkey"),
            parent.member.publicKey.twHex)
        let fields = try jsonBody(of: request)
        XCTAssertEqual(Set(fields.keys), ["code_hash"])
        XCTAssertEqual(fields["code_hash"] as? String, codeHash)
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
            "presence_nonce", "presence_signature", "approval_version",
        ])
        XCTAssertEqual(fields["approval_version"] as? Int, 2)
        XCTAssertEqual(fields["presence_nonce"] as? String, nonceHex)
        XCTAssertEqual(fields["presence_signature"] as? String, presenceSignatureHex)
        XCTAssertEqual(fields["approver_device_pubkey"] as? String,
                       parent.device.publicKey.twHex)
        // The approval signature still verifies over the
        // enrollment approval digest with the parent device key.
        let signatureHex = try XCTUnwrap(fields["signature"] as? String)
        let signature = try TinyWebHex.decode(signatureHex)
        let digest = try Digests.enrollmentApprovalDigestV2(
            memberPubkey: joinerMember.publicKey,
            devicePubkey: joinerDevice.publicKey,
            certHash: certHash, timestamp: fixedNow,
            roleByte: FamilyRole.user.enrollmentApprovalRoleByte,
            sponsorOrZero: Data(repeating: 0, count: 32))
        XCTAssertTrue(SodiumKit.verifyDetached(
            signature: signature, message: digest, publicKey: parent.device.publicKey))
    }

    /// A hash-identified pending is approved with `code_hash`,
    /// never an (empty) raw code; every other field is unchanged.
    func testApproveForHashPendingSendsCodeHash() async throws {
        let store = InMemoryEnrollmentStore()
        _ = try makeParent(store: store)
        let joinerMember = try SodiumKit.generateSignKeyPair()
        let joinerDevice = try SodiumKit.generateSignKeyPair()
        let codeHash = "86d54ff8342d2812326a985e02e33bf3c112732a1abac2d4a93c494e070946f9"
        let pending = PendingJoiner(
            code: "",
            displayName: "Alex",
            deviceLabel: "Kid iPhone",
            memberPubkey: joinerMember.publicKey.twHex,
            devicePubkey: joinerDevice.publicKey.twHex,
            certHash: Data(repeating: 0x33, count: 32).twHex,
            expiresAt: 1_700_000_600,
            codeHash: codeHash)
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
            presenceNonceHex: String(repeating: "ab", count: 32),
            presenceSignatureHex: String(repeating: "cd", count: 64))

        XCTAssertEqual(result.status, "approved")
        let request = try XCTUnwrap(captured)
        XCTAssertTrue(request.url?.path.hasSuffix("/enroll/approve") == true)
        let fields = try jsonBody(of: request)
        XCTAssertEqual(Set(fields.keys), [
            "code_hash", "timestamp", "signature",
            "approver_member_pubkey", "approver_device_pubkey",
            "presence_nonce", "presence_signature", "approval_version",
        ])
        XCTAssertEqual(fields["code_hash"] as? String, codeHash)
        XCTAssertNil(fields["code"])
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

        let advertised = try manager.presenceIdentityValue()
        XCTAssertEqual(advertised, Presence.identityValue(forPairingCode: pairingCode, displayName: "Alex"))
        XCTAssertEqual(try manager.presenceIdentityToken(), Presence.token(forPairingCode: pairingCode))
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

    // MARK: Radio trail + status plumbing

    func testBluetoothStatePlainLabels() {
        XCTAssertEqual(PresenceBluetoothState.ready.plainLabel, "Bluetooth ready")
        XCTAssertEqual(PresenceBluetoothState.bluetoothOff.plainLabel, "Bluetooth is off")
        XCTAssertEqual(
            PresenceBluetoothState.permissionDenied.plainLabel, "Bluetooth is off for TinyWeb")
        XCTAssertEqual(PresenceBluetoothState.unsupported.plainLabel, "Bluetooth not supported")
        XCTAssertEqual(PresenceBluetoothState.unknown.plainLabel, "Bluetooth starting")
        XCTAssertEqual(
            PresenceBluetoothState.failed("Bluetooth is restarting. Wait a moment, then try again.")
                .plainLabel,
            "Bluetooth is restarting. Wait a moment, then try again.")
    }

    func testPresenceTrailKeepsLastSixInOrder() {
        let scanner = PresenceScanner()
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        for index in 0..<8 {
            scanner.recordTrailEvent(
                "Event \(index)", at: base.addingTimeInterval(TimeInterval(index * 60)))
        }
        XCTAssertEqual(scanner.recentEvents.count, PresenceScanner.maxTrailEvents)
        XCTAssertEqual(scanner.recentEvents.count, 6)
        XCTAssertEqual(
            scanner.recentEvents.map(\.text),
            ["Event 2", "Event 3", "Event 4", "Event 5", "Event 6", "Event 7"])
        XCTAssertEqual(scanner.recentEvents.first?.date, base.addingTimeInterval(120))
        XCTAssertFalse(scanner.recentEvents[0].timeText.isEmpty)
    }

    func testScannerUpsertDiscoveryRefreshesRSSI() {
        let scanner = PresenceScanner()
        let id = UUID()
        scanner.upsertDiscovery(id: id, rssi: -80)
        scanner.upsertDiscovery(id: id, rssi: -55)
        XCTAssertEqual(scanner.discoveries.count, 1)
        XCTAssertEqual(scanner.discoveries.first?.id, id)
        XCTAssertEqual(scanner.discoveries.first?.rssi, -55)
        XCTAssertNil(scanner.discoveries.first?.identityToken)
    }

    func testDropCachedPeripheralRemovesDiscovery() {
        let scanner = PresenceScanner()
        let stale = UUID()
        let other = UUID()
        scanner.upsertDiscovery(id: stale, rssi: -60)
        scanner.upsertDiscovery(id: other, rssi: -70)
        scanner.dropCachedPeripheral(id: stale)
        XCTAssertEqual(scanner.discoveries.map(\.id), [other])
    }

    func testVerificationConnectTimeoutDropsCachedDiscovery() {
        let scanner = PresenceScanner()
        let stale = UUID()
        let other = UUID()
        scanner.upsertDiscovery(id: stale, rssi: -60)
        scanner.upsertDiscovery(id: other, rssi: -70)
        scanner.handleVerificationConnectTimeout(peripheralId: stale)
        XCTAssertEqual(scanner.discoveries.map(\.id), [other])
        XCTAssertEqual(
            scanner.recentEvents.last?.text, "That check took too long — will look again")
    }
}

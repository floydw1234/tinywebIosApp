import XCTest
@testable import TinyWeb

/// Parent-side join approval: approval digest KAT, the join
/// identification payload, and cert retention. Approving itself
/// always carries a Bluetooth presence proof and is covered in
/// `PresenceBluetoothTests`.
/// No network, no Keychain — same style as `SetupTests`.
final class EnrollmentApprovalTests: XCTestCase {

    private let fixedNow: UInt64 = 1_700_000_000

    override func setUp() {
        super.setUp()
        SodiumKit.initialize()
        TlsPinRejectionLog.shared.reset()
    }

    override func tearDown() {
        TlsPinRejectionLog.shared.reset()
        super.tearDown()
    }

    // MARK: Fixtures

    private func stubClient(
        tlsCertSha256: String? = nil,
        handler: @escaping (URLRequest) -> (status: Int, body: Data)
    ) -> TinyWebClient {
        TinyWebClient(
            configuration: TinyWebClientConfiguration(
                baseURL: URL(string: "https://node.test/api")!,
                apiKey: "unit-test-key",
                tlsCertSha256: tlsCertSha256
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

    /// A real joiner: fresh identity whose cert bytes the payload
    /// will carry, exactly as `begin()` would have sent them.
    private func makeJoiner(
        store: InMemoryEnrollmentStore, code: String = "abc123code"
    ) throws -> (payload: JoinPayload, cert: Data) {
        let member = try SodiumKit.generateSignKeyPair()
        let device = try SodiumKit.generateSignKeyPair()
        var cert = DeviceCertificate(
            memberPubkey: member.publicKey,
            devicePubkey: device.publicKey,
            label: "Kid iPhone",
            issuedAt: fixedNow,
            expiresAt: 0,
            signature: Data()
        )
        let digest = try Digests.deviceCertificateDigest(cert: cert)
        cert.signature = try SodiumKit.signDetached(
            message: digest, secretKey: member.secretKey)
        let certData = cert.encoded()
        let payload = JoinPayload(
            code: code,
            displayName: "Alex",
            deviceLabel: "Kid iPhone",
            memberPubkey: member.publicKey.twHex,
            devicePubkey: device.publicKey.twHex,
            deviceCertHex: certData.twHex
        )
        _ = store
        return (payload, certData)
    }

    // MARK: Digest KAT + cert retention

    /// Independent vector (python3 hashlib): fixed 0x11/0x22/0x33
    /// fills, timestamp 1_700_000_000. Recompute with:
    /// SHA256("TWENROLLAPPROVE\0" || member || device || certHash
    /// || u64le(timestamp)).
    func testEnrollmentApprovalDigestKnownAnswer() throws {
        let digest = try Digests.enrollmentApprovalDigest(
            memberPubkey: Data(repeating: 0x11, count: 32),
            devicePubkey: Data(repeating: 0x22, count: 32),
            certHash: Data(repeating: 0x33, count: 32),
            timestamp: 1_700_000_000
        )
        XCTAssertEqual(
            digest.twHex,
            "969968f80395fb01bf2143d2f09279a31da13db17ad3e7dcd8174fd569447612"
        )
        XCTAssertThrowsError(try Digests.enrollmentApprovalDigest(
            memberPubkey: Data(repeating: 0x11, count: 31),
            devicePubkey: Data(repeating: 0x22, count: 32),
            certHash: Data(repeating: 0x33, count: 32),
            timestamp: 1_700_000_000
        )) { XCTAssertEqual($0 as? DigestError, .invalidMemberPubkeyLength) }
        XCTAssertThrowsError(try Digests.enrollmentApprovalDigest(
            memberPubkey: Data(repeating: 0x11, count: 32),
            devicePubkey: Data(repeating: 0x22, count: 32),
            certHash: Data(repeating: 0x33, count: 31),
            timestamp: 1_700_000_000
        )) { XCTAssertEqual($0 as? DigestError, .invalidCertHashLength) }
    }

    /// Cross-check against the Rust `enrollment_approval_v2_known_answer`
    /// vector: fledgling role byte with a sponsor pubkey.
    func testEnrollmentApprovalDigestV2KnownAnswer() throws {
        let digest = try Digests.enrollmentApprovalDigestV2(
            memberPubkey: Data(repeating: 0x11, count: 32),
            devicePubkey: Data(repeating: 0x22, count: 32),
            certHash: Data(repeating: 0x33, count: 32),
            timestamp: 1_700_000_000,
            roleByte: FamilyRole.fledgling.enrollmentApprovalRoleByte,
            sponsorOrZero: Data(repeating: 0x44, count: 32)
        )
        XCTAssertEqual(
            digest.twHex,
            "bcced1d9d1347ea16d22384fca13e1dacc08ae7543b489650f0805960ffac4aa"
        )
        XCTAssertThrowsError(try Digests.enrollmentApprovalDigestV2(
            memberPubkey: Data(repeating: 0x11, count: 32),
            devicePubkey: Data(repeating: 0x22, count: 32),
            certHash: Data(repeating: 0x33, count: 32),
            timestamp: 1_700_000_000,
            roleByte: 0,
            sponsorOrZero: Data(repeating: 0, count: 31)
        )) { XCTAssertEqual($0 as? DigestError, .invalidIdLength("sponsor_or_zero")) }
    }

    /// Metas stored before `deviceCertHex` existed still decode.
    func testOldEnrollmentMetaWithoutCertStillDecodes() throws {
        let json = #"""
        {"displayName":"Alex","deviceLabel":"Kid iPhone",
         "memberPubkey":"aa","devicePubkey":"bb","phase":"pending",
         "code":"abc","expiresAt":42}
        """#
        let meta = try JSONDecoder().decode(
            EnrollmentMeta.self, from: Data(json.utf8))
        XCTAssertEqual(meta.displayName, "Alex")
        XCTAssertNil(meta.deviceCertHex)
    }

    /// `begin()` keeps the exact cert bytes it submitted.
    func testBeginStoresSubmittedCertBytes() async throws {
        let store = InMemoryEnrollmentStore()
        var submittedCertHex: String?
        let client = stubClient { request in
            if (request.url?.path ?? "").hasSuffix("/enroll/begin"),
               let body = request.httpBody,
               let fields = (try? JSONSerialization.jsonObject(with: body))
                   as? [String: Any] {
                submittedCertHex = fields["device_cert"] as? String
                let member = fields["member_pubkey"] as? String ?? ""
                let device = fields["device_pubkey"] as? String ?? ""
                return (200, Data("""
                    {"status":"pending","code":"code42","expires_at":1700000600,\
                    "member_pubkey":"\(member)","device_pubkey":"\(device)"}
                    """.utf8))
            }
            return (404, Data(#"{"error":"unexpected"}"#.utf8))
        }
        let manager = EnrollmentManager(
            store: store, client: client, now: { self.fixedNow })
        _ = try manager.createIdentity(
            displayName: "Alex", deviceLabel: "Kid iPhone")
        let result = try await manager.begin()
        XCTAssertEqual(result.code, "code42")
        let certHex = try XCTUnwrap(submittedCertHex)
        let meta = try XCTUnwrap(try manager.meta())
        XCTAssertEqual(meta.phase, .pending)
        XCTAssertEqual(meta.deviceCertHex, certHex)
        // The payload names the same code and bytes that were sent.
        let payload = try manager.joinPayload()
        XCTAssertEqual(payload.code, "code42")
        XCTAssertEqual(payload.deviceCertHex, certHex)
        let certHash = try payload.certHash()
        let expectedHash = Digests.sha256(try TinyWebHex.decode(certHex))
        XCTAssertEqual(certHash, expectedHash)
    }

    // MARK: Join payload (identification only — it never approves)

    func testJoinPayloadRoundTripAndTampering() throws {
        let (payload, _) = try makeJoiner(store: InMemoryEnrollmentStore())
        let text = try payload.encodedString()
        XCTAssertEqual(try JoinPayload.decoded(from: text), payload)
        // Leading/trailing whitespace from paste is tolerated.
        XCTAssertEqual(try JoinPayload.decoded(from: "  \(text)\n"), payload)

        // Wrong hex length must be refused.
        var wrongKey = payload
        wrongKey.memberPubkey = String(repeating: "ab", count: 31)
        XCTAssertThrowsError(try JoinPayload.decoded(
            from: wrongKey.encodedString()))
        // Empty field must be refused.
        var noName = payload
        noName.displayName = "   "
        XCTAssertThrowsError(try JoinPayload.decoded(
            from: noName.encodedString()))
        // Not JSON at all must be refused.
        XCTAssertThrowsError(try JoinPayload.decoded(from: "hello")) {
            XCTAssertEqual($0 as? JoinPayloadError, .invalidJSON)
        }
    }

    // MARK: Role/sponsor on begin + approve (box parse paths)

    func testEnrollBeginAndApproveCarryFledglingSponsor() async throws {
        var beginFields: [String: Any] = [:]
        var approveFields: [String: Any] = [:]
        let client = stubClient { request in
            let fields = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data()))
                as? [String: Any] ?? [:]
            if request.url?.path.hasSuffix("/enroll/begin") == true {
                beginFields = fields
                return (200, Data(#"{"status":"pending","code":"c1","expires_at":1,"member_pubkey":"aa","device_pubkey":"bb"}"#.utf8))
            }
            approveFields = fields
            return (200, Data(#"{"status":"approved","member_pubkey":"aa","device_pubkey":"bb","approver":"parent"}"#.utf8))
        }
        _ = try await client.enrollBegin(
            memberPubkeyHex: "aa", devicePubkeyHex: "bb", displayName: "Kid",
            deviceCertHex: "00", role: .fledgling, fledglingSponsorMemberPubkey: "cc")
        XCTAssertEqual(beginFields["is_fledgling"] as? Bool, true)
        XCTAssertEqual(beginFields["fledgling_sponsor_member_pubkey"] as? String, "cc")
        _ = try await client.enrollApprove(
            code: "c1", timestamp: 1, signatureHex: "00",
            approverMemberPubkeyHex: "dd", approverDevicePubkeyHex: "ee",
            presenceNonceHex: "00", presenceSignatureHex: "00",
            role: .fledgling, fledglingSponsorMemberPubkey: "cc")
        XCTAssertEqual(approveFields["role"] as? String, "fledgling")
        XCTAssertEqual(approveFields["fledgling_sponsor_member_pubkey"] as? String, "cc")
        XCTAssertEqual(approveFields["approval_version"] as? Int, 2)
    }

    func testEnrollApproveAlwaysPostsApprovalVersion2() async throws {
        var approveFields: [String: Any] = [:]
        let client = stubClient { request in
            approveFields = (try? JSONSerialization.jsonObject(
                with: request.httpBody ?? Data())) as? [String: Any] ?? [:]
            return (200, Data(#"{"status":"approved","member_pubkey":"aa","device_pubkey":"bb","approver":"parent"}"#.utf8))
        }
        _ = try await client.enrollApprove(
            code: "c1", timestamp: 1, signatureHex: "00",
            approverMemberPubkeyHex: "dd", approverDevicePubkeyHex: "ee",
            presenceNonceHex: "00", presenceSignatureHex: "00")
        XCTAssertEqual(approveFields["approval_version"] as? Int, 2)
    }

    func testApprovePendingJoinFledglingWithoutSponsorBlocked() async throws {
        let store = InMemoryEnrollmentStore()
        let parentMember = try SodiumKit.generateSignKeyPair()
        let parentDevice = try SodiumKit.generateSignKeyPair()
        try store.saveMemberSeed(parentMember.seed)
        try store.saveDeviceSeed(parentDevice.seed)
        try store.saveMeta(EnrollmentMeta(
            displayName: "Parent",
            deviceLabel: "Parent iPhone",
            memberPubkey: parentMember.publicKey.twHex,
            devicePubkey: parentDevice.publicKey.twHex,
            phase: .enrolled))
        let client = stubClient { _ in
            XCTFail("approve must not be sent without a fledgling sponsor")
            return (404, Data(#"{"error":"unexpected"}"#.utf8))
        }
        let manager = EnrollmentManager(store: store, client: client, now: { self.fixedNow })
        let pending = PendingJoiner(
            code: "abc",
            displayName: "Kid",
            deviceLabel: "Phone",
            memberPubkey: String(repeating: "a", count: 64),
            devicePubkey: String(repeating: "b", count: 64),
            certHash: String(repeating: "c", count: 64),
            expiresAt: 0)
        do {
            _ = try await manager.approvePendingJoin(
                pending,
                presenceNonceHex: String(repeating: "ab", count: 32),
                presenceSignatureHex: String(repeating: "cd", count: 64),
                role: .fledgling, fledglingSponsorMemberPubkey: nil)
            XCTFail("expected fledgling without sponsor to be refused")
        } catch let error as TinyWebClientError {
            if case .decoding(let message) = error {
                XCTAssertTrue(message.contains("sponsor"))
            } else {
                XCTFail("unexpected error \(error)")
            }
        }
    }

    // MARK: Setup TLS pin: presented leaf, reply-hash guard

    private static let nodeHash = String(repeating: "aa", count: 32)
    private static let edgeHash = String(repeating: "bb", count: 32)

    /// (a) Tunnel case: the node publishes H_node but the route
    /// presents H_edge != H_node. The learn step must succeed
    /// and store H_edge, never H_node.
    func testEnsureBoxTlsFingerprintTunnelPinsPresentedLeaf() async throws {
        let store = InMemoryEnrollmentStore()
        let client = stubClient { request in
            if (request.url?.path ?? "").hasSuffix("/node/info") {
                return (200, Data(
                    "{\"tls_cert_sha256\":\"\(Self.nodeHash)\"}".utf8))
            }
            return (404, Data(#"{"error":"unexpected"}"#.utf8))
        }
        let manager = EnrollmentManager(
            store: store, client: client, now: { self.fixedNow })
        manager.presentedFingerprintProbeForTesting = { _ in Self.edgeHash }
        _ = try manager.createIdentity(
            displayName: "Alex", deviceLabel: "Kid iPhone")

        await manager.ensureBoxTlsFingerprint()

        let meta = try XCTUnwrap(try manager.meta())
        XCTAssertEqual(meta.tlsCertSha256, Self.edgeHash)
        XCTAssertEqual(
            manager.client.configuration.tlsCertSha256, Self.edgeHash)
    }

    /// Direct route: presented == published, so the same pin is
    /// learned either way.
    func testEnsureBoxTlsFingerprintDirectPinsPresentedLeaf() async throws {
        let store = InMemoryEnrollmentStore()
        let client = stubClient { request in
            if (request.url?.path ?? "").hasSuffix("/node/info") {
                return (200, Data(
                    "{\"tls_cert_sha256\":\"\(Self.nodeHash)\"}".utf8))
            }
            return (404, Data(#"{"error":"unexpected"}"#.utf8))
        }
        let manager = EnrollmentManager(
            store: store, client: client, now: { self.fixedNow })
        manager.presentedFingerprintProbeForTesting = { _ in Self.nodeHash }
        _ = try manager.createIdentity(
            displayName: "Alex", deviceLabel: "Kid iPhone")

        await manager.ensureBoxTlsFingerprint()

        XCTAssertEqual(try manager.meta()?.tlsCertSha256, Self.nodeHash)
    }

    /// (b) With a pin already stored, the learn step does not
    /// replace it — neither with a differing published hash nor
    /// with a differing presented fingerprint.
    func testEnsureBoxTlsFingerprintKeepsEstablishedPin() async throws {
        let store = InMemoryEnrollmentStore()
        let client = stubClient { request in
            if (request.url?.path ?? "").hasSuffix("/node/info") {
                return (200, Data(
                    "{\"tls_cert_sha256\":\"\(Self.nodeHash)\"}".utf8))
            }
            return (404, Data(#"{"error":"unexpected"}"#.utf8))
        }
        let manager = EnrollmentManager(
            store: store, client: client, now: { self.fixedNow })
        manager.presentedFingerprintProbeForTesting = { _ in Self.nodeHash }
        _ = try manager.createIdentity(
            displayName: "Alex", deviceLabel: "Kid iPhone")
        try manager.rememberTlsCertSha256(Self.edgeHash)

        await manager.ensureBoxTlsFingerprint()

        XCTAssertEqual(try manager.meta()?.tlsCertSha256, Self.edgeHash)
        XCTAssertEqual(
            manager.client.configuration.tlsCertSha256, Self.edgeHash)
    }

    /// Addendum 2 (1): a stored pin that was never applied to
    /// the client (manager rebuilt from an unpinned template)
    /// is applied by `ensureBoxTlsFingerprint()`.
    func testEnsureBoxTlsFingerprintAppliesStoredPinToUnpinnedClient() async throws {
        let store = InMemoryEnrollmentStore()
        try store.saveMeta(EnrollmentMeta(
            displayName: "Alex", deviceLabel: "Kid iPhone",
            memberPubkey: String(repeating: "a", count: 64),
            devicePubkey: String(repeating: "b", count: 64),
            phase: .enrolled, tlsCertSha256: Self.edgeHash))
        let client = stubClient { request in
            if (request.url?.path ?? "").hasSuffix("/node/info") {
                return (200, Data(
                    "{\"tls_cert_sha256\":\"\(Self.nodeHash)\"}".utf8))
            }
            return (404, Data(#"{"error":"unexpected"}"#.utf8))
        }
        let manager = EnrollmentManager(
            store: store, client: client, now: { self.fixedNow })
        manager.presentedFingerprintProbeForTesting = { _ in Self.nodeHash }
        XCTAssertNil(manager.client.configuration.tlsCertSha256)

        await manager.ensureBoxTlsFingerprint()

        XCTAssertEqual(
            manager.client.configuration.tlsCertSha256, Self.edgeHash)
        XCTAssertEqual(try manager.meta()?.tlsCertSha256, Self.edgeHash)
    }

    /// Addendum 2 (2): when the client already carries the
    /// stored pin, `ensureBoxTlsFingerprint()` changes nothing.
    func testEnsureBoxTlsFingerprintLeavesMatchingClientPinUnchanged() async throws {
        let store = InMemoryEnrollmentStore()
        try store.saveMeta(EnrollmentMeta(
            displayName: "Alex", deviceLabel: "Kid iPhone",
            memberPubkey: String(repeating: "a", count: 64),
            devicePubkey: String(repeating: "b", count: 64),
            phase: .enrolled, tlsCertSha256: Self.edgeHash))
        let client = stubClient(tlsCertSha256: Self.edgeHash) { request in
            if (request.url?.path ?? "").hasSuffix("/node/info") {
                return (200, Data(
                    "{\"tls_cert_sha256\":\"\(Self.nodeHash)\"}".utf8))
            }
            return (404, Data(#"{"error":"unexpected"}"#.utf8))
        }
        let manager = EnrollmentManager(
            store: store, client: client, now: { self.fixedNow })
        manager.presentedFingerprintProbeForTesting = { _ in Self.nodeHash }
        let configurationBefore = manager.client.configuration

        await manager.ensureBoxTlsFingerprint()

        XCTAssertEqual(manager.client.configuration, configurationBefore)
        XCTAssertEqual(try manager.meta()?.tlsCertSha256, Self.edgeHash)
    }

    /// Addendum 2 (3): a Keychain load failure still fails
    /// closed — no pin is learned and the client's existing
    /// pin is not downgraded away.
    func testEnsureBoxTlsFingerprintKeychainFailureFailsClosed() async throws {
        let store = LoadMetaFailingEnrollmentStore()
        let client = stubClient(tlsCertSha256: Self.edgeHash) { request in
            if (request.url?.path ?? "").hasSuffix("/node/info") {
                return (200, Data(
                    "{\"tls_cert_sha256\":\"\(Self.nodeHash)\"}".utf8))
            }
            return (404, Data(#"{"error":"unexpected"}"#.utf8))
        }
        let manager = EnrollmentManager(
            store: store, client: client, now: { self.fixedNow })
        manager.presentedFingerprintProbeForTesting = { _ in Self.nodeHash }
        let configurationBefore = manager.client.configuration

        await manager.ensureBoxTlsFingerprint()

        XCTAssertEqual(manager.client.configuration, configurationBefore)
        XCTAssertEqual(
            manager.client.configuration.tlsCertSha256, Self.edgeHash)
    }

    /// Addendum 2, second spot: `managerForFamily` builds the
    /// per-family client from the template, so the family's
    /// own stored pin must be applied at construction.
    func testManagerForFamilyAppliesTargetFamilyStoredPin() throws {
        let targetStore = InMemoryEnrollmentStore()
        try targetStore.saveMeta(EnrollmentMeta(
            displayName: "Bee", deviceLabel: "Kid iPhone",
            memberPubkey: String(repeating: "a", count: 64),
            devicePubkey: String(repeating: "b", count: 64),
            phase: .enrolled, tlsCertSha256: Self.edgeHash))
        let templateClient = stubClient(tlsCertSha256: Self.nodeHash) { _ in
            (404, Data(#"{"error":"unexpected"}"#.utf8))
        }
        let template = EnrollmentManager(
            store: InMemoryEnrollmentStore(), client: templateClient,
            now: { self.fixedNow })

        let familyManager = template.managerForFamily(
            store: targetStore,
            nodeURL: URL(string: "https://node-b.test/api")!)

        XCTAssertEqual(
            familyManager.client.configuration.baseURL,
            URL(string: "https://node-b.test/api")!)
        XCTAssertEqual(
            familyManager.client.configuration.tlsCertSha256, Self.edgeHash)
    }

    /// Hosted trust: a fresh family (no meta yet, or a meta
    /// with no pin) must inherit nothing from the template
    /// family's pin — it learns its own trust from its own
    /// route, which on a public-name route means no pin at all.
    func testManagerForFamilyInheritsNothingFromTemplatePin() throws {
        let templateClient = stubClient(tlsCertSha256: Self.nodeHash) { _ in
            (404, Data(#"{"error":"unexpected"}"#.utf8))
        }
        let template = EnrollmentManager(
            store: InMemoryEnrollmentStore(), client: templateClient,
            now: { self.fixedNow })

        // No meta in the target store at all.
        let freshManager = template.managerForFamily(
            store: InMemoryEnrollmentStore(),
            nodeURL: URL(string: "https://home.tinyweb.win/api")!)
        XCTAssertNil(freshManager.client.configuration.tlsCertSha256)

        // A meta with no pin: still nothing inherited.
        let unpinnedStore = InMemoryEnrollmentStore()
        try unpinnedStore.saveMeta(EnrollmentMeta(
            displayName: "Bee", deviceLabel: "Kid iPhone",
            memberPubkey: String(repeating: "a", count: 64),
            devicePubkey: String(repeating: "b", count: 64),
            phase: .keys, tlsCertSha256: nil))
        let unpinnedManager = template.managerForFamily(
            store: unpinnedStore,
            nodeURL: URL(string: "https://home.tinyweb.win/api")!)
        XCTAssertNil(unpinnedManager.client.configuration.tlsCertSha256)
        XCTAssertNotEqual(
            unpinnedManager.client.configuration.tlsCertSha256, Self.nodeHash)
    }

    /// (b) `begin()`: a reply `tls_cert_sha256` differing from
    /// the established presented pin must not replace it.
    func testBeginReplyHashDoesNotOverwriteEstablishedPin() async throws {
        let store = InMemoryEnrollmentStore()
        let client = stubClient { request in
            if (request.url?.path ?? "").hasSuffix("/enroll/begin") {
                return (200, Data("""
                    {"status":"pending","code":"code42","expires_at":1700000600,\
                    "member_pubkey":"aa","device_pubkey":"bb",\
                    "tls_cert_sha256":"\(Self.nodeHash)"}
                    """.utf8))
            }
            return (404, Data(#"{"error":"unexpected"}"#.utf8))
        }
        let manager = EnrollmentManager(
            store: store, client: client, now: { self.fixedNow })
        _ = try manager.createIdentity(
            displayName: "Alex", deviceLabel: "Kid iPhone")
        try manager.rememberTlsCertSha256(Self.edgeHash)

        _ = try await manager.begin()

        XCTAssertEqual(try manager.meta()?.tlsCertSha256, Self.edgeHash)
        XCTAssertEqual(
            manager.client.configuration.tlsCertSha256, Self.edgeHash)
    }

    /// `begin()` with no established pin must NOT adopt the reply
    /// hash: a reply is a cross-check only, never a pin source.
    func testBeginReplyHashNotAdoptedWhenNoPinEstablished() async throws {
        let store = InMemoryEnrollmentStore()
        let client = stubClient { request in
            if (request.url?.path ?? "").hasSuffix("/enroll/begin") {
                return (200, Data("""
                    {"status":"pending","code":"code42","expires_at":1700000600,\
                    "member_pubkey":"aa","device_pubkey":"bb",\
                    "tls_cert_sha256":"\(Self.nodeHash)"}
                    """.utf8))
            }
            if (request.url?.path ?? "").hasSuffix("/node/info") {
                return (404, Data(#"{"error":"no info"}"#.utf8))
            }
            return (404, Data(#"{"error":"unexpected"}"#.utf8))
        }
        let manager = EnrollmentManager(
            store: store, client: client, now: { self.fixedNow })
        _ = try manager.createIdentity(
            displayName: "Alex", deviceLabel: "Kid iPhone")

        _ = try await manager.begin()

        XCTAssertNil(try manager.meta()?.tlsCertSha256)
    }

    /// William's scenario: founding under total learn failure.
    /// The presented probe returns nil AND node/info throws, so
    /// setup runs unpinned; the founder reply carries the node's
    /// published hash, but the saved meta pin must be nil.
    func testSetupFounderUnderTotalLearnFailureStoresNoPin() async throws {
        let store = InMemoryEnrollmentStore()
        let client = stubClient { request in
            let path = request.url?.path ?? ""
            if path.hasSuffix("/node/info") {
                return (500, Data(#"{"error":"info unavailable"}"#.utf8))
            }
            if path.hasSuffix("/setup/founder") {
                return (200, Data("""
                    {"member_pubkey":"aa","device_pubkey":"bb",\
                    "tls_cert_sha256":"\(Self.nodeHash)"}
                    """.utf8))
            }
            return (404, Data(#"{"error":"unexpected"}"#.utf8))
        }
        let manager = EnrollmentManager(
            store: store, client: client, now: { self.fixedNow })
        manager.presentedFingerprintProbeForTesting = { _ in nil }

        let outcome = try await manager.setupFounder(
            displayName: "Founder Parent", deviceLabel: "Parent iPhone")

        XCTAssertNil(outcome.meta.tlsCertSha256)
        XCTAssertNil(try manager.meta()?.tlsCertSha256)
        XCTAssertNotEqual(try manager.meta()?.tlsCertSha256, Self.nodeHash)
    }

    // MARK: Heal (Change 3)

    private func healManager(
        store: InMemoryEnrollmentStore, presented: String?
    ) throws -> EnrollmentManager {
        let client = stubClient { _ in
            (404, Data(#"{"error":"unexpected"}"#.utf8))
        }
        let manager = EnrollmentManager(
            store: store, client: client, now: { self.fixedNow })
        manager.presentedFingerprintProbeForTesting = { _ in presented }
        _ = try manager.createIdentity(
            displayName: "Alex", deviceLabel: "Kid iPhone")
        try manager.rememberTlsCertSha256(Self.nodeHash)
        return manager
    }

    func testHealReplacesWrongPinWithPresentedAfterRejection() async throws {
        let store = InMemoryEnrollmentStore()
        let manager = try healManager(store: store, presented: Self.edgeHash)
        TlsPinRejectionLog.shared.record(
            expected: Self.nodeHash, actual: Self.edgeHash,
            baseURL: try XCTUnwrap(manager.client.configuration.baseURL))

        let healed = await manager.healTlsPinIfRejected()

        XCTAssertTrue(healed)
        XCTAssertEqual(try manager.meta()?.tlsCertSha256, Self.edgeHash)
        XCTAssertEqual(
            manager.client.configuration.tlsCertSha256, Self.edgeHash)
        let reprobed = await manager.reprobePresentedPin()
        XCTAssertEqual(reprobed, Self.edgeHash)
    }

    func testHealWithoutRejectionDoesNothing() async throws {
        let store = InMemoryEnrollmentStore()
        let manager = try healManager(store: store, presented: Self.edgeHash)

        let healed = await manager.healTlsPinIfRejected()

        XCTAssertFalse(healed)
        XCTAssertEqual(try manager.meta()?.tlsCertSha256, Self.nodeHash)
    }

    func testHealWithSamePresentedDoesNothing() async throws {
        let store = InMemoryEnrollmentStore()
        let manager = try healManager(store: store, presented: Self.nodeHash)
        TlsPinRejectionLog.shared.record(
            expected: Self.nodeHash, actual: Self.nodeHash,
            baseURL: try XCTUnwrap(manager.client.configuration.baseURL))

        let healed = await manager.healTlsPinIfRejected()

        XCTAssertFalse(healed)
        XCTAssertEqual(try manager.meta()?.tlsCertSha256, Self.nodeHash)
    }

    /// (a)+(3) Founder setup behind a tunnel: the probe learns
    /// H_edge, and the founder reply's H_node must not overwrite
    /// it in the enrolled meta.
    func testSetupFounderReplyHashDoesNotOverwritePresentedPin() async throws {
        let store = InMemoryEnrollmentStore()
        let client = stubClient { request in
            let path = request.url?.path ?? ""
            if path.hasSuffix("/node/info") {
                return (200, Data(
                    "{\"tls_cert_sha256\":\"\(Self.nodeHash)\"}".utf8))
            }
            if path.hasSuffix("/setup/founder") {
                return (200, Data("""
                    {"member_pubkey":"aa","device_pubkey":"bb",\
                    "tls_cert_sha256":"\(Self.nodeHash)"}
                    """.utf8))
            }
            return (404, Data(#"{"error":"unexpected"}"#.utf8))
        }
        let manager = EnrollmentManager(
            store: store, client: client, now: { self.fixedNow })
        manager.presentedFingerprintProbeForTesting = { _ in Self.edgeHash }

        let outcome = try await manager.setupFounder(
            displayName: "Founder Parent", deviceLabel: "Parent iPhone")

        XCTAssertEqual(outcome.meta.tlsCertSha256, Self.edgeHash)
        XCTAssertEqual(try manager.meta()?.tlsCertSha256, Self.edgeHash)
    }

    func testJoinApprovalSuperUserNotSelectableForNonFounder() {
        XCTAssertEqual(
            FamilyPermissions.joinApprovalOfferedRoles,
            [.user, .superUser, .fledgling])
        XCTAssertEqual(
            FamilyPermissions.joinApprovalSelectableRoles(approverIsFounder: true),
            [.user, .superUser, .fledgling])
        XCTAssertEqual(
            FamilyPermissions.joinApprovalSelectableRoles(approverIsFounder: false),
            [.user, .fledgling])
        XCTAssertFalse(
            FamilyPermissions.joinApprovalSelectableRoles(approverIsFounder: false)
                .contains(.superUser))
    }

}

/// An `EnrollmentStoring` whose every load fails, standing in
/// for a Keychain error in the fail-closed tests.
private final class LoadMetaFailingEnrollmentStore: EnrollmentStoring {
    func saveMemberSeed(_ seed: Data) throws {
        throw KeychainStoreError.osStatus(-1)
    }
    func loadMemberSeed() throws -> Data? {
        throw KeychainStoreError.osStatus(-1)
    }
    func saveDeviceSeed(_ seed: Data) throws {
        throw KeychainStoreError.osStatus(-1)
    }
    func loadDeviceSeed() throws -> Data? {
        throw KeychainStoreError.osStatus(-1)
    }
    func saveMeta(_ meta: EnrollmentMeta) throws {
        throw KeychainStoreError.osStatus(-1)
    }
    func loadMeta() throws -> EnrollmentMeta? {
        throw KeychainStoreError.osStatus(-1)
    }
    func resetEnrollment() throws {
        throw KeychainStoreError.osStatus(-1)
    }
}

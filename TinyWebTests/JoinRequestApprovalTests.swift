import XCTest
@testable import TinyWeb

/// Parent-side join flow: signed `GET /enroll/pending` lookup
/// by pairing code (the manager seam the invite-keyed lookup is
/// built on). The lookup only identifies a joiner; approving
/// needs the Bluetooth presence proof and is covered in
/// `PresenceBluetoothTests`. The invite-keyed AppModel flow is
/// covered in `InviteJoinFlowTests`.
/// No network, no Keychain — same style as `SetupTests`.
final class JoinRequestApprovalTests: XCTestCase {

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

    private func makeJoiner() throws -> (member: TWSignKeyPair, device: TWSignKeyPair, certHash: Data) {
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
        cert.signature = try SodiumKit.signDetached(message: digest, secretKey: member.secretKey)
        return (member, device, Digests.sha256(cert.encoded()))
    }

    private func pendingBody(
        joiner: (member: TWSignKeyPair, device: TWSignKeyPair, certHash: Data),
        code: String
    ) -> Data {
        Data("""
            {"status":"pending","display_name":"Alex","device_label":"Kid iPhone",\
            "member_pubkey":"\(joiner.member.publicKey.twHex)",\
            "device_pubkey":"\(joiner.device.publicKey.twHex)",\
            "cert_hash":"\(joiner.certHash.twHex)","expires_at":1700000600}
            """.utf8)
    }

    @MainActor
    private func makeModel(store: InMemoryEnrollmentStore, client: TinyWebClient) -> AppModel {
        let manager = EnrollmentManager(store: store, client: client, now: { self.fixedNow })
        let sessions = GroupSessionManager(
            identityProvider: { try manager.identity() },
            stateFileURL: FileManager.default.temporaryDirectory
                .appendingPathComponent("tw-join-\(UUID().uuidString).json")
        )
        return AppModel(
            enrollmentManager: manager,
            groupSessions: sessions,
            configuration: client.configuration
        )
    }

    // MARK: Manager lookup

    func testLookupPendingJoinIsSignedAndReturnsJoiner() async throws {
        let store = InMemoryEnrollmentStore()
        let parent = try makeParent(store: store)
        let joiner = try makeJoiner()
        var captured: URLRequest?
        let client = stubClient { request in
            captured = request
            return (200, self.pendingBody(joiner: joiner, code: "abc123"))
        }
        let manager = EnrollmentManager(store: store, client: client, now: { self.fixedNow })

        let pending = try await manager.lookupPendingJoin(code: "  abc123 ")

        XCTAssertEqual(pending.displayName, "Alex")
        XCTAssertEqual(pending.deviceLabel, "Kid iPhone")
        XCTAssertEqual(pending.memberPubkey, joiner.member.publicKey.twHex)
        XCTAssertEqual(pending.certHash, joiner.certHash.twHex)
        XCTAssertEqual(pending.expiresAt, 1_700_000_600)

        let request = try XCTUnwrap(captured)
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertTrue(request.url?.path.hasSuffix("/enroll/pending") == true)
        XCTAssertEqual(request.url?.query, "code=abc123")
        // Signed as the parent (TWREQUEST, member key).
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-User-Pubkey"),
                       parent.member.publicKey.twHex)
        let timestamp = try XCTUnwrap(request.value(forHTTPHeaderField: "X-Timestamp"))
        let signature = try TinyWebHex.decode(
            XCTUnwrap(request.value(forHTTPHeaderField: "X-Signature")))
        let nonce = try TinyWebHex.decode(
            XCTUnwrap(request.value(forHTTPHeaderField: "X-Nonce")))
        XCTAssertEqual(nonce.count, 16)
        let digest = Digests.requestDigest(
            method: "GET", path: "/enroll/pending", query: "code=abc123",
            timestamp: timestamp, memberPubkey: parent.member.publicKey,
            nonce: nonce)
        XCTAssertTrue(SodiumKit.verifyDetached(
            signature: signature, message: digest, publicKey: parent.member.publicKey))
    }

    func testLookupPendingJoinPlainErrorsForWrongExpiredAndUsedCodes() async throws {
        let store = InMemoryEnrollmentStore()
        _ = try makeParent(store: store)
        for (status, isUsed) in [("unknown", false), ("expired", false), ("approved", true)] {
            let client = stubClient { _ in (200, Data("{\"status\":\"\(status)\"}".utf8)) }
            let manager = EnrollmentManager(store: store, client: client, now: { self.fixedNow })
            do {
                _ = try await manager.lookupPendingJoin(code: "abc123")
                XCTFail("expected refusal for \(status)")
            } catch let error as ApproveJoinError {
                if isUsed {
                    XCTAssertEqual(error, .codeAlreadyUsed)
                } else if case .codeUnknownOrExpired(let message) = error {
                    XCTAssertFalse(message.isEmpty)
                } else {
                    XCTFail("expected codeUnknownOrExpired for \(status), got \(error)")
                }
            }
        }
        // Empty code never reaches the node.
        var calls = 0
        let client = stubClient { _ in calls += 1; return (200, Data("{}".utf8)) }
        let manager = EnrollmentManager(store: store, client: client, now: { self.fixedNow })
        do {
            _ = try await manager.lookupPendingJoin(code: "   ")
            XCTFail("expected refusal for empty code")
        } catch let error as ApproveJoinError {
            guard case .codeUnknownOrExpired = error else {
                return XCTFail("expected codeUnknownOrExpired, got \(error)")
            }
        }
        XCTAssertEqual(calls, 0)
    }

    func testLookupPendingJoinSurfacesNodeRefusalAndNotEnrolled() async throws {
        let store = InMemoryEnrollmentStore()
        _ = try makeParent(store: store)
        let forbidden = stubClient { _ in
            (403, Data(#"{"error":"Not enrolled"}"#.utf8))
        }
        let manager = EnrollmentManager(store: store, client: forbidden, now: { self.fixedNow })
        do {
            _ = try await manager.lookupPendingJoin(code: "abc123")
            XCTFail("expected the 403 to surface")
        } catch let error as TinyWebClientError {
            XCTAssertEqual(error, .node(status: 403, message: "Not enrolled"))
        }

        let quiet = EnrollmentManager(
            store: InMemoryEnrollmentStore(), client: forbidden, now: { self.fixedNow })
        do {
            _ = try await quiet.lookupPendingJoin(code: "abc123")
            XCTFail("expected a not-enrolled refusal")
        } catch let error as ApproveJoinError {
            XCTAssertEqual(error, .notEnrolled)
        }
    }

    func testApprovePendingJoinWithPresenceSignsWithDeviceKeyAndPostsProof() async throws {
        let store = InMemoryEnrollmentStore()
        let parent = try makeParent(store: store)
        let joiner = try makeJoiner()
        var approveRequest: URLRequest?
        let client = stubClient { request in
            if (request.url?.path ?? "").hasSuffix("/enroll/approve") {
                approveRequest = request
                return (200, Data("""
                    {"status":"approved","member_pubkey":"\(joiner.member.publicKey.twHex)",\
                    "device_pubkey":"\(joiner.device.publicKey.twHex)","approver":"parent"}
                    """.utf8))
            }
            return (200, self.pendingBody(joiner: joiner, code: "abc123"))
        }
        let manager = EnrollmentManager(store: store, client: client, now: { self.fixedNow })
        let pending = try await manager.lookupPendingJoin(code: "abc123")
        let nonceHex = String(repeating: "ab", count: 32)
        let presenceSignatureHex = String(repeating: "cd", count: 64)

        let result = try await manager.approvePendingJoin(
            pending,
            presenceNonceHex: nonceHex,
            presenceSignatureHex: presenceSignatureHex)

        XCTAssertEqual(result.status, "approved")
        let request = try XCTUnwrap(approveRequest)
        let fields = try XCTUnwrap(
            (try JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody))) as? [String: Any])
        XCTAssertEqual(fields["code"] as? String, "abc123")
        XCTAssertEqual(fields["approver_member_pubkey"] as? String, parent.member.publicKey.twHex)
        XCTAssertEqual(fields["approver_device_pubkey"] as? String, parent.device.publicKey.twHex)
        XCTAssertEqual(fields["presence_nonce"] as? String, nonceHex)
        XCTAssertEqual(fields["presence_signature"] as? String, presenceSignatureHex)
        let signature = try TinyWebHex.decode(XCTUnwrap(fields["signature"] as? String))
        XCTAssertEqual(fields["approval_version"] as? Int, 2)
        let digest = try Digests.enrollmentApprovalDigestV2(
            memberPubkey: joiner.member.publicKey,
            devicePubkey: joiner.device.publicKey,
            certHash: joiner.certHash,
            timestamp: fixedNow,
            roleByte: FamilyRole.user.enrollmentApprovalRoleByte,
            sponsorOrZero: Data(repeating: 0, count: 32))
        XCTAssertTrue(SodiumKit.verifyDetached(
            signature: signature, message: digest, publicKey: parent.device.publicKey))
        XCTAssertFalse(SodiumKit.verifyDetached(
            signature: signature, message: digest, publicKey: parent.member.publicKey))
    }

    // MARK: Allow button is the only approval path

    @MainActor
    func testRememberingJoinerApprovesNobodyAndAllowFailureStaysOnRow() async throws {
        let store = InMemoryEnrollmentStore()
        _ = try makeParent(store: store)
        var paths: [String] = []
        let client = stubClient { request in
            let path = request.url?.path ?? ""
            paths.append(path)
            if path.hasSuffix("/enroll/presence-challenge") {
                return (200, Data("""
                    {"nonce":"\(String(repeating: "ab", count: 32))","expires_at":4102444800}
                    """.utf8))
            }
            return (404, Data(#"{"error":"unexpected"}"#.utf8))
        }
        let model = makeModel(store: store, client: client)
        let code = "00112233445566778899aabbccddeeff"
        let pending = PendingJoiner(
            code: code,
            displayName: "Alex",
            deviceLabel: "Kid iPhone",
            memberPubkey: String(repeating: "a", count: 64),
            devicePubkey: String(repeating: "b", count: 64),
            certHash: String(repeating: "c", count: 64),
            expiresAt: 4_102_444_800
        )
        let nearby = NearbyJoiner(
            pending: pending, peripheralId: UUID(), displayName: "Alex", rssi: -50)

        // Remembering/showing the joiner must not run any
        // presence exchange or approval.
        model.rememberPendingJoiner(pending)
        XCTAssertFalse(paths.contains { $0.hasSuffix("/enroll/presence-challenge") })
        XCTAssertFalse(paths.contains { $0.hasSuffix("/enroll/approve") })
        XCTAssertNil(model.joinApprovalError(for: nearby))

        // The Allow action is the one approval path: it mints
        // the server challenge, then the exchange fails here
        // (no Bluetooth central in tests), so no approval is
        // submitted and the plain failure lands on this
        // joiner's row with the button left available to retry.
        await model.approveNearbyJoin(nearby)

        XCTAssertTrue(paths.contains { $0.hasSuffix("/enroll/presence-challenge") })
        XCTAssertFalse(paths.contains { $0.hasSuffix("/enroll/approve") })
        let rowError = try XCTUnwrap(model.joinApprovalError(for: nearby))
        XCTAssertFalse(rowError.isEmpty)
        XCTAssertFalse(model.isPresenceApproving)
        XCTAssertEqual(model.knownPendingJoiners.map(\.code), [code])
    }

    @MainActor
    func testApproveNearbyJoinFledglingWithoutSponsorBlockedClientSide() async throws {
        let store = InMemoryEnrollmentStore()
        _ = try makeParent(store: store)
        var paths: [String] = []
        let client = stubClient { request in
            paths.append(request.url?.path ?? "")
            return (404, Data(#"{"error":"unexpected"}"#.utf8))
        }
        let model = makeModel(store: store, client: client)
        let pending = PendingJoiner(
            code: "abc123",
            displayName: "Alex",
            deviceLabel: "Kid iPhone",
            memberPubkey: String(repeating: "a", count: 64),
            devicePubkey: String(repeating: "b", count: 64),
            certHash: String(repeating: "c", count: 64),
            expiresAt: 4_102_444_800)
        let nearby = NearbyJoiner(
            pending: pending, peripheralId: UUID(), displayName: "Alex", rssi: -50)

        await model.approveNearbyJoin(nearby, role: .fledgling, fledglingSponsorMemberPubkey: nil)

        XCTAssertFalse(paths.contains { $0.hasSuffix("/enroll/approve") })
        XCTAssertEqual(
            model.joinApprovalError(for: nearby),
            "A fledgling needs a sponsor: pick a sponsor first.")
    }

    @MainActor
    func testApproveNearbyJoinSuperUserBlockedForNonFounder() async throws {
        let store = InMemoryEnrollmentStore()
        _ = try makeParent(store: store)
        let client = stubClient { _ in
            XCTFail("approve must not run for super user from a non-founder")
            return (404, Data(#"{"error":"unexpected"}"#.utf8))
        }
        let model = makeModel(store: store, client: client)
        let pending = PendingJoiner(
            code: "abc123",
            displayName: "Alex",
            deviceLabel: "Kid iPhone",
            memberPubkey: String(repeating: "a", count: 64),
            devicePubkey: String(repeating: "b", count: 64),
            certHash: String(repeating: "c", count: 64),
            expiresAt: 4_102_444_800)
        let nearby = NearbyJoiner(
            pending: pending, peripheralId: UUID(), displayName: "Alex", rssi: -50)

        await model.approveNearbyJoin(nearby, role: .superUser)

        XCTAssertEqual(
            model.joinApprovalError(for: nearby),
            "Only the founder can add a super user.")
    }

}

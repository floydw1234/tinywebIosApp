import XCTest
@testable import TinyWeb

/// Parent approval by pairing code: signed `GET /enroll/pending`
/// lookup plus the AppModel (view-model) flow around it.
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
        let digest = Digests.requestDigest(
            method: "GET", path: "/enroll/pending", query: "code=abc123",
            timestamp: timestamp, memberPubkey: parent.member.publicKey)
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

    func testApprovePendingJoinSignsWithDeviceKeyAndPostsCode() async throws {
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

        let result = try await manager.approveJoin(code: "abc123")

        XCTAssertEqual(result.status, "approved")
        let request = try XCTUnwrap(approveRequest)
        let fields = try XCTUnwrap(
            (try JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody))) as? [String: Any])
        XCTAssertEqual(fields["code"] as? String, "abc123")
        XCTAssertEqual(fields["approver_member_pubkey"] as? String, parent.member.publicKey.twHex)
        XCTAssertEqual(fields["approver_device_pubkey"] as? String, parent.device.publicKey.twHex)
        let signature = try TinyWebHex.decode(XCTUnwrap(fields["signature"] as? String))
        let digest = try Digests.enrollmentApprovalDigest(
            memberPubkey: joiner.member.publicKey,
            devicePubkey: joiner.device.publicKey,
            certHash: joiner.certHash,
            timestamp: fixedNow)
        XCTAssertTrue(SodiumKit.verifyDetached(
            signature: signature, message: digest, publicKey: parent.device.publicKey))
        XCTAssertFalse(SodiumKit.verifyDetached(
            signature: signature, message: digest, publicKey: parent.member.publicKey))
    }

    // MARK: AppModel (view model)

    @MainActor
    func testModelLookupShowsJoinerAndCodeEditClearsThem() async throws {
        let store = InMemoryEnrollmentStore()
        _ = try makeParent(store: store)
        let joiner = try makeJoiner()
        let client = stubClient { _ in (200, self.pendingBody(joiner: joiner, code: "abc123")) }
        let model = makeModel(store: store, client: client)
        model.joinCodeDraft = "abc123"

        await model.lookupJoinRequest()

        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.pendingJoiner?.displayName, "Alex")
        XCTAssertEqual(model.pendingJoiner?.deviceLabel, "Kid iPhone")
        model.joinCodeDidChange()
        XCTAssertNil(model.pendingJoiner)
    }

    @MainActor
    func testModelApproveSuccessClearsCodeAndReportsPlainly() async throws {
        let store = InMemoryEnrollmentStore()
        _ = try makeParent(store: store)
        let joiner = try makeJoiner()
        let client = stubClient { request in
            if (request.url?.path ?? "").hasSuffix("/enroll/approve") {
                return (200, Data("""
                    {"status":"approved","member_pubkey":"\(joiner.member.publicKey.twHex)",\
                    "device_pubkey":"\(joiner.device.publicKey.twHex)","approver":"parent"}
                    """.utf8))
            }
            return (200, self.pendingBody(joiner: joiner, code: "abc123"))
        }
        let model = makeModel(store: store, client: client)
        model.joinCodeDraft = "abc123"
        await model.lookupJoinRequest()
        await model.approvePendingJoin()

        XCTAssertNil(model.errorMessage)
        XCTAssertNil(model.pendingJoiner)
        XCTAssertEqual(model.joinCodeDraft, "")
        XCTAssertEqual(model.joinApprovalStatus,
                       "Alex can now open the app on their Kid iPhone.")
    }

    @MainActor
    func testModelWrongCodeAndApproveFailureNeverFailSilently() async throws {
        let store = InMemoryEnrollmentStore()
        _ = try makeParent(store: store)
        let joiner = try makeJoiner()
        // Wrong code: lookup surfaces a plain reason, nobody shown.
        let unknown = stubClient { _ in (200, Data(#"{"status":"unknown"}"#.utf8)) }
        let model = makeModel(store: store, client: unknown)
        model.joinCodeDraft = "wrong"
        await model.lookupJoinRequest()
        XCTAssertNil(model.pendingJoiner)
        XCTAssertEqual(model.errorMessage,
                       "We could not find that join request. Check the code and try again — it may have expired.")

        // Approve refused by the node: error shown, joiner kept.
        let refusing = stubClient { request in
            if (request.url?.path ?? "").hasSuffix("/enroll/approve") {
                return (403, Data(#"{"error":"Approver is not an enrolled member"}"#.utf8))
            }
            return (200, self.pendingBody(joiner: joiner, code: "abc123"))
        }
        let model2 = makeModel(store: store, client: refusing)
        model2.joinCodeDraft = "abc123"
        await model2.lookupJoinRequest()
        await model2.approvePendingJoin()
        XCTAssertEqual(model2.errorMessage, "Approver is not an enrolled member")
        XCTAssertNotNil(model2.pendingJoiner)
        XCTAssertNil(model2.joinApprovalStatus)
    }
}

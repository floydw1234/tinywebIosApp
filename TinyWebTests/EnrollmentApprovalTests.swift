import XCTest
@testable import TinyWeb

/// Parent-side join approval: approval digest KAT, join payload,
/// cert retention, and `approveJoin` against a stub transport.
/// No network, no Keychain — same style as `SetupTests`.
final class EnrollmentApprovalTests: XCTestCase {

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

    /// An enrolled parent: identity seeds in the store.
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

    // MARK: Join payload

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

    // MARK: approveJoin

    /// Stub node holding one pending pairing for `payload`;
    /// approves (or fails) per `approveStatus`.
    private func stubNode(
        payload: JoinPayload,
        statusVariant: String = "pending",
        statusMember: String? = nil,
        statusDevice: String? = nil,
        approveStatus: Int = 200,
        approveError: String = "nope",
        captured: @escaping (URLRequest) -> Void
    ) -> TinyWebClient {
        stubClient { request in
            captured(request)
            let path = request.url?.path ?? ""
            if path.hasSuffix("/enroll/status") {
                switch statusVariant {
                case "pending":
                    let member = statusMember ?? payload.memberPubkey
                    let device = statusDevice ?? payload.devicePubkey
                    return (200, Data("""
                        {"status":"pending","member_pubkey":"\(member)",\
                        "device_pubkey":"\(device)","expires_at":1700000600}
                        """.utf8))
                default:
                    return (200, Data("{\"status\":\"\(statusVariant)\"}".utf8))
                }
            }
            if path.hasSuffix("/enroll/approve") {
                if approveStatus == 200 {
                    return (200, Data("""
                        {"status":"approved","member_pubkey":"\(payload.memberPubkey)",\
                        "device_pubkey":"\(payload.devicePubkey)","approver":"parent"}
                        """.utf8))
                }
                return (approveStatus, Data(
                    "{\"error\":\"\(approveError)\"}".utf8))
            }
            return (404, Data(#"{"error":"unexpected"}"#.utf8))
        }
    }

    func testApproveJoinSignsAndPostsContractBody() async throws {
        let parentStore = InMemoryEnrollmentStore()
        let parent = try makeParent(store: parentStore)
        let (payload, certData) = try makeJoiner(store: InMemoryEnrollmentStore())
        var requests: [URLRequest] = []
        let client = stubNode(payload: payload) { requests.append($0) }
        let manager = EnrollmentManager(
            store: parentStore, client: client, now: { self.fixedNow })

        let result = try await manager.approveJoin(
            payload: payload.encodedString())

        XCTAssertEqual(result.status, "approved")
        XCTAssertEqual(result.member_pubkey, payload.memberPubkey)
        XCTAssertEqual(result.approver, "parent")

        // Status lookup first, then the approve POST.
        XCTAssertEqual(requests.count, 2)
        let approve = try XCTUnwrap(requests.last)
        XCTAssertTrue(approve.url?.path.hasSuffix("/enroll/approve") == true)
        XCTAssertEqual(approve.httpMethod, "POST")
        XCTAssertNil(approve.value(forHTTPHeaderField: "X-Signature"))

        let fields = try jsonBody(of: approve)
        XCTAssertEqual(Set(fields.keys), [
            "code", "timestamp", "signature",
            "approver_member_pubkey", "approver_device_pubkey",
        ])
        XCTAssertEqual(fields["code"] as? String, payload.code)
        XCTAssertEqual(
            (fields["timestamp"] as? NSNumber)?.uint64Value, fixedNow)
        XCTAssertEqual(fields["approver_member_pubkey"] as? String,
                       parent.member.publicKey.twHex)
        XCTAssertEqual(fields["approver_device_pubkey"] as? String,
                       parent.device.publicKey.twHex)

        // The signature verifies for the approval digest built
        // from the payload's keys + SHA256(cert bytes).
        let signatureHex = try XCTUnwrap(fields["signature"] as? String)
        let signature = try TinyWebHex.decode(signatureHex)
        XCTAssertEqual(signature.count, 64)
        let digest = try Digests.enrollmentApprovalDigest(
            memberPubkey: TinyWebHex.decode(payload.memberPubkey),
            devicePubkey: TinyWebHex.decode(payload.devicePubkey),
            certHash: Digests.sha256(certData),
            timestamp: fixedNow
        )
        XCTAssertTrue(SodiumKit.verifyDetached(
            signature: signature, message: digest,
            publicKey: parent.device.publicKey))
        XCTAssertFalse(SodiumKit.verifyDetached(
            signature: signature, message: digest,
            publicKey: parent.member.publicKey))
    }

    func testApproveJoinRefusesWhenNodeKeysDisagree() async throws {
        let parentStore = InMemoryEnrollmentStore()
        _ = try makeParent(store: parentStore)
        let (payload, _) = try makeJoiner(store: InMemoryEnrollmentStore())
        var sawApprove = false
        let client = stubNode(
            payload: payload,
            statusMember: String(repeating: "ef", count: 32)
        ) { request in
            if (request.url?.path ?? "").hasSuffix("/enroll/approve") {
                sawApprove = true
            }
        }
        let manager = EnrollmentManager(
            store: parentStore, client: client, now: { self.fixedNow })
        do {
            _ = try await manager.approveJoin(payload: payload.encodedString())
            XCTFail("expected a mismatch refusal")
        } catch let error as ApproveJoinError {
            XCTAssertEqual(error, .pubkeyMismatch)
        }
        XCTAssertFalse(sawApprove)
    }

    func testApproveJoinSurfacesPlainErrorsAndNode403() async throws {
        let parentStore = InMemoryEnrollmentStore()
        _ = try makeParent(store: parentStore)

        // Unknown code: clear refusal, nothing signed or posted.
        let (payload, _) = try makeJoiner(store: InMemoryEnrollmentStore())
        var sawApprove = false
        let unknownClient = stubNode(payload: payload, statusVariant: "unknown") {
            if ($0.url?.path ?? "").hasSuffix("/enroll/approve") { sawApprove = true }
        }
        let unknownManager = EnrollmentManager(
            store: parentStore, client: unknownClient, now: { self.fixedNow })
        do {
            _ = try await unknownManager.approveJoin(payload: payload.encodedString())
            XCTFail("expected an unknown-code refusal")
        } catch let error as ApproveJoinError {
            guard case .codeUnknownOrExpired = error else {
                return XCTFail("expected codeUnknownOrExpired, got \(error)")
            }
        }
        XCTAssertFalse(sawApprove)

        // Node refusing the parent surfaces as the node error.
        let forbiddenClient = stubNode(
            payload: payload, approveStatus: 403,
            approveError: "Approver is not an enrolled member"
        ) { _ in }
        let forbiddenManager = EnrollmentManager(
            store: parentStore, client: forbiddenClient, now: { self.fixedNow })
        do {
            _ = try await forbiddenManager.approveJoin(
                payload: payload.encodedString())
            XCTFail("expected the 403 to surface")
        } catch let error as TinyWebClientError {
            XCTAssertEqual(error, .node(
                status: 403, message: "Approver is not an enrolled member"))
        }

        // Malformed paste and not-joined-yet surface before any call.
        let quiet = EnrollmentManager(
            store: InMemoryEnrollmentStore(), client: forbiddenClient,
            now: { self.fixedNow })
        do {
            _ = try await quiet.approveJoin(payload: "not json")
            XCTFail("expected a malformed-payload refusal")
        } catch let error as ApproveJoinError {
            guard case .malformedPayload = error else {
                return XCTFail("expected malformedPayload, got \(error)")
            }
        }
        do {
            _ = try await quiet.approveJoin(payload: payload.encodedString())
            XCTFail("expected a not-enrolled refusal")
        } catch let error as ApproveJoinError {
            XCTAssertEqual(error, .notEnrolled)
        }
    }
}

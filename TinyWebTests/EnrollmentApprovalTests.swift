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
    }

}

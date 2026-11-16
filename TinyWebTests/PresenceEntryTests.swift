import XCTest
@testable import TinyWeb

/// Presence-first entry: scanned-code reading, the parent invite
/// request, and the QR strings that carry codes between phones.
/// No network, no Keychain — same style as `SetupTests`.
final class PresenceEntryTests: XCTestCase {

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

    // MARK: Reading a scanned code

    func testSetupCodeReads() throws {
        let text = EntryCode.setupString(nodeBase: "https://box.example/api")
        let route = try EntryCode.parse(text)
        let expected = EntryRoute.setup(
            nodeURL: URL(string: "https://box.example/api")!)
        XCTAssertEqual(route, expected)
    }

    func testJoinCodeReads() throws {
        let route = try EntryCode.parse(
            "tinyweb://v1/join?node=https%3A%2F%2Fbox.example%2Fapi&code=abc123code")
        let expected = EntryRoute.join(
            nodeURL: URL(string: "https://box.example/api")!,
            inviteCode: "abc123code")
        XCTAssertEqual(route, expected)
    }

    func testJoinCodeKeepsNodeWithPathAndPort() throws {
        let route = try EntryCode.parse(
            "tinyweb://v1/join?node=http%3A%2F%2F192.168.1.20%3A8000%2Fapi&code=f00d")
        let expected = EntryRoute.join(
            nodeURL: URL(string: "http://192.168.1.20:8000/api")!,
            inviteCode: "f00d")
        XCTAssertEqual(route, expected)
    }

    func testBadCodesArePlainErrors() throws {
        let cases: [(String, EntryCodeError)] = [
            ("", .empty),
            ("   ", .empty),
            ("tinyweb://v1/setup", .missingNode),
            ("tinyweb://v1/join?code=abc123", .missingNode),
            ("tinyweb://v1/setup?node=notaurl", .badNode),
            ("tinyweb://v1/setup?node=ftp://box.example/api", .badNode),
            ("tinyweb://v1/join?node=https%3A%2F%2Fbox.example%2Fapi", .missingInviteCode),
            ("tinyweb://v1/join?node=https%3A%2F%2Fbox.example%2Fapi&code=%20", .missingInviteCode),
        ]
        for (text, expectedError) in cases {
            XCTAssertThrowsError(try EntryCode.parse(text)) { error in
                XCTAssertEqual(error as? EntryCodeError, expectedError, "for: \(text)")
            }
        }
    }

    func testForeignCodesAreNotOurs() throws {
        let foreign = [
            "https://box.example/api",
            "http://box.example/join?code=abc",
            "tinyweb://v9/setup?node=https%3A%2F%2Fbox.example%2Fapi",
            "tinyweb://v1/other?node=https%3A%2F%2Fbox.example%2Fapi",
            "hello world",
            "mailto:someone@example.com",
        ]
        for text in foreign {
            XCTAssertThrowsError(try EntryCode.parse(text)) { error in
                XCTAssertEqual(error as? EntryCodeError, .notOurCode, "for: \(text)")
            }
        }
    }

    func testEveryBadCodeHasPlainWording() throws {
        for error in [EntryCodeError.empty, .notOurCode, .missingNode, .badNode, .missingInviteCode] {
            XCTAssertFalse(error.plainMessage.isEmpty)
            XCTAssertFalse(error.plainMessage.contains("enrollment"))
            XCTAssertFalse(error.plainMessage.contains("payload"))
        }
    }

    // MARK: Making a code to show

    func testJoinStringRoundTrips() throws {
        let text = EntryCode.joinString(
            nodeBase: "https://box.example/api", inviteCode: "0123abcd")
        XCTAssertTrue(text.hasPrefix("tinyweb://v1/join?"))
        XCTAssertTrue(text.contains("node=https%3A%2F%2Fbox.example%2Fapi"))
        XCTAssertTrue(text.contains("code=0123abcd"))
        let route = try EntryCode.parse(text)
        let expected = EntryRoute.join(
            nodeURL: URL(string: "https://box.example/api")!,
            inviteCode: "0123abcd")
        XCTAssertEqual(route, expected)
    }

    func testSetupStringRoundTrips() throws {
        let text = EntryCode.setupString(nodeBase: "http://192.168.1.20:8000/api")
        XCTAssertTrue(text.hasPrefix("tinyweb://v1/setup?"))
        let route = try EntryCode.parse(text)
        let expected = EntryRoute.setup(
            nodeURL: URL(string: "http://192.168.1.20:8000/api")!)
        XCTAssertEqual(route, expected)
    }

    // MARK: Invite request shape

    func testCreateInviteSignsAndPosts() async throws {
        let store = InMemoryEnrollmentStore()
        let parent = try makeParent(store: store)
        var captured: URLRequest?
        let client = stubClient { request in
            captured = request
            return (200, Data(#"{"code":"0123abcdcafe","expires_at":1700086400}"#.utf8))
        }
        let manager = EnrollmentManager(
            store: store, client: client, now: { self.fixedNow })

        let invite = try await manager.createInvite()

        XCTAssertEqual(invite.code, "0123abcdcafe")
        XCTAssertEqual(invite.expires_at, 1_700_086_400)
        let request = try XCTUnwrap(captured)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertTrue(request.url?.path.hasSuffix("/enroll/invite") == true)
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Api-Key"), "unit-test-key")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-User-Pubkey"),
                       parent.member.publicKey.twHex)
        let signatureHex = try XCTUnwrap(
            request.value(forHTTPHeaderField: "X-Signature"))
        let signature = try TinyWebHex.decode(signatureHex)
        XCTAssertEqual(signature.count, 64)
        XCTAssertNotNil(request.value(forHTTPHeaderField: "X-Timestamp"))
    }

    func testCreateInviteNeedsAJoinedParent() async throws {
        let client = stubClient { _ in
            (200, Data(#"{"code":"x","expires_at":1}"#.utf8))
        }
        let manager = EnrollmentManager(
            store: InMemoryEnrollmentStore(), client: client,
            now: { self.fixedNow })
        do {
            _ = try await manager.createInvite()
            XCTFail("expected a not-joined refusal")
        } catch let error as ApproveJoinError {
            XCTAssertEqual(error, .notEnrolled)
        }
    }

    func testBeginSendsInviteCodeWhenGiven() async throws {
        let store = InMemoryEnrollmentStore()
        var capturedBody: [String: Any]?
        let client = stubClient { request in
            if let body = request.httpBody,
               let fields = (try? JSONSerialization.jsonObject(with: body))
                   as? [String: Any] {
                capturedBody = fields
            }
            let member = capturedBody?["member_pubkey"] as? String ?? ""
            let device = capturedBody?["device_pubkey"] as? String ?? ""
            return (200, Data("""
                {"status":"approved","code":"pair42","expires_at":1700000600,\
                "member_pubkey":"\(member)","device_pubkey":"\(device)"}
                """.utf8))
        }
        let manager = EnrollmentManager(
            store: store, client: client, now: { self.fixedNow })
        _ = try manager.createIdentity(
            displayName: "Alex", deviceLabel: "Kid iPhone")

        let result = try await manager.begin(inviteCode: "0123abcdcafe")

        XCTAssertEqual(result.status, "approved")
        let body = try XCTUnwrap(capturedBody)
        XCTAssertEqual(body["invite_code"] as? String, "0123abcdcafe")
    }

    func testBeginWithoutInviteSendsNoInviteField() async throws {
        let store = InMemoryEnrollmentStore()
        var capturedBody: [String: Any]?
        let client = stubClient { request in
            if let body = request.httpBody,
               let fields = (try? JSONSerialization.jsonObject(with: body))
                   as? [String: Any] {
                capturedBody = fields
            }
            let member = capturedBody?["member_pubkey"] as? String ?? ""
            let device = capturedBody?["device_pubkey"] as? String ?? ""
            return (200, Data("""
                {"status":"pending","code":"pair42","expires_at":1700000600,\
                "member_pubkey":"\(member)","device_pubkey":"\(device)"}
                """.utf8))
        }
        let manager = EnrollmentManager(
            store: store, client: client, now: { self.fixedNow })
        _ = try manager.createIdentity(
            displayName: "Alex", deviceLabel: "Kid iPhone")

        _ = try await manager.begin()

        let body = try XCTUnwrap(capturedBody)
        XCTAssertNil(body["invite_code"])
    }
}

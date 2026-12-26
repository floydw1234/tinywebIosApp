import XCTest
@testable import TinyWeb

/// Presence-first entry: scanned setup-code reading, and the
/// begin request that starts an in-person join. Joining has no
/// scanned entry code: a `tinyweb://v1/join` string is refused
/// like any foreign code.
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

    // MARK: Reading a scanned code

    func testSetupCodeReads() throws {
        let text = EntryCode.setupString(nodeBase: "https://box.example/api")
        let route = try EntryCode.parse(text)
        let expected = EntryRoute.setup(
            nodeURL: URL(string: "https://box.example/api")!)
        XCTAssertEqual(route, expected)
    }

    func testBadCodesArePlainErrors() throws {
        let cases: [(String, EntryCodeError)] = [
            ("", .empty),
            ("   ", .empty),
            ("tinyweb://v1/setup", .missingNode),
            ("tinyweb://v1/setup?node=notaurl", .badNode),
            ("tinyweb://v1/setup?node=ftp://box.example/api", .badNode),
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

    /// Joining has no scanned entry code anymore: the old
    /// `tinyweb://v1/join?...` string is refused like
    /// any other foreign code, with or without a code in it.
    func testJoinEntryCodesAreRefused() throws {
        let joinCodes = [
            "tinyweb://v1/join?node=https%3A%2F%2Fbox.example%2Fapi&code=abc123code",
            "tinyweb://v1/join?node=http%3A%2F%2F192.168.1.20%3A8000%2Fapi&code=f00d",
            "tinyweb://v1/join?node=https%3A%2F%2Fbox.example%2Fapi",
            "tinyweb://v1/join?code=abc123",
        ]
        for text in joinCodes {
            XCTAssertThrowsError(try EntryCode.parse(text)) { error in
                XCTAssertEqual(error as? EntryCodeError, .notOurCode, "for: \(text)")
            }
        }
    }

    func testEveryBadCodeHasPlainWording() throws {
        for error in [EntryCodeError.empty, .notOurCode, .missingNode, .badNode] {
            XCTAssertFalse(error.plainMessage.isEmpty)
            XCTAssertFalse(error.plainMessage.contains("enrollment"))
            XCTAssertFalse(error.plainMessage.contains("payload"))
        }
    }

    // MARK: Making a code to show

    func testSetupStringRoundTrips() throws {
        let text = EntryCode.setupString(nodeBase: "http://192.168.1.20:8000/api")
        XCTAssertTrue(text.hasPrefix("tinyweb://v1/setup?"))
        let route = try EntryCode.parse(text)
        let expected = EntryRoute.setup(
            nodeURL: URL(string: "http://192.168.1.20:8000/api")!)
        XCTAssertEqual(route, expected)
    }

    // MARK: Begin request shape

    func testBeginSendsOnlyContractFields() async throws {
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
        XCTAssertEqual(Set(body.keys), ["member_pubkey", "device_pubkey", "display_name", "device_cert"])
    }
}

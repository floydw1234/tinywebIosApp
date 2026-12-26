import XCTest
@testable import TinyWeb

/// Signing in on a computer from this phone: the QR code, the pass
/// the member key signs, and the Settings model against a stub box.
final class WebSigninTests: XCTestCase {

    override func setUp() {
        super.setUp()
        SodiumKit.initialize()
    }

    private static let requestHex = String(repeating: "02", count: 16)
    private static let browserHex = String(repeating: "01", count: 32)

    private static func code(box: String, label: String = "Chrome+on+Mac", scope: String? = nil) -> String {
        let encoded = box.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? box
        return "tinyweb://web-signin?box=\(encoded)&request=\(requestHex)&browser=\(browserHex)&label=\(label)"
            + (scope.map { "&scope=\($0)" } ?? "")
    }

    // MARK: Protocol

    func testThePassDigestIsTheBoxsAndThePagesVector() throws {
        // Pinned in rust/src/api/tests.rs, webui webSignin.test.ts
        // and Android's WebSigninTest too.
        let digest = try WebSignin.passDigest(
            memberPubkey: Data(repeating: 3, count: 32), browserPubkey: Data(repeating: 1, count: 32),
            scope: "living-room-uploads", label: "Firefox on Linux",
            issuedAt: 1_800_000_000, expiresAt: 1_802_592_000)
        XCTAssertEqual(digest.twHex, "68ff548c0681cb8d2194c90d120bf47a849abd21a87a8c8193a8cc2f57716d7d")
        let household = try WebSignin.passDigest(
            memberPubkey: Data(repeating: 3, count: 32), browserPubkey: Data(repeating: 1, count: 32),
            scope: WebSigninScope.household.rawValue, label: "Firefox on Linux",
            issuedAt: 1_800_000_000, expiresAt: 1_802_592_000)
        XCTAssertEqual(household.twHex, "8680ad89f89ffa16f8f5c96997f2268575551847c27e6cb686f15e85a265ca31")
    }

    func testASignInCodeNamesItsBoxRequestKeyAndLabel() throws {
        let raw = Self.code(box: "https://android.tinyweb.win")
        XCTAssertTrue(WebSignin.isSigninCode(raw))
        let request = try XCTUnwrap(WebSignin.parse(raw))
        XCTAssertEqual(request.box, "https://android.tinyweb.win")
        XCTAssertEqual(request.requestIdHex, Self.requestHex)
        XCTAssertEqual(request.browserPubkeyHex, Self.browserHex)
        XCTAssertEqual(request.label, "Chrome on Mac")
        XCTAssertEqual(WebSignin.boxHost(request), "android.tinyweb.win")
    }

    func testACodeNamesWhatTheComputerMayDo() throws {
        func scope(_ scope: String?) throws -> WebSigninScope? {
            try XCTUnwrap(WebSignin.parse(Self.code(box: "https://node.test", scope: scope))).scope
        }
        XCTAssertEqual(try scope(nil), .livingRoomUploads)
        XCTAssertEqual(try scope("living-room-uploads"), .livingRoomUploads)
        XCTAssertEqual(try scope("household"), .household)
        for unknown in ["", "everything", "Household", "household+", "household%00"] {
            XCTAssertNil(try scope(unknown), unknown)
        }
        let bare = try XCTUnwrap(WebSignin.parse(Self.code(box: "https://node.test") + "&scope"))
        XCTAssertNil(bare.scope)
    }

    func testSignedInComputersSayWhatTheyMayDo() throws {
        func row(_ scope: String) throws -> String {
            let pass = try JSONDecoder().decode(WebPassRow.self, from: Data(
                "{\"browser_pubkey\":\"01\",\"label\":\"Mac\",\"issued_at\":1,\"expires_at\":2\(scope)}".utf8))
            return WebSigninWords.row(pass, until: "May 1")
        }
        XCTAssertEqual(try row(#","scope":"household""#), "Kitchen, Game Room, Living Room and Photos · signed in until May 1")
        XCTAssertEqual(try row(#","scope":"living-room-uploads""#), "Living Room uploads · signed in until May 1")
        XCTAssertEqual(try row(#","scope":"new""#), "Signed in until May 1")
        XCTAssertEqual(try row(""), "Signed in until May 1")
    }

    func testBrokenCodesAreNotRequests() {
        XCTAssertNil(WebSignin.parse("tinyweb://web-signin?box=x"))
        XCTAssertNil(WebSignin.parse("tinyweb://web-signin?box=ftp%3A%2F%2Fa&request=\(Self.requestHex)&browser=\(Self.browserHex)&label=a"))
        XCTAssertNil(WebSignin.parse("tinyweb://web-signin?box=https%3A%2F%2Fa&request=02&browser=\(Self.browserHex)&label=a"))
        XCTAssertNil(WebSignin.parse(Self.code(box: "https://a", label: String(repeating: "x", count: 81))))
        XCTAssertNil(WebSignin.parse("tinyweb://v1/setup?node=https://a"))
    }

    func testTheBoxIsComparedByOriginOnly() throws {
        let request = try XCTUnwrap(WebSignin.parse(Self.code(box: "https://node.test")))
        XCTAssertTrue(WebSignin.isForBox(request, familyBaseURL: "https://node.test:443/api"))
        XCTAssertFalse(WebSignin.isForBox(request, familyBaseURL: "http://node.test/api"))
        XCTAssertFalse(WebSignin.isForBox(request, familyBaseURL: "https://other.test/api"))
    }

    // MARK: The Settings model

    private final class StubBox {
        var approveBodies: [[String: Any]] = []
        var revokeBodies: [[String: Any]] = []
        var passes = "[]"

        func handle(_ request: URLRequest) -> (status: Int, body: Data) {
            let path = request.url?.path ?? ""
            let fields = request.httpBody
                .flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
            if path.hasSuffix("/setup/status") {
                return (200, Data(#"{"fresh":true,"member_count":0}"#.utf8))
            }
            if path.hasSuffix("/setup/founder"), let fields,
               let member = fields["member_pubkey"] as? String,
               let device = fields["device_pubkey"] as? String {
                return (200, Data("{\"member_pubkey\":\"\(member)\",\"device_pubkey\":\"\(device)\"}".utf8))
            }
            if path.hasSuffix("/web/signin/approve"), let fields {
                approveBodies.append(fields)
                passes = "[{\"browser_pubkey\":\"\(WebSigninTests.browserHex)\",\"label\":\"Chrome on Mac\",\"scope\":\"living-room-uploads\",\"issued_at\":1,\"expires_at\":4102444800}]"
                return (200, Data(#"{"status":"approved","expires_at":1}"#.utf8))
            }
            if path.hasSuffix("/web/passes/revoke"), let fields {
                revokeBodies.append(fields)
                passes = "[]"
                return (200, Data(#"{"status":"revoked"}"#.utf8))
            }
            if path.hasSuffix("/web/passes") {
                return (200, Data("{\"passes\":\(passes)}".utf8))
            }
            return (404, Data(#"{"error":"unexpected"}"#.utf8))
        }
    }

    @MainActor
    private func enrolledModel(box: StubBox) async -> AppModel {
        let store = InMemoryEnrollmentStore()
        let client = TinyWebClient(
            configuration: TinyWebClientConfiguration(
                baseURL: URL(string: "https://node.test/api")!, apiKey: "unit-test-key"),
            transport: { request in
                let reply = box.handle(request)
                let response = HTTPURLResponse(
                    url: request.url!, statusCode: reply.status, httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"])!
                return (reply.body, response)
            },
            now: { Date(timeIntervalSince1970: 1_700_000_000) }
        )
        let manager = EnrollmentManager(store: store, client: client, now: { 1_700_000_000 })
        let sessions = GroupSessionManager(
            identityProvider: { try manager.identity() },
            stateFileURL: FileManager.default.temporaryDirectory
                .appendingPathComponent("tw-websignin-\(UUID().uuidString).json"))
        let model = AppModel(enrollmentManager: manager, groupSessions: sessions,
                             configuration: client.configuration)
        model.joining.displayNameDraft = "Founder Parent"
        model.joining.deviceLabelDraft = "Parent iPhone"
        await model.joining.submitFounderSetup()
        model.webSignin.now = { 1_800_000_000 }
        return model
    }

    @MainActor
    func testAComputersCodeWaitsForAYesThenThePhoneSignsItsPass() async throws {
        let box = StubBox()
        let model = await enrolledModel(box: box)
        model.handleSettingsScan(Self.code(box: "https://node.test"))
        XCTAssertEqual(model.webSignin.pending?.label, "Chrome on Mac")
        XCTAssertTrue(box.approveBodies.isEmpty, "nothing reaches the box before the yes")

        // Closing the question empties `pending` before the yes runs.
        let asked = try XCTUnwrap(model.webSignin.pending)
        model.webSignin.cancel()
        await model.webSignin.approve(asked)
        XCTAssertNil(model.webSignin.pending)
        XCTAssertEqual(box.approveBodies.count, 1)
        XCTAssertEqual(model.webSignin.message, "Chrome on Mac is signed in. It can add to the Living Room for 30 days.")
        let body = try XCTUnwrap(box.approveBodies.first)
        XCTAssertEqual(body["request_id"] as? String, Self.requestHex)
        XCTAssertEqual(body["scope"] as? String, "living-room-uploads")
        XCTAssertEqual((body["issued_at"] as? NSNumber)?.uint64Value, 1_800_000_000)
        XCTAssertEqual((body["expires_at"] as? NSNumber)?.uint64Value, 1_800_000_000 + WebSignin.passSeconds)
        let identity = try model.activeIdentity()
        let digest = try WebSignin.passDigest(
            memberPubkey: identity.member.publicKey, browserPubkey: try TinyWebHex.decode(Self.browserHex),
            scope: "living-room-uploads", label: "Chrome on Mac",
            issuedAt: 1_800_000_000, expiresAt: 1_800_000_000 + WebSignin.passSeconds)
        let signature = try TinyWebHex.decode(try XCTUnwrap(body["signature"] as? String))
        XCTAssertTrue(SodiumKit.verifyDetached(signature: signature, message: digest, publicKey: identity.member.publicKey))
        XCTAssertEqual(model.webSignin.passes.map(\.browser_pubkey), [Self.browserHex])

        await model.webSignin.signOut(model.webSignin.passes[0])
        XCTAssertEqual(box.revokeBodies.first?["browser_pubkey"] as? String, Self.browserHex)
        XCTAssertTrue(model.webSignin.passes.isEmpty)
    }

    /// The Front Door's scanner took a computer's code and asked nothing.
    func testEveryScannerThatTakesAComputersCodeAsks() throws {
        let ui = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("TinyWeb/UI")
        let files = try FileManager.default.contentsOfDirectory(at: ui, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasSuffix("Views.swift") || $0.lastPathComponent == "SettingsView.swift" }
        var scanners = 0
        for file in files {
            // One piece per view: from its struct to the next.
            for view in try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\nstruct ")
            where view.contains("handleSettingsScan(") {
                scanners += 1
                XCTAssertTrue(
                    view.contains(".webSigninQuestion(") || view.contains("WebSigninCard("),
                    "\(file.lastPathComponent): \(view.prefix(40))")
            }
        }
        XCTAssertEqual(scanners, 3)
    }

    /// The whole house, with the question closed before the yes runs.
    @MainActor
    func testAHouseholdCodeSignsAHouseholdPass() async throws {
        let box = StubBox()
        let model = await enrolledModel(box: box)
        model.handleSettingsScan(Self.code(box: "https://node.test", scope: "household"))
        let asked = try XCTUnwrap(model.webSignin.pending)
        XCTAssertTrue(box.approveBodies.isEmpty, "nothing reaches the box before the yes")
        model.webSignin.cancel()
        await model.webSignin.approve(asked)
        XCTAssertEqual(box.approveBodies.count, 1)
        let body = try XCTUnwrap(box.approveBodies.first)
        XCTAssertEqual(body["scope"] as? String, "household")
        let identity = try model.activeIdentity()
        let digest = try WebSignin.passDigest(
            memberPubkey: identity.member.publicKey, browserPubkey: try TinyWebHex.decode(Self.browserHex),
            scope: "household", label: "Chrome on Mac",
            issuedAt: 1_800_000_000, expiresAt: 1_800_000_000 + WebSignin.passSeconds)
        let signature = try TinyWebHex.decode(try XCTUnwrap(body["signature"] as? String))
        XCTAssertTrue(SodiumKit.verifyDetached(signature: signature, message: digest, publicKey: identity.member.publicKey))
        XCTAssertEqual(model.webSignin.message, "Chrome on Mac is signed in. It can use the Kitchen, the Game Room, the Living Room and the photo wall for 30 days.")
    }

    @MainActor
    func testACodeForMoreThanThisAppKnowsIsRefused() async throws {
        let box = StubBox()
        let model = await enrolledModel(box: box)
        for scope in ["", "everything"] {
            let raw = Self.code(box: "https://node.test", scope: scope)
            model.handleSettingsScan(raw)
            XCTAssertNil(model.webSignin.pending)
            XCTAssertEqual(model.webSignin.message, WebSigninWords.unknownScope)
            // Even a yes to it signs nothing.
            await model.webSignin.approve(try XCTUnwrap(WebSignin.parse(raw)))
        }
        XCTAssertTrue(box.approveBodies.isEmpty)
    }

    @MainActor
    func testACodeForAnotherBoxIsRefusedWithTheReason() async {
        let box = StubBox()
        let model = await enrolledModel(box: box)
        model.handleSettingsScan(Self.code(box: "https://somewhere-else.example"))
        XCTAssertNil(model.webSignin.pending)
        XCTAssertTrue(model.webSignin.message?.contains("somewhere-else.example") ?? false)
        model.handleSettingsScan("tinyweb://web-signin?box=x")
        XCTAssertNil(model.webSignin.pending)
        XCTAssertTrue(model.webSignin.message?.hasPrefix("That isn't a complete sign-in code") ?? false)
        XCTAssertTrue(box.approveBodies.isEmpty)
    }

    @MainActor
    func testCancellingSendsNothing() async {
        let box = StubBox()
        let model = await enrolledModel(box: box)
        model.handleSettingsScan(Self.code(box: "https://node.test"))
        model.webSignin.cancel()
        XCTAssertNil(model.webSignin.pending)
        XCTAssertTrue(box.approveBodies.isEmpty)
    }
}

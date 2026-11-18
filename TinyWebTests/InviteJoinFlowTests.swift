import XCTest
@testable import TinyWeb

/// Flipped join flow: the parent shows an invite QR and the
/// joiner scans it. Covers the v1/invite payload round-trip,
/// `invite_id` on POST /enroll/begin (present when scanned,
/// omitted on the plain path), the parent card's generated
/// payload, pending keyed on the shown invite, and the waiting
/// screen carrying no QR. No network, no Keychain.
final class InviteJoinFlowTests: XCTestCase {

    private let fixedNow: UInt64 = 1_700_000_000
    private let inviteId = "0123456789abcdef0123456789abcdef"
    private let otherInviteId = "fedcba9876543210fedcba9876543210"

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
                baseURL: URL(string: "https://node-a.test/api")!,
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

    @MainActor
    private func makeModel(
        store: InMemoryEnrollmentStore,
        client: TinyWebClient
    ) -> AppModel {
        let manager = EnrollmentManager(store: store, client: client, now: { self.fixedNow })
        let sessions = GroupSessionManager(
            identityProvider: { try manager.identity() },
            stateFileURL: FileManager.default.temporaryDirectory
                .appendingPathComponent("tw-invite-\(UUID().uuidString).json")
        )
        return AppModel(
            enrollmentManager: manager,
            groupSessions: sessions,
            configuration: client.configuration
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

    private func pendingEntry(
        code: String, entryInviteId: String, name: String
    ) -> String {
        let member = String(repeating: "a", count: 64)
        let device = String(repeating: "b", count: 64)
        let certHash = String(repeating: "c", count: 64)
        return """
            {"status":"pending","code":"\(code)","invite_id":"\(entryInviteId)",\
            "display_name":"\(name)","device_label":"Kid iPhone",\
            "member_pubkey":"\(member)","device_pubkey":"\(device)",\
            "cert_hash":"\(certHash)","expires_at":4102444800}
            """
    }

    // MARK: Invite payload round-trip

    func testInvitePayloadRoundTrip() throws {
        let text = EntryCode.inviteString(
            nodeBase: "https://box.example/api", inviteId: inviteId)
        XCTAssertEqual(
            text,
            "tinyweb://v1/invite?node=https%3A%2F%2Fbox.example%2Fapi&inv=\(inviteId)")
        let route = try EntryCode.parse(text)
        XCTAssertEqual(
            route,
            .invite(nodeURL: URL(string: "https://box.example/api")!, inviteId: inviteId))
        // The setup payload still parses exactly as before.
        let setup = try EntryCode.parse(
            EntryCode.setupString(nodeBase: "https://box.example/api"))
        XCTAssertEqual(setup, .setup(nodeURL: URL(string: "https://box.example/api")!))
    }

    func testInvitePayloadMissingInviteIsRefused() {
        let missing = "tinyweb://v1/invite?node=https%3A%2F%2Fbox.example%2Fapi"
        XCTAssertThrowsError(try EntryCode.parse(missing)) {
            XCTAssertEqual($0 as? EntryCodeError, .missingInvite)
        }
        let empty = "tinyweb://v1/invite?node=https%3A%2F%2Fbox.example%2Fapi&inv="
        XCTAssertThrowsError(try EntryCode.parse(empty)) {
            XCTAssertEqual($0 as? EntryCodeError, .missingInvite)
        }
    }

    func testInvitePayloadBadNodeIsRefused() {
        let badScheme = EntryCode.inviteString(
            nodeBase: "ftp://box.example/api", inviteId: inviteId)
        XCTAssertThrowsError(try EntryCode.parse(badScheme)) {
            XCTAssertEqual($0 as? EntryCodeError, .badNode)
        }
        let noNode = "tinyweb://v1/invite?inv=\(inviteId)"
        XCTAssertThrowsError(try EntryCode.parse(noNode)) {
            XCTAssertEqual($0 as? EntryCodeError, .missingNode)
        }
        let notOurs = "tinyweb://v1/join?node=https%3A%2F%2Fbox.example%2Fapi&inv=\(inviteId)"
        XCTAssertThrowsError(try EntryCode.parse(notOurs)) {
            XCTAssertEqual($0 as? EntryCodeError, .notOurCode)
        }
    }

    func testInvitePayloadBadInviteIsRefused() {
        for bad in ["ABCDEF0123456789abcdef0123456789", "abc123", "zz3456789abcdef0123456789abcdef01"] {
            let text = EntryCode.inviteString(
                nodeBase: "https://box.example/api", inviteId: bad)
            XCTAssertThrowsError(try EntryCode.parse(text), "expected refusal for \(bad)") {
                XCTAssertEqual($0 as? EntryCodeError, .badInvite)
            }
        }
    }

    func testMakeInviteIdIsWellFormed() {
        let first = EntryCode.makeInviteId()
        let second = EntryCode.makeInviteId()
        XCTAssertTrue(EntryCode.isWellFormedInviteId(first))
        XCTAssertEqual(first.count, 32)
        XCTAssertNotEqual(first, second)
    }

    // MARK: Begin includes invite_id only when scanned

    func testBeginIncludesInviteIdWhenScanned() async throws {
        let store = InMemoryEnrollmentStore()
        var captured: URLRequest?
        let client = stubClient { request in
            captured = request
            guard let body = request.httpBody,
                  let fields = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
                  let member = fields["member_pubkey"] as? String,
                  let device = fields["device_pubkey"] as? String else {
                return (400, Data(#"{"error":"bad begin body"}"#.utf8))
            }
            return (200, Data("""
                {"status":"pending","code":"pair42","expires_at":4102444800,\
                "member_pubkey":"\(member)","device_pubkey":"\(device)"}
                """.utf8))
        }
        let manager = EnrollmentManager(store: store, client: client, now: { self.fixedNow })
        _ = try manager.createIdentity(displayName: "Alex", deviceLabel: "Kid iPhone")

        _ = try await manager.begin(inviteId: inviteId)

        let fields = try jsonBody(of: XCTUnwrap(captured))
        XCTAssertEqual(fields["invite_id"] as? String, inviteId)
        let meta = try XCTUnwrap(try manager.meta())
        XCTAssertEqual(meta.phase, .pending)
        XCTAssertEqual(meta.inviteId, inviteId)
        XCTAssertEqual(meta.code, "pair42")
    }

    func testBeginOmitsInviteIdOnPlainPath() async throws {
        let store = InMemoryEnrollmentStore()
        var captured: URLRequest?
        let client = stubClient { request in
            captured = request
            guard let body = request.httpBody,
                  let fields = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
                  let member = fields["member_pubkey"] as? String,
                  let device = fields["device_pubkey"] as? String else {
                return (400, Data(#"{"error":"bad begin body"}"#.utf8))
            }
            return (200, Data("""
                {"status":"pending","code":"pair42","expires_at":4102444800,\
                "member_pubkey":"\(member)","device_pubkey":"\(device)"}
                """.utf8))
        }
        let manager = EnrollmentManager(store: store, client: client, now: { self.fixedNow })
        _ = try manager.createIdentity(displayName: "Alex", deviceLabel: "Kid iPhone")

        _ = try await manager.begin()

        let fields = try jsonBody(of: XCTUnwrap(captured))
        XCTAssertNil(fields["invite_id"])
        XCTAssertNil(try manager.meta()?.inviteId)
    }

    func testBeginRejectsMalformedInviteId() async throws {
        let store = InMemoryEnrollmentStore()
        let client = stubClient { _ in (404, Data(#"{"error":"unexpected"}"#.utf8)) }
        let manager = EnrollmentManager(store: store, client: client, now: { self.fixedNow })
        _ = try manager.createIdentity(displayName: "Alex", deviceLabel: "Kid iPhone")
        do {
            _ = try await manager.begin(inviteId: "not-an-invite")
            XCTFail("expected a malformed-invite refusal")
        } catch let error as EnrollmentError {
            XCTAssertEqual(error, .invalidInviteId)
        }
    }

    // MARK: Joiner scans an invite (AppModel)

    @MainActor
    func testScannedInviteBeginsEnrollmentOnThatNodeWithInviteId() async throws {
        var beginRequest: URLRequest?
        let client = stubClient { request in
            let path = request.url?.path ?? ""
            if path.hasSuffix("/enroll/begin") {
                beginRequest = request
                guard let body = request.httpBody,
                      let fields = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
                      let member = fields["member_pubkey"] as? String,
                      let device = fields["device_pubkey"] as? String else {
                    return (400, Data(#"{"error":"bad begin body"}"#.utf8))
                }
                return (200, Data("""
                    {"status":"pending","code":"pair42","expires_at":4102444800,\
                    "member_pubkey":"\(member)","device_pubkey":"\(device)"}
                    """.utf8))
            }
            if path.hasSuffix("/enroll/status") {
                return (200, Data(#"{"status":"pending","expires_at":4102444800}"#.utf8))
            }
            return (404, Data(#"{"error":"unexpected"}"#.utf8))
        }
        let model = makeModel(store: InMemoryEnrollmentStore(), client: client)
        await model.bootstrap()
        XCTAssertEqual(model.shellRoute, .startGate)

        let inviteText = EntryCode.inviteString(
            nodeBase: "https://node-b.test/api", inviteId: inviteId)
        model.handleScannedEntryCode(inviteText)
        XCTAssertEqual(
            model.entryRoute,
            .invite(nodeURL: URL(string: "https://node-b.test/api")!, inviteId: inviteId))
        XCTAssertNil(model.scanMessage)

        model.displayNameDraft = "Alex"
        await model.submitScannedEntry()

        XCTAssertNil(model.errorMessage)
        XCTAssertTrue(model.isPending)
        XCTAssertEqual(model.shellRoute, .pendingGate)
        XCTAssertEqual(model.configuration.baseURL, URL(string: "https://node-b.test/api")!)
        XCTAssertEqual(model.meta?.inviteId, inviteId)
        XCTAssertEqual(model.pairingCode, "pair42")
        let fields = try jsonBody(of: XCTUnwrap(beginRequest))
        XCTAssertEqual(fields["invite_id"] as? String, inviteId)
        XCTAssertEqual(beginRequest?.url?.host, "node-b.test")
        model.cancelPolling()
        model.abandonPendingJoin()
    }

    // MARK: Parent card invite

    @MainActor
    func testParentInvitePayloadIsWellFormedForThisFamily() throws {
        let store = InMemoryEnrollmentStore()
        _ = try makeParent(store: store)
        let client = stubClient { _ in (200, Data(#"{"pending":[]}"#.utf8)) }
        let model = makeModel(store: store, client: client)

        model.startParentInvite()

        let inviteIdValue = try XCTUnwrap(model.parentInviteId)
        XCTAssertTrue(EntryCode.isWellFormedInviteId(inviteIdValue))
        let payload = try XCTUnwrap(model.parentInvitePayload)
        XCTAssertEqual(
            try EntryCode.parse(payload),
            .invite(nodeURL: model.configuration.baseURL, inviteId: inviteIdValue))
        // Leaving the screen discards the invite.
        model.stopParentInvite()
        XCTAssertNil(model.parentInviteId)
        XCTAssertNil(model.parentInvitePayload)
    }

    func testLookupPendingJoinsKeysOnInviteId() async throws {
        let store = InMemoryEnrollmentStore()
        _ = try makeParent(store: store)
        let matching = pendingEntry(code: "pair-match", entryInviteId: inviteId, name: "Alex")
        let other = pendingEntry(code: "pair-other", entryInviteId: otherInviteId, name: "Sam")
        var capturedQuery: String?
        let client = stubClient { request in
            capturedQuery = request.url?.query
            return (200, Data("{\"pending\":[\(matching),\(other)]}".utf8))
        }
        let manager = EnrollmentManager(store: store, client: client, now: { self.fixedNow })

        let found = try await manager.lookupPendingJoins(inviteId: inviteId)

        XCTAssertEqual(found.map(\.code), ["pair-match"])
        XCTAssertEqual(found.first?.displayName, "Alex")
        XCTAssertEqual(found.first?.inviteId, inviteId)
        XCTAssertEqual(capturedQuery, "invite_id=\(inviteId)")
    }

    @MainActor
    func testParentRefreshRemembersOnlyShownInvite() async throws {
        let store = InMemoryEnrollmentStore()
        _ = try makeParent(store: store)
        var expectedInvite = ""
        let client = stubClient { [self] _ in
            let matching = self.pendingEntry(
                code: "pair-match", entryInviteId: expectedInvite, name: "Alex")
            let other = self.pendingEntry(
                code: "pair-other", entryInviteId: self.otherInviteId, name: "Sam")
            return (200, Data("{\"pending\":[\(matching),\(other)]}".utf8))
        }
        let model = makeModel(store: store, client: client)
        model.startParentInvite()
        expectedInvite = try XCTUnwrap(model.parentInviteId)

        await model.refreshParentInvitePending()

        XCTAssertEqual(model.knownPendingJoiners.map(\.code), ["pair-match"])
        XCTAssertEqual(model.pendingJoiner?.displayName, "Alex")
        XCTAssertNil(model.joinApprovalStatus)
        model.stopParentInvite()
        XCTAssertTrue(model.knownPendingJoiners.isEmpty)
    }

    // MARK: Waiting screen

    @MainActor
    func testPendingCardBodyHasNoQRCodeView() async throws {
        let store = InMemoryEnrollmentStore()
        let client = stubClient { request in
            let path = request.url?.path ?? ""
            if path.hasSuffix("/enroll/begin") {
                return (200, Data("""
                    {"status":"pending","code":"pair42","expires_at":4102444800,\
                    "member_pubkey":"\(String(repeating: "a", count: 64))",\
                    "device_pubkey":"\(String(repeating: "b", count: 64))"}
                    """.utf8))
            }
            if path.hasSuffix("/enroll/status") {
                return (200, Data(#"{"status":"pending","expires_at":4102444800}"#.utf8))
            }
            return (404, Data(#"{"error":"unexpected"}"#.utf8))
        }
        let model = makeModel(store: store, client: client)
        model.displayNameDraft = "Alex"
        model.deviceLabelDraft = "Kid iPhone"
        await model.createIdentityAndBegin(inviteId: inviteId)
        XCTAssertTrue(model.isPending)

        // The waiting screen's view tree must not contain a QR
        // code view (the parent already knows who to expect),
        // while the internal pairing code still drives polling
        // and the identical Bluetooth identity token.
        let card = PendingCard(model: model)
        let bodyType = String(reflecting: type(of: card.body))
        XCTAssertFalse(bodyType.contains("JoinQRCodeView"), bodyType)
        let identity = try model.enrollmentManager.presenceIdentityValue()
        XCTAssertEqual(identity, Presence.identityValue(forPairingCode: "pair42", displayName: "Alex"))
        model.abandonPendingJoin()
    }
}

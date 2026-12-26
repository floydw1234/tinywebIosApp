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

    @MainActor
    private func makeModel(
        store: InMemoryEnrollmentStore,
        client: TinyWebClient,
        familyStore: FamilyStore? = nil,
        parentInviteDefaults: UserDefaults? = nil,
        parentInviteNow: (() -> Date)? = nil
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
            configuration: client.configuration,
            familyStore: familyStore,
            parentInviteDefaults: parentInviteDefaults ?? .standard,
            parentInviteNow: parentInviteNow ?? { Date() }
        )
    }

    private func makeInviteDefaults() -> (defaults: UserDefaults, suite: String) {
        let suite = "tw-invite-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return (defaults, suite)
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
        let phone = PhoneModel(first: makeModel(store: InMemoryEnrollmentStore(), client: client))
        await phone.model.bootstrap()
        XCTAssertEqual(phone.model.shellRoute, .startGate)

        let inviteText = EntryCode.inviteString(
            nodeBase: "https://node-b.test/api", inviteId: inviteId)
        phone.model.joining.handleScannedEntryCode(inviteText)
        XCTAssertEqual(
            phone.model.joining.entryRoute,
            .invite(nodeURL: URL(string: "https://node-b.test/api")!, inviteId: inviteId))
        XCTAssertNil(phone.model.joining.scanMessage)

        phone.model.joining.displayNameDraft = "Alex"
        await phone.model.joining.submitScannedEntry()

        XCTAssertNil(phone.model.errorMessage)
        XCTAssertTrue(phone.model.isPending)
        XCTAssertEqual(phone.model.shellRoute, .pendingGate)
        XCTAssertEqual(phone.model.configuration.baseURL, URL(string: "https://node-b.test/api")!)
        XCTAssertEqual(phone.model.meta?.inviteId, inviteId)
        XCTAssertEqual(phone.model.pairingCode, "pair42")
        let fields = try jsonBody(of: XCTUnwrap(beginRequest))
        XCTAssertEqual(fields["invite_id"] as? String, inviteId)
        XCTAssertEqual(beginRequest?.url?.host, "node-b.test")
        phone.model.joining.cancelPolling()
        phone.model.joining.abandonPendingJoin()
    }

    // MARK: Parent card invite

    @MainActor
    func testParentInvitePayloadIsWellFormedForThisFamily() throws {
        let store = InMemoryEnrollmentStore()
        _ = try makeParent(store: store)
        let client = stubClient { _ in (200, Data(#"{"pending":[]}"#.utf8)) }
        let model = makeModel(store: store, client: client)

        model.lettingIn.startParentInvite()

        let inviteIdValue = try XCTUnwrap(model.lettingIn.parentInviteId)
        XCTAssertTrue(EntryCode.isWellFormedInviteId(inviteIdValue))
        let payload = try XCTUnwrap(model.lettingIn.parentInvitePayload)
        XCTAssertEqual(
            try EntryCode.parse(payload),
            .invite(nodeURL: try XCTUnwrap(model.configuration.baseURL), inviteId: inviteIdValue))
        // Leaving the screen keeps the invite: the joins it
        // started must still be able to appear on return.
        model.lettingIn.stopParentInvite()
        XCTAssertEqual(model.lettingIn.parentInviteId, inviteIdValue)
        XCTAssertEqual(model.lettingIn.parentInvitePayload, payload)
    }

    private func pendingHashEntry(
        codeHash: String, entryInviteId: String, name: String
    ) -> String {
        let member = String(repeating: "a", count: 64)
        let device = String(repeating: "b", count: 64)
        let certHash = String(repeating: "c", count: 64)
        return """
            {"status":"pending","code_hash":"\(codeHash)","invite_id":"\(entryInviteId)",\
            "display_name":"\(name)","device_label":"Kid iPhone",\
            "member_pubkey":"\(member)","device_pubkey":"\(device)",\
            "cert_hash":"\(certHash)","expires_at":4102444800}
            """
    }

    /// The node stores only the pairing code's hash, so list
    /// entries carry `code_hash` and no raw `code`. Such an entry
    /// must still produce a pending the parent can watch and
    /// approve; an entry with neither identification is skipped.
    func testLookupPendingJoinsAcceptsCodeHashWithoutCode() async throws {
        let store = InMemoryEnrollmentStore()
        _ = try makeParent(store: store)
        // SHA256 of the normalized code "pair-match".
        let codeHash = "86d54ff8342d2812326a985e02e33bf3c112732a1abac2d4a93c494e070946f9"
        let matching = pendingHashEntry(codeHash: codeHash, entryInviteId: inviteId, name: "Alex")
        let other = pendingHashEntry(
            codeHash: String(repeating: "d", count: 64), entryInviteId: otherInviteId, name: "Sam")
        let member = String(repeating: "a", count: 64)
        let device = String(repeating: "b", count: 64)
        let certHash = String(repeating: "c", count: 64)
        let unidentified = """
            {"status":"pending","invite_id":"\(inviteId)",\
            "display_name":"NoId","device_label":"Kid iPhone",\
            "member_pubkey":"\(member)","device_pubkey":"\(device)",\
            "cert_hash":"\(certHash)","expires_at":4102444800}
            """
        let client = stubClient { _ in
            (200, Data("{\"pending\":[\(matching),\(other),\(unidentified)]}".utf8))
        }
        let manager = EnrollmentManager(store: store, client: client, now: { self.fixedNow })

        let found = try await manager.lookupPendingJoins(inviteId: inviteId)

        XCTAssertEqual(found.joiners.count, 1)
        XCTAssertEqual(found.can, .nothing, "the box said nothing, so nothing is allowed")
        let pending = try XCTUnwrap(found.joiners.first)
        XCTAssertEqual(pending.code, "")
        XCTAssertEqual(pending.codeHash, codeHash)
        XCTAssertTrue(pending.isHashIdentified)
        XCTAssertEqual(pending.displayName, "Alex")
        XCTAssertEqual(pending.inviteId, inviteId)
        XCTAssertEqual(pending.approvalKey, codeHash)
        // The hash identifies the same enrollment as the code.
        XCTAssertEqual(
            Presence.expectedToken(for: pending),
            Presence.token(forPairingCode: "pair-match"))
    }

    func testLookupPendingJoinsKeysOnInviteId() async throws {
        let store = InMemoryEnrollmentStore()
        _ = try makeParent(store: store)
        let matching = pendingEntry(code: "pair-match", entryInviteId: inviteId, name: "Alex")
        let other = pendingEntry(code: "pair-other", entryInviteId: otherInviteId, name: "Sam")
        var capturedQuery: String?
        let client = stubClient { request in
            capturedQuery = request.url?.query
            return (200, Data("{\"capabilities\":{\"can_approve\":true,\"assignable_roles\":[\"user\",\"fledgling\"]},\"pending\":[\(matching),\(other)]}".utf8))
        }
        let manager = EnrollmentManager(store: store, client: client, now: { self.fixedNow })

        let found = try await manager.lookupPendingJoins(inviteId: inviteId)

        XCTAssertEqual(found.joiners.map(\.code), ["pair-match"])
        XCTAssertEqual(found.joiners.first?.displayName, "Alex")
        XCTAssertEqual(found.joiners.first?.inviteId, inviteId)
        XCTAssertEqual(found.can, Capabilities([.approve], assignableRoles: [.user, .fledgling]))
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
        model.lettingIn.startParentInvite()
        expectedInvite = try XCTUnwrap(model.lettingIn.parentInviteId)

        await model.lettingIn.refreshParentInvitePending()

        XCTAssertEqual(model.lettingIn.knownPendingJoiners.map(\.code), ["pair-match"])
        XCTAssertEqual(model.lettingIn.pendingJoiner?.displayName, "Alex")
        XCTAssertNil(model.lettingIn.joinApprovalStatus)
        model.lettingIn.stopParentInvite()
        // Leaving keeps the watched joiners for the kept invite.
        XCTAssertEqual(model.lettingIn.knownPendingJoiners.map(\.code), ["pair-match"])
    }

    @MainActor
    func testReopeningCardWithinWindowReusesInvite() throws {
        let (defaults, suite) = makeInviteDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = InMemoryEnrollmentStore()
        _ = try makeParent(store: store)
        var current = Date(timeIntervalSince1970: 1_700_000_000)
        let client = stubClient { _ in (200, Data(#"{"pending":[]}"#.utf8)) }
        let model = makeModel(
            store: store, client: client,
            parentInviteDefaults: defaults, parentInviteNow: { current })

        model.lettingIn.startParentInvite()
        let firstId = try XCTUnwrap(model.lettingIn.parentInviteId)
        let firstPayload = try XCTUnwrap(model.lettingIn.parentInvitePayload)
        XCTAssertEqual(model.lettingIn.parentInviteCreatedAt, current)
        XCTAssertEqual(model.lettingIn.parentInviteRemainingMinutes, 10)
        XCTAssertEqual(model.lettingIn.parentInviteLifetimeText, "This code works for about 10 minutes")

        // Wandering off and coming back within the window
        // shows the same code, with its remaining minutes.
        model.lettingIn.stopParentInvite()
        XCTAssertEqual(model.lettingIn.parentInviteId, firstId)
        current = Date(timeIntervalSince1970: 1_700_000_000 + 4 * 60)
        model.lettingIn.startParentInvite()
        XCTAssertEqual(model.lettingIn.parentInviteId, firstId)
        XCTAssertEqual(model.lettingIn.parentInvitePayload, firstPayload)
        XCTAssertEqual(model.lettingIn.parentInviteRemainingMinutes, 6)
        XCTAssertEqual(model.lettingIn.parentInviteLifetimeText, "This code works for about 6 minutes")
        model.lettingIn.stopParentInvite()

        // Relaunching with the same persisted invite (same
        // family, same defaults) keeps the same code too.
        let relaunched = makeModel(
            store: store, client: client, familyStore: model.familyStore,
            parentInviteDefaults: defaults, parentInviteNow: { current })
        XCTAssertEqual(relaunched.lettingIn.parentInviteId, firstId)
        relaunched.lettingIn.startParentInvite()
        XCTAssertEqual(relaunched.lettingIn.parentInviteId, firstId)
        XCTAssertEqual(relaunched.lettingIn.parentInvitePayload, firstPayload)
        relaunched.lettingIn.stopParentInvite()
        model.lettingIn.stopParentInvite()
    }

    @MainActor
    func testAgedOutInviteRotates() throws {
        let (defaults, suite) = makeInviteDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = InMemoryEnrollmentStore()
        _ = try makeParent(store: store)
        var current = Date(timeIntervalSince1970: 1_700_000_000)
        let client = stubClient { _ in (200, Data(#"{"pending":[]}"#.utf8)) }
        let model = makeModel(
            store: store, client: client,
            parentInviteDefaults: defaults, parentInviteNow: { current })

        model.lettingIn.startParentInvite()
        let firstId = try XCTUnwrap(model.lettingIn.parentInviteId)

        // Still fresh just inside the window: same invite.
        current = Date(timeIntervalSince1970: 1_700_000_000 + 599)
        model.lettingIn.startParentInvite()
        XCTAssertEqual(model.lettingIn.parentInviteId, firstId)

        // Aged past 10 minutes: the next showing is a fresh invite.
        current = Date(timeIntervalSince1970: 1_700_000_000 + 601)
        model.lettingIn.startParentInvite()
        let rotatedId = try XCTUnwrap(model.lettingIn.parentInviteId)
        XCTAssertNotEqual(rotatedId, firstId)
        XCTAssertTrue(EntryCode.isWellFormedInviteId(rotatedId))
        XCTAssertEqual(model.lettingIn.parentInviteCreatedAt, current)
        XCTAssertEqual(model.lettingIn.parentInviteRemainingMinutes, 10)
        model.lettingIn.stopParentInvite()
    }

    @MainActor
    func testWatchedSetAfterLeavingAndReturningStillContainsPendingForKeptInvite() async throws {
        let (defaults, suite) = makeInviteDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = InMemoryEnrollmentStore()
        _ = try makeParent(store: store)
        var current = Date(timeIntervalSince1970: 1_700_000_000)
        var expectedInvite = ""
        let client = stubClient { [self] _ in
            let matching = self.pendingEntry(
                code: "pair-match", entryInviteId: expectedInvite, name: "Alex")
            let other = self.pendingEntry(
                code: "pair-other", entryInviteId: self.otherInviteId, name: "Sam")
            return (200, Data("{\"pending\":[\(matching),\(other)]}".utf8))
        }
        let model = makeModel(
            store: store, client: client,
            parentInviteDefaults: defaults, parentInviteNow: { current })

        model.lettingIn.startParentInvite()
        expectedInvite = try XCTUnwrap(model.lettingIn.parentInviteId)
        await model.lettingIn.refreshParentInvitePending()
        XCTAssertEqual(model.lettingIn.knownPendingJoiners.map(\.code), ["pair-match"])

        // Leave and return: the same invite is shown again and
        // the pending tagged with it is still watched, so its
        // Bluetooth identity still matches on this card.
        model.lettingIn.stopParentInvite()
        current = Date(timeIntervalSince1970: 1_700_000_000 + 3 * 60)
        model.lettingIn.startParentInvite()
        XCTAssertEqual(model.lettingIn.parentInviteId, expectedInvite)
        XCTAssertEqual(model.lettingIn.knownPendingJoiners.map(\.code), ["pair-match"])
        let pending = try XCTUnwrap(model.lettingIn.knownPendingJoiners.first)
        XCTAssertEqual(
            Presence.matchPending(
                token: Presence.expectedToken(for: pending),
                pending: model.lettingIn.knownPendingJoiners, inviteId: model.lettingIn.parentInviteId)?.code,
            "pair-match")
        model.lettingIn.stopParentInvite()

        // After a relaunch the watched set is rebuilt from the
        // persisted invite: the new model starts empty, restores
        // the invite, and its refresh finds the same pending.
        let relaunched = makeModel(
            store: store, client: client, familyStore: model.familyStore,
            parentInviteDefaults: defaults, parentInviteNow: { current })
        XCTAssertEqual(relaunched.lettingIn.parentInviteId, expectedInvite)
        XCTAssertTrue(relaunched.lettingIn.knownPendingJoiners.isEmpty)
        relaunched.lettingIn.startParentInvite()
        XCTAssertEqual(relaunched.lettingIn.parentInviteId, expectedInvite)
        await relaunched.lettingIn.refreshParentInvitePending()
        XCTAssertEqual(relaunched.lettingIn.knownPendingJoiners.map(\.code), ["pair-match"])
        relaunched.lettingIn.stopParentInvite()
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
        model.joining.displayNameDraft = "Alex"
        model.joining.deviceLabelDraft = "Kid iPhone"
        await model.joining.createIdentityAndBegin(inviteId: inviteId)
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
        model.joining.abandonPendingJoin()
    }
}

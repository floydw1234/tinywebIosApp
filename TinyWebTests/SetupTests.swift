import XCTest
@testable import TinyWeb

/// First-run "Set up a new family" tests: /setup/status gating,
/// the founder payload, identity persistence through the same
/// store enrollment uses, and the 409 path. There is no
/// recovery-card step: setup completes at enrollment. All node calls go through a stub transport.
final class SetupTests: XCTestCase {

    override func setUp() {
        super.setUp()
        SodiumKit.initialize()
    }

    // MARK: Fixtures

    /// A TinyWebClient wired to a stub transport (no network).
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
        let manager = EnrollmentManager(store: store, client: client, now: { 1_700_000_000 })
        let sessions = GroupSessionManager(
            identityProvider: { try manager.identity() },
            stateFileURL: FileManager.default.temporaryDirectory
                .appendingPathComponent("tw-setup-\(UUID().uuidString).json")
        )
        return AppModel(
            enrollmentManager: manager,
            groupSessions: sessions,
            configuration: client.configuration
        )
    }

    /// A stub node that answers /setup/status with the given
    /// freshness and echoes the posted pubkeys from /setup/founder.
    private func stubNode(fresh: Bool) -> TinyWebClient {
        stubClient { request in
            let path = request.url?.path ?? ""
            if path.hasSuffix("/setup/status") {
                let count = fresh ? 0 : 3
                return (200, Data("{\"fresh\":\(fresh),\"member_count\":\(count)}".utf8))
            }
            if path.hasSuffix("/setup/founder") {
                guard let body = request.httpBody,
                      let object = try? JSONSerialization.jsonObject(with: body),
                      let fields = object as? [String: Any],
                      let member = fields["member_pubkey"] as? String,
                      let device = fields["device_pubkey"] as? String else {
                    return (400, Data(#"{"error":"bad founder body"}"#.utf8))
                }
                return (200, Data("{\"member_pubkey\":\"\(member)\",\"device_pubkey\":\"\(device)\"}".utf8))
            }
            return (404, Data(#"{"error":"unexpected"}"#.utf8))
        }
    }

    // MARK: /setup/status gating

    @MainActor
    func testSetupStatusFreshMakesSetupThePrimaryAction() async {
        let model = makeModel(store: InMemoryEnrollmentStore(), client: stubNode(fresh: true))
        await model.joining.loadSetupStatus()
        XCTAssertEqual(model.joining.setupStatus, SetupStatus(fresh: true, member_count: 0))
        XCTAssertTrue(model.joining.isFreshHousehold)
        XCTAssertNil(model.errorMessage)
        XCTAssertFalse(model.isEnrolled)
    }

    @MainActor
    func testSetupStatusNotFreshShowsExistingJoinFlow() async {
        let model = makeModel(store: InMemoryEnrollmentStore(), client: stubNode(fresh: false))
        await model.joining.loadSetupStatus()
        XCTAssertEqual(model.joining.setupStatus, SetupStatus(fresh: false, member_count: 3))
        XCTAssertFalse(model.joining.isFreshHousehold)
        XCTAssertNil(model.errorMessage)
    }

    @MainActor
    func testSetupStatusFailureSurfacesErrorAndFallsBackToJoin() async {
        let client = stubClient { _ in
            (500, Data(#"{"error":"node unavailable"}"#.utf8))
        }
        let model = makeModel(store: InMemoryEnrollmentStore(), client: client)
        await model.joining.loadSetupStatus()
        XCTAssertNil(model.joining.setupStatus)
        XCTAssertFalse(model.joining.isFreshHousehold)
        XCTAssertEqual(model.errorMessage, "node unavailable")
    }

    // MARK: Founder payload + persistence

    func testFounderSubmitPostsContractPayloadAndStoresIdentity() async throws {
        let store = InMemoryEnrollmentStore()
        var captured: URLRequest?
        let client = stubClient { request in
            captured = request
            guard let body = request.httpBody,
                  let object = try? JSONSerialization.jsonObject(with: body),
                  let fields = object as? [String: Any],
                  let member = fields["member_pubkey"] as? String,
                  let device = fields["device_pubkey"] as? String else {
                return (400, Data(#"{"error":"bad founder body"}"#.utf8))
            }
            return (200, Data("{\"member_pubkey\":\"\(member)\",\"device_pubkey\":\"\(device)\"}".utf8))
        }
        let manager = EnrollmentManager(store: store, client: client, now: { 1_700_000_000 })

        let outcome = try await manager.setupFounder(
            displayName: "Founder Parent", deviceLabel: "Parent iPhone"
        )

        // The request goes to the contract endpoint with the five
        // required contract fields and the family's id. `recovery_pubkey`
        // is optional and is omitted entirely (not null, not an
        // empty string): the exact key set proves its absence.
        let request = try XCTUnwrap(captured)
        XCTAssertTrue(request.url?.path.hasSuffix("/setup/founder") == true)
        XCTAssertEqual(request.httpMethod, "POST")
        let fields = try jsonBody(of: request)
        XCTAssertEqual(
            Set(fields.keys),
            ["display_name", "device_label", "member_pubkey", "device_pubkey", "device_cert",
             "family_id", "family_id_created_at", "family_id_signature"]
        )
        XCTAssertNil(fields["recovery_pubkey"])
        XCTAssertEqual(fields["display_name"] as? String, "Founder Parent")
        XCTAssertEqual(fields["device_label"] as? String, "Parent iPhone")

        // Both pubkeys are well-formed and distinct.
        let memberHex = try XCTUnwrap(fields["member_pubkey"] as? String)
        let deviceHex = try XCTUnwrap(fields["device_pubkey"] as? String)
        for hex in [memberHex, deviceHex] {
            XCTAssertEqual(try TinyWebHex.decode(hex).count, 32)
        }
        XCTAssertEqual(Set([memberHex, deviceHex]).count, 2)

        // The device cert is the enrollment cert: serialized
        // DeviceCertificate over the posted keys, member-signed.
        let cert = try DeviceCertificate(
            decoding: TinyWebHex.decode(XCTUnwrap(fields["device_cert"] as? String))
        )
        XCTAssertEqual(cert.memberPubkey.twHex, memberHex)
        XCTAssertEqual(cert.devicePubkey.twHex, deviceHex)
        XCTAssertEqual(cert.label, "Parent iPhone")
        XCTAssertEqual(cert.expiresAt, 0)
        let digest = try Digests.deviceCertificateDigest(cert: cert)
        XCTAssertTrue(try SodiumKit.verifyDetached(
            signature: cert.signature, message: digest,
            publicKey: TinyWebHex.decode(memberHex)
        ))

        // The family is founded with its id, signed by the new founder.
        let familyId = try TinyWebHex.decode(XCTUnwrap(fields["family_id"] as? String))
        XCTAssertEqual(familyId.count, 32)
        let familyIdAt = try XCTUnwrap((fields["family_id_created_at"] as? NSNumber)?.uint64Value)
        XCTAssertEqual(familyIdAt, 1_700_000_000)
        let familyIdDigest = try Digests.familyIdDigest(
            householdFounderPubkey: TinyWebHex.decode(memberHex), familyId: familyId, createdAt: familyIdAt)
        XCTAssertTrue(try SodiumKit.verifyDetached(
            signature: TinyWebHex.decode(XCTUnwrap(fields["family_id_signature"] as? String)),
            message: familyIdDigest, publicKey: TinyWebHex.decode(memberHex)
        ))

        // No recovery_pubkey was sent (checked above), and the
        // outcome holds no recovery secret: there is no recovery
        // card, and nothing about recovery is returned, shown
        // or stored.

        // Success persists exactly like a completed enrollment:
        // seeds + enrolled meta in the same store, readable back
        // through the same identity path.
        let meta = try XCTUnwrap(try manager.meta())
        XCTAssertEqual(meta.phase, .enrolled)
        XCTAssertEqual(meta.displayName, "Founder Parent")
        XCTAssertEqual(meta.deviceLabel, "Parent iPhone")
        XCTAssertEqual(meta.memberPubkey, memberHex)
        XCTAssertEqual(meta.devicePubkey, deviceHex)
        XCTAssertEqual(meta.enrolledAt, 1_700_000_000)
        XCTAssertEqual(outcome.meta, meta)
        let identity = try manager.identity()
        XCTAssertEqual(identity.member.publicKey.twHex, memberHex)
        XCTAssertEqual(identity.device.publicKey.twHex, deviceHex)
        XCTAssertNotNil(try store.loadMemberSeed())
        XCTAssertNotNil(try store.loadDeviceSeed())
    }

    // MARK: Client contract: recovery_pubkey optional

    func testClientSetupFounderOmitsRecoveryPubkeyWhenNotPassed() async throws {
        var captured: URLRequest?
        let client = stubClient { request in
            captured = request
            return (200, Data(#"{"member_pubkey":"m","device_pubkey":"d"}"#.utf8))
        }
        _ = try await client.setupFounder(
            displayName: "Founder Parent",
            deviceLabel: "Parent iPhone",
            memberPubkeyHex: String(repeating: "01", count: 32),
            devicePubkeyHex: String(repeating: "02", count: 32),
            deviceCertHex: String(repeating: "03", count: 32)
        )
        let fields = try jsonBody(of: XCTUnwrap(captured))
        XCTAssertEqual(
            Set(fields.keys),
            ["display_name", "device_label", "member_pubkey", "device_pubkey", "device_cert"]
        )
        XCTAssertNil(fields["recovery_pubkey"])
    }

    func testClientSetupFounderSendsRecoveryPubkeyUnchangedWhenPassed() async throws {
        var captured: URLRequest?
        let client = stubClient { request in
            captured = request
            return (200, Data(#"{"member_pubkey":"m","device_pubkey":"d"}"#.utf8))
        }
        let recoveryHex = String(repeating: "ab", count: 32)
        _ = try await client.setupFounder(
            displayName: "Founder Parent",
            deviceLabel: "Parent iPhone",
            memberPubkeyHex: String(repeating: "01", count: 32),
            devicePubkeyHex: String(repeating: "02", count: 32),
            deviceCertHex: String(repeating: "03", count: 32),
            recoveryPubkeyHex: recoveryHex
        )
        let fields = try jsonBody(of: XCTUnwrap(captured))
        XCTAssertEqual(
            Set(fields.keys),
            ["display_name", "device_label", "member_pubkey", "device_pubkey", "device_cert", "recovery_pubkey"]
        )
        XCTAssertEqual(fields["recovery_pubkey"] as? String, recoveryHex)
    }

    func testFounderConflictSurfacesErrorAndStoresNothing() async throws {
        let store = InMemoryEnrollmentStore()
        let client = stubClient { _ in
            (409, Data(#"{"error":"Household already set up"}"#.utf8))
        }
        let manager = EnrollmentManager(store: store, client: client, now: { 1_700_000_000 })
        do {
            _ = try await manager.setupFounder(displayName: "Late Parent", deviceLabel: "Phone")
            XCTFail("expected the 409 to throw")
        } catch let error as TinyWebClientError {
            XCTAssertEqual(error, .node(status: 409, message: "Household already set up"))
        }
        XCTAssertNil(try manager.meta())
        XCTAssertNil(try store.loadMemberSeed())
        XCTAssertNil(try store.loadDeviceSeed())
        XCTAssertThrowsError(try manager.identity()) { error in
            XCTAssertEqual(error as? EnrollmentError, .keysNotLoaded)
        }
    }

    // MARK: Founder success completes setup (AppModel)

    @MainActor
    func testFounderSuccessCompletesSetupAndOpensHouse() async throws {
        let store = InMemoryEnrollmentStore()
        let model = makeModel(store: store, client: stubNode(fresh: true))
        model.joining.displayNameDraft = "Founder Parent"
        model.joining.deviceLabelDraft = "Parent iPhone"

        await model.joining.loadSetupStatus()
        XCTAssertTrue(model.joining.isFreshHousehold)
        await model.joining.submitFounderSetup()

        XCTAssertNil(model.errorMessage)
        XCTAssertTrue(model.isEnrolled)
        XCTAssertEqual(model.meta?.phase, .enrolled)
        XCTAssertNotNil(model.signedClient)
        // Tabs unlock through the existing visibility rules.
        XCTAssertTrue(model.visibleFeatures.map(\.id).contains(FeatureRegistry.peopleId))
        XCTAssertTrue(model.visibleFeatures.map(\.id).contains(FeatureRegistry.chatId))
        XCTAssertTrue(model.visibleFeatures.map(\.id).contains(FeatureRegistry.eventsId))

        // There is no backup-card step: setup is complete the
        // moment the founder is enrolled, and the shell goes
        // straight to the House.
        XCTAssertEqual(model.shellRoute, .house)
    }

    // MARK: Shell: gate before enrollment, tabs after

    @MainActor
    func testEnrolledTabSetIsPeopleChatEventsAndNotJoin() async {
        let store = InMemoryEnrollmentStore()
        let model = makeModel(store: store, client: stubNode(fresh: true))
        model.joining.displayNameDraft = "Founder Parent"
        model.joining.deviceLabelDraft = "Parent iPhone"
        await model.joining.submitFounderSetup()
        let ids = model.visibleFeatures.map(\.id)
        XCTAssertEqual(ids, ["people", "chat", "events", "settings"])
        XCTAssertTrue(ids.contains(FeatureRegistry.peopleId))
        XCTAssertTrue(ids.contains(FeatureRegistry.chatId))
        XCTAssertTrue(ids.contains(FeatureRegistry.eventsId))
        XCTAssertTrue(ids.contains(FeatureRegistry.settingsId))
        XCTAssertFalse(ids.contains(FeatureRegistry.joinId))
        XCTAssertEqual(model.shellRoute, .house)
        XCTAssertFalse(model.showsEnrollmentGate)
    }

    @MainActor
    func testUnenrolledStateSelectsTheGate() {
        let model = makeModel(store: InMemoryEnrollmentStore(), client: stubNode(fresh: false))
        XCTAssertFalse(model.isEnrolled)
        XCTAssertFalse(model.isPending)
        XCTAssertEqual(model.shellRoute, .startGate)
        XCTAssertTrue(model.showsEnrollmentGate)
        let ids = model.visibleFeatures.map(\.id)
        XCTAssertEqual(ids, [])
        XCTAssertFalse(ids.contains(FeatureRegistry.joinId))
    }

    @MainActor
    func testShellRoutePendingSelectsPendingGate() {
        let pendingRoute = AppModel.shellRouteForEnrollment(isEnrolled: false, isPending: true)
        XCTAssertEqual(pendingRoute, .pendingGate)
        let enrolledRoute = AppModel.shellRouteForEnrollment(isEnrolled: true, isPending: true)
        XCTAssertEqual(enrolledRoute, .house)
        let startRoute = AppModel.shellRouteForEnrollment(isEnrolled: false, isPending: false)
        XCTAssertEqual(startRoute, .startGate)
    }

    @MainActor
    func testFounderConflictAtModelSurfacesErrorAndReturnsToJoinFlow() async throws {
        let store = InMemoryEnrollmentStore()
        let client = stubClient { request in
            let path = request.url?.path ?? ""
            if path.hasSuffix("/setup/status") {
                return (200, Data(#"{"fresh":true,"member_count":0}"#.utf8))
            }
            return (409, Data(#"{"error":"Household already set up"}"#.utf8))
        }
        let model = makeModel(store: store, client: client)
        model.joining.displayNameDraft = "Late Parent"
        model.joining.deviceLabelDraft = "Phone"

        await model.joining.loadSetupStatus()
        XCTAssertTrue(model.joining.isFreshHousehold)
        await model.joining.submitFounderSetup()

        XCTAssertEqual(model.errorMessage, "Household already set up")
        XCTAssertFalse(model.isEnrolled)
        // Back on the existing join flow, with nothing stored.
        XCTAssertFalse(model.joining.isFreshHousehold)
        XCTAssertNil(try store.loadMeta())
        XCTAssertNil(try store.loadMemberSeed())
        XCTAssertNil(try store.loadDeviceSeed())
    }

    // MARK: Setup code

    /// A setup QR may carry the code its box shows; anything else none.
    func testTheSetupCodeRidesInTheSetupQR() throws {
        let plain = EntryCode.setupString(nodeBase: "https://box.test")
        XCTAssertNil(EntryCode.setupCode(in: plain))
        XCTAssertEqual(EntryCode.setupCode(in: plain + "&code=ABCD-EFGH"), "ABCD-EFGH")
        XCTAssertEqual(try EntryCode.parse(plain + "&code=ABCD-EFGH"), try EntryCode.parse(plain))
        XCTAssertNil(EntryCode.setupCode(in: "https://elsewhere.test/?code=ABCD-EFGH"))
    }

    /// The box asks for its code: the name step asks the person, and
    /// sends what they typed.
    @MainActor
    func testABoxThatAsksForItsCodeGetsIt() async throws {
        var sent: [String?] = []
        let client = stubClient { request in
            let path = request.url?.path ?? ""
            if path.hasSuffix("/setup/status") {
                return (200, Data(#"{"fresh":true,"member_count":0,"needs_setup_code":true}"#.utf8))
            }
            if path.hasSuffix("/setup/founder"), let body = request.httpBody,
               let fields = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
                sent.append(fields["setup_code"] as? String)
                return (403, Data(#"{"error":"That is not this box's setup code. The box shows it when it starts.","code":"setup_code_needed"}"#.utf8))
            }
            return (404, Data(#"{"error":"unexpected"}"#.utf8))
        }
        let model = makeModel(store: InMemoryEnrollmentStore(), client: client)
        model.joining.handleScannedEntryCode(EntryCode.setupString(nodeBase: "https://box.test"))
        model.joining.displayNameDraft = "Will"
        XCTAssertFalse(model.joining.asksForSetupCode)
        await model.joining.submitScannedEntry()
        XCTAssertTrue(model.joining.asksForSetupCode)
        XCTAssertEqual(sent, [], "nothing is tried without it")
        XCTAssertEqual(model.errorMessage, "Enter the setup code that your family box shows.")

        model.joining.setupCodeDraft = " abcd-efgh "
        await model.joining.submitScannedEntry()
        XCTAssertEqual(sent, ["abcd-efgh"])
        XCTAssertEqual(model.errorMessage, "That is not this box's setup code. The box shows it when it starts.")
        XCTAssertNotNil(model.joining.entryRoute, "the person can correct it")
        XCTAssertTrue(model.familyStore.families.isEmpty)
    }
}

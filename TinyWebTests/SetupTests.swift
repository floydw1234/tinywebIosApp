import XCTest
@testable import TinyWeb

/// First-run "Set up a new family" tests: /setup/status gating,
/// the founder payload, identity persistence through the same
/// store enrollment uses, the one-time recovery-card step, and
/// the 409 path. All node calls go through a stub transport.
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
        await model.loadSetupStatus()
        XCTAssertEqual(model.setupStatus, SetupStatus(fresh: true, member_count: 0))
        XCTAssertTrue(model.isFreshHousehold)
        XCTAssertNil(model.errorMessage)
        XCTAssertFalse(model.isEnrolled)
    }

    @MainActor
    func testSetupStatusNotFreshShowsExistingJoinFlow() async {
        let model = makeModel(store: InMemoryEnrollmentStore(), client: stubNode(fresh: false))
        await model.loadSetupStatus()
        XCTAssertEqual(model.setupStatus, SetupStatus(fresh: false, member_count: 3))
        XCTAssertFalse(model.isFreshHousehold)
        XCTAssertNil(model.errorMessage)
    }

    @MainActor
    func testSetupStatusFailureSurfacesErrorAndFallsBackToJoin() async {
        let client = stubClient { _ in
            (500, Data(#"{"error":"node unavailable"}"#.utf8))
        }
        let model = makeModel(store: InMemoryEnrollmentStore(), client: client)
        await model.loadSetupStatus()
        XCTAssertNil(model.setupStatus)
        XCTAssertFalse(model.isFreshHousehold)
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

        // The request goes to the contract endpoint with exactly
        // the six contract fields.
        let request = try XCTUnwrap(captured)
        XCTAssertTrue(request.url?.path.hasSuffix("/setup/founder") == true)
        XCTAssertEqual(request.httpMethod, "POST")
        let fields = try jsonBody(of: request)
        XCTAssertEqual(
            Set(fields.keys),
            ["display_name", "device_label", "member_pubkey", "device_pubkey", "device_cert", "recovery_pubkey"]
        )
        XCTAssertEqual(fields["display_name"] as? String, "Founder Parent")
        XCTAssertEqual(fields["device_label"] as? String, "Parent iPhone")

        // All three pubkeys are well-formed and distinct.
        let memberHex = try XCTUnwrap(fields["member_pubkey"] as? String)
        let deviceHex = try XCTUnwrap(fields["device_pubkey"] as? String)
        let recoveryHex = try XCTUnwrap(fields["recovery_pubkey"] as? String)
        for hex in [memberHex, deviceHex, recoveryHex] {
            XCTAssertEqual(try TinyWebHex.decode(hex).count, 32)
        }
        XCTAssertEqual(Set([memberHex, deviceHex, recoveryHex]).count, 3)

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

        // The recovery secret is the seed of the posted recovery
        // keypair (and of no other keypair).
        let recoverySeed = try TinyWebHex.decode(outcome.recoverySecretHex)
        XCTAssertEqual(recoverySeed.count, 32)
        XCTAssertEqual(outcome.recoveryPubkeyHex, recoveryHex)
        XCTAssertEqual(
            try SodiumKit.signKeyPair(seed: recoverySeed).publicKey.twHex, recoveryHex
        )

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

    // MARK: Backup-card step (AppModel)

    @MainActor
    func testFounderSuccessAdvancesToBackupCardAndContinueNeedsConfirmation() async throws {
        let store = InMemoryEnrollmentStore()
        let model = makeModel(store: store, client: stubNode(fresh: true))
        model.displayNameDraft = "Founder Parent"
        model.deviceLabelDraft = "Parent iPhone"

        await model.loadSetupStatus()
        XCTAssertTrue(model.isFreshHousehold)
        await model.submitFounderSetup()

        XCTAssertNil(model.errorMessage)
        XCTAssertTrue(model.isEnrolled)
        XCTAssertEqual(model.meta?.phase, .enrolled)
        XCTAssertNotNil(model.signedClient)
        // Tabs unlock through the existing visibility rules.
        XCTAssertTrue(model.visibleFeatures.map(\.id).contains(FeatureRegistry.peopleId))
        XCTAssertTrue(model.visibleFeatures.map(\.id).contains(FeatureRegistry.chatId))
        XCTAssertTrue(model.visibleFeatures.map(\.id).contains(FeatureRegistry.eventsId))

        // The backup-card step is shown once, carrying only the
        // recovery secret (member/device secrets never appear).
        XCTAssertTrue(model.showsRecoveryBackup)
        let recoverySecretHex = try XCTUnwrap(model.recoverySecretHex)
        XCTAssertEqual(recoverySecretHex.count, 64)
        XCTAssertEqual(try TinyWebHex.decode(recoverySecretHex).count, 32)

        // Continue is gated on the saved-it confirmation.
        XCTAssertFalse(model.canContinueFromRecoveryBackup)
        await model.continueFromRecoveryBackup()
        XCTAssertTrue(model.showsRecoveryBackup)
        model.recoverySaveConfirmed = true
        XCTAssertTrue(model.canContinueFromRecoveryBackup)
    }

    // MARK: Shell: gate before enrollment, tabs after

    @MainActor
    func testEnrolledTabSetIsPeopleChatEventsAndNotJoin() async {
        let store = InMemoryEnrollmentStore()
        let model = makeModel(store: store, client: stubNode(fresh: true))
        model.displayNameDraft = "Founder Parent"
        model.deviceLabelDraft = "Parent iPhone"
        await model.submitFounderSetup()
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
        model.displayNameDraft = "Late Parent"
        model.deviceLabelDraft = "Phone"

        await model.loadSetupStatus()
        XCTAssertTrue(model.isFreshHousehold)
        await model.submitFounderSetup()

        XCTAssertEqual(model.errorMessage, "Household already set up")
        XCTAssertFalse(model.isEnrolled)
        XCTAssertFalse(model.showsRecoveryBackup)
        // Back on the existing join flow, with nothing stored.
        XCTAssertFalse(model.isFreshHousehold)
        XCTAssertNil(try store.loadMeta())
        XCTAssertNil(try store.loadMemberSeed())
        XCTAssertNil(try store.loadDeviceSeed())
    }
}

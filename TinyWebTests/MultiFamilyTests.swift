import XCTest
@testable import TinyWeb

/// Multi-family: migration of the single enrollment, adding a
/// second family through the Settings scan path (join route),
/// switching A -> B -> A with no state leaking, and the gate
/// appearing only at zero families. All node calls go through
/// one stub transport that routes by box host, like SetupTests.
final class MultiFamilyTests: XCTestCase {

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

    /// One stub node behaviour for every box: founder echoes
    /// the posted keys, begin goes pending, status follows
    /// `statusByHost`, and each box lists only its own person.
    private func multiBoxClient(
        statusByHost: [String: String] = [:]
    ) -> TinyWebClient {
        stubClient { request in
            let path = request.url?.path ?? ""
            let host = request.url?.host ?? ""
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
            if path.hasSuffix("/enroll/begin") {
                guard let body = request.httpBody,
                      let object = try? JSONSerialization.jsonObject(with: body),
                      let fields = object as? [String: Any] else {
                    return (400, Data(#"{"error":"bad begin body"}"#.utf8))
                }
                let member = fields["member_pubkey"] as? String ?? ""
                let device = fields["device_pubkey"] as? String ?? ""
                return (200, Data("""
                    {"status":"pending","code":"pair-\(host)","expires_at":1700000600,\
                    "member_pubkey":"\(member)","device_pubkey":"\(device)"}
                    """.utf8))
            }
            if path.hasSuffix("/enroll/status") {
                let status = statusByHost[host] ?? "pending"
                return (200, Data("{\"status\":\"\(status)\"}".utf8))
            }
            if path.hasSuffix("/users") {
                let personName = host == "node-b.test" ? "Bee Person" : "Ay Person"
                return (200, Data("{\"users\":[{\"pubkey\":\"pk-\(host)\",\"username\":\"\(personName)\"}]}".utf8))
            }
            if path.hasSuffix("/messages/conversations") {
                return (200, Data())
            }
            if path.hasSuffix("/groups") {
                return (200, Data(#"{"groups":[]}"#.utf8))
            }
            if path.hasSuffix("/events") {
                return (200, Data(#"{"events":[]}"#.utf8))
            }
            if path.hasSuffix("/household/config") {
                return (404, Data(#"{"error":"no config"}"#.utf8))
            }
            return (404, Data(#"{"error":"unexpected"}"#.utf8))
        }
    }

    @MainActor
    private func makeModel(
        familyStore: FamilyStore,
        manager: EnrollmentManager,
        client: TinyWebClient
    ) -> AppModel {
        let sessions = GroupSessionManager(
            identityProvider: { try manager.identity() },
            stateFileURL: FileManager.default.temporaryDirectory
                .appendingPathComponent("tw-multi-\(UUID().uuidString).json")
        )
        return AppModel(
            enrollmentManager: manager,
            groupSessions: sessions,
            configuration: client.configuration,
            familyStore: familyStore
        )
    }

    /// Seeds the legacy single-enrollment store the way the
    /// shipped app holds William's sign-in today.
    private func seedLegacyEnrollment(
        store: InMemoryEnrollmentStore, displayName: String = "William"
    ) throws -> (member: TWSignKeyPair, device: TWSignKeyPair, meta: EnrollmentMeta) {
        let member = try SodiumKit.generateSignKeyPair()
        let device = try SodiumKit.generateSignKeyPair()
        try store.saveMemberSeed(member.seed)
        try store.saveDeviceSeed(device.seed)
        let seededMeta = EnrollmentMeta(
            displayName: displayName,
            deviceLabel: "William iPhone",
            memberPubkey: member.publicKey.twHex,
            devicePubkey: device.publicKey.twHex,
            phase: .enrolled,
            enrolledAt: 1_699_000_000
        )
        try store.saveMeta(seededMeta)
        return (member, device, seededMeta)
    }

    // MARK: Migration

    func testMigrationTurnsSingleEnrollmentIntoRecordOneWithSameKeysAndMeta() throws {
        let legacyStore = InMemoryEnrollmentStore()
        let seeded = try seedLegacyEnrollment(store: legacyStore)
        let families = FamilyStore.inMemory(legacyStore: legacyStore)
        let defaultNode = URL(string: "https://node-a.test/api")!

        let migrated = try families.migrateIfNeeded(defaultNodeURL: defaultNode)

        let record = try XCTUnwrap(migrated)
        XCTAssertEqual(families.families.count, 1)
        XCTAssertEqual(families.activeFamilyId, record.id)
        XCTAssertEqual(record.meta, seeded.meta)
        XCTAssertEqual(record.memberSeed, seeded.member.seed)
        XCTAssertEqual(record.deviceSeed, seeded.device.seed)
        XCTAssertEqual(record.nodeURLString, "https://node-a.test/api")
        XCTAssertEqual(record.label, "William · https://node-a.test/api")
        // The legacy accounts themselves are untouched.
        let legacyMetaAfter = try legacyStore.loadMeta()
        XCTAssertEqual(legacyMetaAfter, seeded.meta)
        let legacyMemberAfter = try legacyStore.loadMemberSeed()
        XCTAssertEqual(legacyMemberAfter, seeded.member.seed)
        // The manager built for record #1 signs as the same person.
        let client = multiBoxClient()
        let scopedManager = EnrollmentManager(
            store: families.store(for: record.id), client: client,
            now: { 1_700_000_000 })
        let identity = try scopedManager.identity()
        XCTAssertEqual(identity.member.publicKey, seeded.member.publicKey)
        XCTAssertEqual(identity.device.publicKey, seeded.device.publicKey)
        // Migrating again changes nothing.
        let secondPass = try families.migrateIfNeeded(defaultNodeURL: defaultNode)
        XCTAssertNil(secondPass)
        XCTAssertEqual(families.families.count, 1)
    }

    func testMigrationWithNoLegacyEnrollmentLeavesZeroFamilies() throws {
        let families = FamilyStore.inMemory(
            legacyStore: InMemoryEnrollmentStore())
        let defaultNode = URL(string: "https://node-a.test/api")!
        let migrated = try families.migrateIfNeeded(defaultNodeURL: defaultNode)
        XCTAssertNil(migrated)
        XCTAssertTrue(families.families.isEmpty)
        XCTAssertNil(families.activeFamilyId)
    }

    // MARK: Add a second family via the Settings scan (join)

    @MainActor
    func testSettingsScanJoinAddsPendingFamilyAndStaysInHouse() async throws {
        let legacyStore = InMemoryEnrollmentStore()
        _ = try seedLegacyEnrollment(store: legacyStore)
        let families = FamilyStore.inMemory(legacyStore: legacyStore)
        let defaultNode = URL(string: "https://node-a.test/api")!
        _ = try families.migrateIfNeeded(defaultNodeURL: defaultNode)
        let client = multiBoxClient()
        let firstRecord = try XCTUnwrap(families.activeRecord)
        let manager = EnrollmentManager(
            store: families.store(for: firstRecord.id), client: client,
            now: { 1_700_000_000 })
        let model = makeModel(familyStore: families, manager: manager, client: client)
        await model.bootstrap()
        XCTAssertEqual(model.shellRoute, .house)
        model.selectedFeatureId = FeatureRegistry.settingsId

        model.displayNameDraft = "William"
        let joinText = EntryCode.joinString(
            nodeBase: "https://node-b.test/api", inviteCode: "invite-b")
        model.handleSettingsScannedCode(joinText)
        XCTAssertNotNil(model.entryRoute)
        await model.submitScannedEntry()

        // Added and switched to: pending, with fresh keys, and
        // the tabs (Settings context) never went away.
        XCTAssertEqual(model.families.count, 2)
        XCTAssertNotEqual(model.activeFamilyId, firstRecord.id)
        XCTAssertTrue(model.isPending)
        XCTAssertFalse(model.isEnrolled)
        XCTAssertEqual(model.shellRoute, .house)
        XCTAssertEqual(model.selectedFeatureId, FeatureRegistry.settingsId)
        XCTAssertEqual(
            model.configuration.baseURL, URL(string: "https://node-b.test/api")!)
        XCTAssertNotEqual(model.meta?.memberPubkey, firstRecord.meta.memberPubkey)
        // The first family is still held, exactly as it was.
        let firstAfter = model.families.first { $0.id == firstRecord.id }
        XCTAssertEqual(firstAfter, firstRecord)
        model.cancelPolling()
    }

    @MainActor
    func testSettingsScanJoinApprovedAtOnceEnrollsWithoutLeavingSettings() async throws {
        let legacyStore = InMemoryEnrollmentStore()
        _ = try seedLegacyEnrollment(store: legacyStore)
        let families = FamilyStore.inMemory(legacyStore: legacyStore)
        let defaultNode = URL(string: "https://node-a.test/api")!
        _ = try families.migrateIfNeeded(defaultNodeURL: defaultNode)
        let client = multiBoxClient(statusByHost: ["node-b.test": "approved"])
        let firstRecord = try XCTUnwrap(families.activeRecord)
        let manager = EnrollmentManager(
            store: families.store(for: firstRecord.id), client: client,
            now: { 1_700_000_000 })
        let model = makeModel(familyStore: families, manager: manager, client: client)
        await model.bootstrap()
        model.selectedFeatureId = FeatureRegistry.settingsId

        model.displayNameDraft = "William"
        let joinText = EntryCode.joinString(
            nodeBase: "https://node-b.test/api", inviteCode: "invite-b")
        model.handleSettingsScannedCode(joinText)
        await model.submitScannedEntry()

        XCTAssertEqual(model.families.count, 2)
        XCTAssertTrue(model.isEnrolled)
        XCTAssertEqual(model.shellRoute, .house)
        XCTAssertEqual(model.selectedFeatureId, FeatureRegistry.settingsId)
        XCTAssertEqual(
            model.configuration.baseURL, URL(string: "https://node-b.test/api")!)
        XCTAssertNotNil(model.signedClient)
    }

    // MARK: Switch A -> B -> A

    @MainActor
    func testSwitchFollowsActiveRecordAndStateDoesNotLeak() async throws {
        let families = FamilyStore.inMemory(
            legacyStore: InMemoryEnrollmentStore())
        let memberA = try SodiumKit.generateSignKeyPair()
        let deviceA = try SodiumKit.generateSignKeyPair()
        let memberB = try SodiumKit.generateSignKeyPair()
        let deviceB = try SodiumKit.generateSignKeyPair()
        let metaA = EnrollmentMeta(
            displayName: "Ay Name", deviceLabel: "iPhone",
            memberPubkey: memberA.publicKey.twHex,
            devicePubkey: deviceA.publicKey.twHex, phase: .enrolled)
        let metaB = EnrollmentMeta(
            displayName: "Bee Name", deviceLabel: "iPhone",
            memberPubkey: memberB.publicKey.twHex,
            devicePubkey: deviceB.publicKey.twHex, phase: .enrolled)
        let recordA = FamilyRecord(
            nodeURLString: "https://node-a.test/api", meta: metaA,
            memberSeed: memberA.seed, deviceSeed: deviceA.seed)
        let recordB = FamilyRecord(
            nodeURLString: "https://node-b.test/api", meta: metaB,
            memberSeed: memberB.seed, deviceSeed: deviceB.seed)
        _ = try families.addFamily(recordA)
        _ = try families.addFamily(recordB, makeActive: false)

        let client = multiBoxClient()
        let managerA = EnrollmentManager(
            store: families.store(for: recordA.id), client: client,
            now: { 1_700_000_000 })
        let model = makeModel(familyStore: families, manager: managerA, client: client)
        await model.bootstrap()

        XCTAssertEqual(model.activeFamilyId, recordA.id)
        XCTAssertEqual(
            model.signedClient?.configuration.baseURL,
            URL(string: "https://node-a.test/api")!)
        XCTAssertEqual(model.signedClient?.identity?.memberPubkeyHex, metaA.memberPubkey)
        let usersOnA = model.users.map(\.username)
        XCTAssertEqual(usersOnA, ["Ay Person"])

        await model.switchFamily(id: recordB.id)

        XCTAssertEqual(model.activeFamilyId, recordB.id)
        XCTAssertEqual(
            model.configuration.baseURL, URL(string: "https://node-b.test/api")!)
        XCTAssertEqual(
            model.signedClient?.configuration.baseURL,
            URL(string: "https://node-b.test/api")!)
        XCTAssertEqual(model.signedClient?.identity?.memberPubkeyHex, metaB.memberPubkey)
        XCTAssertEqual(model.meta?.displayName, "Bee Name")
        let usersOnB = model.users.map(\.username)
        XCTAssertEqual(usersOnB, ["Bee Person"])

        await model.switchFamily(id: recordA.id)

        XCTAssertEqual(model.activeFamilyId, recordA.id)
        XCTAssertEqual(
            model.signedClient?.configuration.baseURL,
            URL(string: "https://node-a.test/api")!)
        XCTAssertEqual(model.signedClient?.identity?.memberPubkeyHex, metaA.memberPubkey)
        let usersBackOnA = model.users.map(\.username)
        XCTAssertEqual(usersBackOnA, ["Ay Person"])
    }

    // MARK: Gate only at zero families

    @MainActor
    func testGateAppearsOnlyWithZeroFamilies() async throws {
        let families = FamilyStore.inMemory(
            legacyStore: InMemoryEnrollmentStore())
        let client = multiBoxClient()
        let manager = EnrollmentManager(
            store: InMemoryEnrollmentStore(), client: client,
            now: { 1_700_000_000 })
        let model = makeModel(familyStore: families, manager: manager, client: client)
        await model.bootstrap()
        XCTAssertTrue(model.families.isEmpty)
        XCTAssertEqual(model.shellRoute, .startGate)
        XCTAssertTrue(model.showsEnrollmentGate)

        // First family by the gate's own scan flow: setup.
        model.displayNameDraft = "Founder"
        let setupText = EntryCode.setupString(nodeBase: "https://node-a.test/api")
        model.handleScannedEntryCode(setupText)
        await model.submitScannedEntry()

        XCTAssertEqual(model.families.count, 1)
        XCTAssertTrue(model.isEnrolled)
        XCTAssertEqual(model.shellRoute, .house)
        XCTAssertFalse(model.showsEnrollmentGate)
    }

    @MainActor
    func testFirstFamilyJoinWaitsOnThePendingGate() async throws {
        let families = FamilyStore.inMemory(
            legacyStore: InMemoryEnrollmentStore())
        let client = multiBoxClient()
        let manager = EnrollmentManager(
            store: InMemoryEnrollmentStore(), client: client,
            now: { 1_700_000_000 })
        let model = makeModel(familyStore: families, manager: manager, client: client)
        await model.bootstrap()
        XCTAssertEqual(model.shellRoute, .startGate)

        model.displayNameDraft = "Joiner"
        let joinText = EntryCode.joinString(
            nodeBase: "https://node-b.test/api", inviteCode: "invite-b")
        model.handleScannedEntryCode(joinText)
        await model.submitScannedEntry()

        XCTAssertEqual(model.families.count, 1)
        XCTAssertTrue(model.isPending)
        XCTAssertEqual(model.shellRoute, .pendingGate)
        XCTAssertTrue(model.showsEnrollmentGate)
        model.cancelPolling()
    }
}

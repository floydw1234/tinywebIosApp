import XCTest
@testable import TinyWeb

/// Multi-family: migration of the single enrollment, adding a
/// second family through the Settings scan path (setup route —
/// scanned join codes are refused), switching A -> B -> A with
/// no state leaking, and the gate appearing only at zero
/// families. All node calls go through one stub transport that
/// routes by box host, like SetupTests.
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
        XCTAssertEqual(record.label, "https://node-a.test/api · William")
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

    // MARK: Scanned join codes add nothing

    @MainActor
    func testSettingsScanJoinCodeIsRefusedAndAddsNoFamily() async throws {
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

        let joinText = "tinyweb://v1/join?node=https%3A%2F%2Fnode-b.test%2Fapi&code=abc123"
        model.handleSettingsScannedCode(joinText)

        XCTAssertNil(model.entryRoute)
        XCTAssertNotNil(model.settingsScanMessage)
        await model.submitScannedEntry()
        XCTAssertEqual(model.families.count, 1)
        XCTAssertEqual(model.activeFamilyId, firstRecord.id)
        XCTAssertTrue(model.isEnrolled)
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

    // MARK: Store add / switch / remove

    func testFamilyStoreAddSwitchAndRemove() throws {
        let families = FamilyStore.inMemory(legacyStore: nil)
        let member = try SodiumKit.generateSignKeyPair()
        let device = try SodiumKit.generateSignKeyPair()
        let meta = EnrollmentMeta(
            displayName: "One", deviceLabel: "Phone",
            memberPubkey: member.publicKey.twHex,
            devicePubkey: device.publicKey.twHex, phase: .enrolled)
        let recordA = FamilyRecord(
            nodeURLString: "https://node-a.test/api", meta: meta,
            memberSeed: member.seed, deviceSeed: device.seed)
        _ = try families.addFamily(recordA)
        XCTAssertEqual(families.activeFamilyId, recordA.id)
        XCTAssertEqual(families.families.count, 1)

        let memberB = try SodiumKit.generateSignKeyPair()
        let deviceB = try SodiumKit.generateSignKeyPair()
        let metaB = EnrollmentMeta(
            displayName: "Two", deviceLabel: "Phone",
            memberPubkey: memberB.publicKey.twHex,
            devicePubkey: deviceB.publicKey.twHex, phase: .enrolled)
        let recordB = FamilyRecord(
            nodeURLString: "https://node-b.test/api", meta: metaB,
            memberSeed: memberB.seed, deviceSeed: deviceB.seed)
        _ = try families.addFamily(recordB, makeActive: false)
        XCTAssertEqual(families.activeFamilyId, recordA.id)

        try families.setActive(id: recordB.id)
        XCTAssertEqual(families.activeFamilyId, recordB.id)
        XCTAssertEqual(families.activeRecord?.nodeURLString, "https://node-b.test/api")

        try families.removeFamily(id: recordB.id)
        XCTAssertEqual(families.families.count, 1)
        XCTAssertEqual(families.activeFamilyId, recordA.id)
        XCTAssertNil(families.record(id: recordB.id))

        try families.removeFamily(id: recordA.id)
        XCTAssertTrue(families.families.isEmpty)
        XCTAssertNil(families.activeFamilyId)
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
    func testFirstFamilyJoinCodeIsRefusedAtTheGate() async throws {
        let families = FamilyStore.inMemory(
            legacyStore: InMemoryEnrollmentStore())
        let client = multiBoxClient()
        let manager = EnrollmentManager(
            store: InMemoryEnrollmentStore(), client: client,
            now: { 1_700_000_000 })
        let model = makeModel(familyStore: families, manager: manager, client: client)
        await model.bootstrap()
        XCTAssertEqual(model.shellRoute, .startGate)

        let joinText = "tinyweb://v1/join?node=https%3A%2F%2Fnode-b.test%2Fapi&code=abc123"
        model.handleScannedEntryCode(joinText)
        await model.submitScannedEntry()

        XCTAssertNil(model.entryRoute)
        XCTAssertNotNil(model.scanMessage)
        XCTAssertTrue(model.families.isEmpty)
        XCTAssertEqual(model.shellRoute, .startGate)
        model.cancelPolling()
    }

    // MARK: FamilyRecord kind

    func testFamilyRecordDecodesLegacyJSONWithoutKind() throws {
        let member = try SodiumKit.generateSignKeyPair()
        let device = try SodiumKit.generateSignKeyPair()
        let meta = EnrollmentMeta(
            displayName: "Legacy Name", deviceLabel: "Phone",
            memberPubkey: member.publicKey.twHex,
            devicePubkey: device.publicKey.twHex, phase: .enrolled)
        let original = FamilyRecord(
            nodeURLString: "https://node-a.test/api", meta: meta,
            memberSeed: member.seed, deviceSeed: device.seed, kind: .home)
        let data = try JSONEncoder().encode(original)
        let object = try JSONSerialization.jsonObject(with: data)
        var fields = try XCTUnwrap(object as? [String: Any])
        XCTAssertNotNil(fields["kind"])
        fields.removeValue(forKey: "kind")
        let legacyData = try JSONSerialization.data(withJSONObject: fields)
        let decoded = try JSONDecoder().decode(FamilyRecord.self, from: legacyData)
        XCTAssertEqual(decoded, original)
        XCTAssertEqual(decoded.kind, .home)
    }

    func testFamilyRecordKindRoundTrips() throws {
        let member = try SodiumKit.generateSignKeyPair()
        let device = try SodiumKit.generateSignKeyPair()
        for kind: FamilyKind in [.hosted, .clan] {
            let meta = EnrollmentMeta(
                displayName: "Kind Name", deviceLabel: "Phone",
                memberPubkey: member.publicKey.twHex,
                devicePubkey: device.publicKey.twHex, phase: .enrolled)
            let original = FamilyRecord(
                nodeURLString: "https://node-a.test/api", meta: meta,
                memberSeed: member.seed, deviceSeed: device.seed, kind: kind)
            let data = try JSONEncoder().encode(original)
            let decoded = try JSONDecoder().decode(FamilyRecord.self, from: data)
            XCTAssertEqual(decoded, original)
            XCTAssertEqual(decoded.kind, kind)
        }
    }

    func testAddingSecondFamilyLeavesFirstRecordByteIdentical() throws {
        let families = FamilyStore.inMemory(legacyStore: nil)
        let memberA = try SodiumKit.generateSignKeyPair()
        let deviceA = try SodiumKit.generateSignKeyPair()
        let metaA = EnrollmentMeta(
            displayName: "Ay Name", deviceLabel: "Phone",
            memberPubkey: memberA.publicKey.twHex,
            devicePubkey: deviceA.publicKey.twHex, phase: .enrolled)
        let recordA = FamilyRecord(
            nodeURLString: "https://node-a.test/api", meta: metaA,
            memberSeed: memberA.seed, deviceSeed: deviceA.seed)
        _ = try families.addFamily(recordA)
        // Byte identity is the assertion -- record A must be
        // completely untouched by adding record B -- so encode
        // deterministically: JSONEncoder's default key order
        // varies between encodes of the same value, which made
        // this comparison fail on key order alone.
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let snapshot = try encoder.encode(families.record(id: recordA.id))

        let memberB = try SodiumKit.generateSignKeyPair()
        let deviceB = try SodiumKit.generateSignKeyPair()
        let metaB = EnrollmentMeta(
            displayName: "Bee Name", deviceLabel: "Phone",
            memberPubkey: memberB.publicKey.twHex,
            devicePubkey: deviceB.publicKey.twHex, phase: .enrolled)
        let recordB = FamilyRecord(
            nodeURLString: "https://node-b.test/api", meta: metaB,
            memberSeed: memberB.seed, deviceSeed: deviceB.seed)
        _ = try families.addFamily(recordB, makeActive: false)

        let reEncoded = try encoder.encode(families.record(id: recordA.id))
        XCTAssertEqual(reEncoded, snapshot)
        let storedA = try XCTUnwrap(families.record(id: recordA.id))
        XCTAssertEqual(storedA.meta, metaA)
        XCTAssertEqual(storedA.memberSeed, memberA.seed)
        XCTAssertEqual(storedA.deviceSeed, deviceA.seed)
        XCTAssertEqual(families.activeFamilyId, recordA.id)
    }
}

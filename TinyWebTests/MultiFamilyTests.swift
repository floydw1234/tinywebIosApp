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
        TlsPinRejectionLog.shared.reset()
    }

    override func tearDown() {
        TlsPinRejectionLog.shared.reset()
        super.tearDown()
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

    /// One stub node behaviour for every box: founder echoes
    /// the posted keys, begin goes pending, status follows
    /// `statusByHost`, and each box lists only its own person.
    private func multiBoxClient(
        statusByHost: [String: String] = [:],
        founderStatusByHost: [String: Int] = [:],
        neighborhoodsByHost: [String: String] = [:],
        onSetupFounder: ((String, String) -> Void)? = nil
    ) -> TinyWebClient {
        stubClient { request in
            let path = request.url?.path ?? ""
            let host = request.url?.host ?? ""
            if path.hasSuffix("/setup/founder") {
                if let forced = founderStatusByHost[host], forced != 200 {
                    return (forced, Data(#"{"error":"household already has a member"}"#.utf8))
                }
                guard let body = request.httpBody,
                      let object = try? JSONSerialization.jsonObject(with: body),
                      let fields = object as? [String: Any],
                      let member = fields["member_pubkey"] as? String,
                      let device = fields["device_pubkey"] as? String else {
                    return (400, Data(#"{"error":"bad founder body"}"#.utf8))
                }
                onSetupFounder?(member, device)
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
            if path.hasSuffix("/family/neighborhoods") {
                return (200, Data("{\"neighborhoods\":[\(neighborhoodsByHost[host] ?? "")]}".utf8))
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
        let phone = PhoneModel(first: makeModel(familyStore: families, manager: manager, client: client))
        await phone.model.bootstrap()
        XCTAssertEqual(phone.model.shellRoute, .house)

        let joinText = "tinyweb://v1/join?node=https%3A%2F%2Fnode-b.test%2Fapi&code=abc123"
        phone.model.joining.handleSettingsScannedCode(joinText)

        XCTAssertNil(phone.model.joining.entryRoute)
        XCTAssertNotNil(phone.model.joining.settingsScanMessage)
        await phone.model.joining.submitScannedEntry()
        XCTAssertEqual(phone.model.families.count, 1)
        XCTAssertEqual(phone.model.activeFamilyId, firstRecord.id)
        XCTAssertTrue(phone.model.isEnrolled)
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
        let phone = PhoneModel(first: makeModel(familyStore: families, manager: managerA, client: client))
        await phone.model.bootstrap()

        XCTAssertEqual(phone.model.activeFamilyId, recordA.id)
        XCTAssertEqual(
            phone.model.signedClient?.configuration.baseURL,
            URL(string: "https://node-a.test/api")!)
        XCTAssertEqual(phone.model.signedClient?.identity?.memberPubkeyHex, metaA.memberPubkey)
        let usersOnA = phone.model.users.map(\.username)
        XCTAssertEqual(usersOnA, ["Ay Person"])

        await phone.model.switchFamily(id: recordB.id)

        XCTAssertEqual(phone.model.activeFamilyId, recordB.id)
        XCTAssertEqual(
            phone.model.configuration.baseURL, URL(string: "https://node-b.test/api")!)
        XCTAssertEqual(
            phone.model.signedClient?.configuration.baseURL,
            URL(string: "https://node-b.test/api")!)
        XCTAssertEqual(phone.model.signedClient?.identity?.memberPubkeyHex, metaB.memberPubkey)
        // The guarded accessor agrees: post-switch signed calls
        // carry family B's keys, never family A's.
        XCTAssertEqual(try phone.model.activeIdentity().memberPubkeyHex, metaB.memberPubkey)
        XCTAssertEqual(try phone.model.activeIdentity().devicePubkeyHex, metaB.devicePubkey)
        XCTAssertEqual(phone.model.meta?.displayName, "Bee Name")
        let usersOnB = phone.model.users.map(\.username)
        XCTAssertEqual(usersOnB, ["Bee Person"])

        await phone.model.switchFamily(id: recordA.id)

        XCTAssertEqual(phone.model.activeFamilyId, recordA.id)
        XCTAssertEqual(
            phone.model.signedClient?.configuration.baseURL,
            URL(string: "https://node-a.test/api")!)
        XCTAssertEqual(phone.model.signedClient?.identity?.memberPubkeyHex, metaA.memberPubkey)
        XCTAssertEqual(try phone.model.activeIdentity().memberPubkeyHex, metaA.memberPubkey)
        let usersBackOnA = phone.model.users.map(\.username)
        XCTAssertEqual(usersBackOnA, ["Ay Person"])
    }

    // MARK: Manager rebind (BRIEF-manager-rebind)

    /// The Dec 15 founding failure, at the model layer: founding
    /// completes in-session (no relaunch) and the manager must
    /// end up bound to the family founding just made active —
    /// scoped to its record, signing with its keys — not left on
    /// the pre-founding store.
    @MainActor
    func testFounderSetupCompletionRebindsManagerToNewFamily() async throws {
        let families = FamilyStore.inMemory(
            legacyStore: InMemoryEnrollmentStore())
        let client = multiBoxClient()
        let manager = EnrollmentManager(
            store: InMemoryEnrollmentStore(), client: client,
            now: { 1_700_000_000 })
        let model = makeModel(familyStore: families, manager: manager, client: client)
        await model.bootstrap()
        XCTAssertTrue(model.families.isEmpty)

        model.joining.displayNameDraft = "Founder"
        await model.joining.submitFounderSetup()

        let record = try XCTUnwrap(model.activeFamily)
        XCTAssertEqual(model.activeFamilyId, record.id)
        XCTAssertTrue(model.isEnrolled)
        // The stored manager is now scoped to the new record…
        XCTAssertEqual(
            (model.enrollmentManager.store as? FamilyRecordStore)?.familyId,
            record.id)
        // …and the identity it signs with is the NEW family's
        // member key, with no relaunch.
        let identity = try model.currentEnrollmentManager().identity()
        XCTAssertEqual(identity.member.publicKey.twHex, record.meta.memberPubkey)
        XCTAssertEqual(identity.device.publicKey.twHex, record.meta.devicePubkey)
        let storedIdentity = try model.enrollmentManager.identity()
        XCTAssertEqual(storedIdentity.member.publicKey, identity.member.publicKey)
        XCTAssertEqual(
            model.signedClient?.identity?.memberPubkeyHex, record.meta.memberPubkey)
    }

    /// Switching (and an active-family change the model was not
    /// told about, the founding-completion class) must never
    /// leave identity access on the previous family: the guarded
    /// accessor rebinds the stored manager and the group
    /// sessions follow it to the new family's state file.
    /// Forgetting the last family then fails closed.
    @MainActor
    func testGuardRebindsAfterSwitchAndForgetWithoutRelaunch() async throws {
        let families = FamilyStore.inMemory(legacyStore: nil)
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
        let stateURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("tw-rebind-\(UUID().uuidString).json")
        let sessions = GroupSessionManager(
            identityProvider: { try managerA.identity() },
            stateFileURL: stateURL)
        let phone = PhoneModel(first: AppModel(
            enrollmentManager: managerA, groupSessions: sessions,
            configuration: client.configuration, familyStore: families))
        await phone.model.bootstrap()
        var identity = try phone.model.enrollmentManager.identity()
        XCTAssertEqual(identity.member.publicKey, memberA.publicKey)

        // Each family has its own model, with its own manager, keys
        // and key file; switching only changes which is on screen.
        let modelA = phone.model
        await phone.switchFamily(id: recordB.id)
        let modelB = phone.model
        XCTAssertFalse(modelB === modelA)
        identity = try modelB.enrollmentManager.identity()
        XCTAssertEqual(identity.member.publicKey, memberB.publicKey)
        XCTAssertEqual(identity.device.publicKey, deviceB.publicKey)
        func keyFile(_ record: FamilyRecord) -> URL {
            stateURL.deletingLastPathComponent().appendingPathComponent(
                "\(stateURL.deletingPathExtension().lastPathComponent)-\(record.id).json")
        }
        XCTAssertEqual(modelA.groupSessions.stateFileURL, keyFile(recordA))
        XCTAssertEqual(modelB.groupSessions.stateFileURL, keyFile(recordB))
        XCTAssertEqual(try modelA.activeIdentity().memberPubkeyHex, metaA.memberPubkey)

        // Back again: the same model, not a rebuilt one.
        await phone.switchFamily(id: recordA.id)
        XCTAssertTrue(phone.model === modelA)

        // Relaunch with B on screen: B still opens B's file.
        _ = modelA.groupSessions.noteGroupMembers(groupIdHex: "aa", membersHex: ["x"])
        try families.setActive(id: recordB.id)
        let relaunchedManager = EnrollmentManager(
            store: families.store(for: recordB.id), client: client,
            now: { 1_700_000_000 })
        let relaunched = AppModel(
            enrollmentManager: relaunchedManager,
            groupSessions: GroupSessionManager(
                identityProvider: { try relaunchedManager.identity() },
                stateFileURL: stateURL),
            configuration: client.configuration, familyStore: families)
        XCTAssertEqual(relaunched.groupSessions.stateFileURL, keyFile(recordB))
        try families.setActive(id: recordA.id)

        // Forgetting B leaves A's key file; forgetting the last
        // family leaves no keys to sign with.
        await phone.forgetFamily(id: recordB.id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: keyFile(recordA).path))
        XCTAssertTrue(phone.model === modelA)
        XCTAssertNil(modelB.signedClient)
        await phone.forgetFamily(id: recordA.id)
        XCTAssertNil(phone.model.signedClient)
        XCTAssertNil(phone.model.familyId)
        XCTAssertThrowsError(try phone.model.currentEnrollmentManager().identity())
    }

    // MARK: Stale-manager rebind (guarded accessor)

    /// The regression: a model whose stored manager is still
    /// scoped to family A while the active record is family B
    /// (a founding/switching/forgetting completion that never
    /// rebound — the state that made signed calls 403 in-session).
    /// With no bootstrap and no switch call, the guarded accessor
    /// must rebind keyed to the active record: identity and the
    /// signed client carry B's keys at B's box.
    @MainActor
    func testStaleManagerGuardRebindsToActiveFamilyWithoutSwitch() throws {
        let families = FamilyStore.inMemory(legacyStore: nil)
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
        try families.setActive(id: recordB.id)

        let client = multiBoxClient()
        // Deliberately stale: manager scoped to A, active is B.
        let managerA = EnrollmentManager(
            store: families.store(for: recordA.id), client: client,
            now: { 1_700_000_000 })
        let model = makeModel(familyStore: families, manager: managerA, client: client)

        let identity = try model.activeIdentity()
        XCTAssertEqual(identity.memberPubkeyHex, metaB.memberPubkey)
        XCTAssertEqual(identity.devicePubkeyHex, metaB.devicePubkey)
        XCTAssertEqual(
            (model.enrollmentManager.store as? FamilyRecordStore)?.familyId,
            recordB.id)

        let signed = try model.activeSignedClient()
        XCTAssertEqual(signed.identity?.memberPubkeyHex, metaB.memberPubkey)
        XCTAssertEqual(signed.identity?.devicePubkeyHex, metaB.devicePubkey)
        XCTAssertEqual(
            signed.configuration.baseURL, URL(string: "https://node-b.test/api")!)
    }

    /// Founding completion in-session: gate setup creates record
    /// #1 and the accessor rebinds the manager to that record's
    /// scoped store, so identity + signed client carry the
    /// founder keys with no relaunch — and the legacy store is
    /// not left as a second writer for the family's keys.
    @MainActor
    func testFoundingCompletionRebindsToNewRecord() async throws {
        let families = FamilyStore.inMemory(legacyStore: nil)
        let client = multiBoxClient()
        let manager = EnrollmentManager(
            store: InMemoryEnrollmentStore(), client: client,
            now: { 1_700_000_000 })
        let model = makeModel(familyStore: families, manager: manager, client: client)
        XCTAssertTrue(model.families.isEmpty)

        model.joining.displayNameDraft = "Founder"
        await model.joining.submitFounderSetup()

        XCTAssertEqual(model.families.count, 1)
        let record = try XCTUnwrap(model.activeFamily)
        XCTAssertEqual(model.activeFamilyId, record.id)
        let identity = try model.activeIdentity()
        XCTAssertEqual(identity.memberPubkeyHex, record.meta.memberPubkey)
        XCTAssertEqual(identity.devicePubkeyHex, record.meta.devicePubkey)
        XCTAssertEqual(
            model.signedClient?.identity?.memberPubkeyHex, record.meta.memberPubkey)
        XCTAssertEqual(
            (model.enrollmentManager.store as? FamilyRecordStore)?.familyId,
            record.id)
        let signed = try model.activeSignedClient()
        XCTAssertEqual(signed.identity?.memberPubkeyHex, record.meta.memberPubkey)
    }

    /// Forgetting in-session: with another family remaining, the
    /// accessor identity becomes that family's; with none left,
    /// active identity fails closed instead of returning the
    /// forgotten family's keys.
    @MainActor
    func testForgetRebindsToRemainingFamilyAndThrowsWithNoneLeft() async throws {
        let families = FamilyStore.inMemory(legacyStore: nil)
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
        let phone = PhoneModel(first: makeModel(familyStore: families, manager: managerA, client: client))
        await phone.model.bootstrap()
        XCTAssertEqual(try phone.model.activeIdentity().memberPubkeyHex, metaA.memberPubkey)

        phone.model.resetEnrollment()

        XCTAssertEqual(phone.model.activeFamilyId, recordB.id)
        XCTAssertEqual(try phone.model.activeIdentity().memberPubkeyHex, metaB.memberPubkey)
        XCTAssertEqual(try phone.model.activeIdentity().devicePubkeyHex, metaB.devicePubkey)
        XCTAssertEqual(
            (phone.model.enrollmentManager.store as? FamilyRecordStore)?.familyId,
            recordB.id)

        phone.model.resetEnrollment()

        XCTAssertTrue(phone.model.families.isEmpty)
        XCTAssertNil(phone.model.activeFamilyId)
        XCTAssertThrowsError(try phone.model.activeIdentity()) { error in
            XCTAssertEqual(error as? EnrollmentError, .keysNotLoaded)
        }
    }

    // MARK: Cold relaunch + switch pin preservation (spec 4)

    @MainActor
    func testColdRelaunchAndSwitchPreservePerFamilyPins() async throws {
        let presentedPin = String(repeating: "bb", count: 32)
        let families = FamilyStore.inMemory(legacyStore: nil)
        let memberA = try SodiumKit.generateSignKeyPair()
        let deviceA = try SodiumKit.generateSignKeyPair()
        let memberB = try SodiumKit.generateSignKeyPair()
        let deviceB = try SodiumKit.generateSignKeyPair()
        // Record from scenario (2): founding under total learn
        // failure -> pin nil. Record from (3): presented pin.
        let metaA = EnrollmentMeta(
            displayName: "Ay Name", deviceLabel: "iPhone",
            memberPubkey: memberA.publicKey.twHex,
            devicePubkey: deviceA.publicKey.twHex, phase: .enrolled,
            enrolledAt: 1_700_000_000, tlsCertSha256: nil)
        let metaB = EnrollmentMeta(
            displayName: "Bee Name", deviceLabel: "iPhone",
            memberPubkey: memberB.publicKey.twHex,
            devicePubkey: deviceB.publicKey.twHex, phase: .enrolled,
            enrolledAt: 1_700_000_000, tlsCertSha256: presentedPin)
        let recordA = FamilyRecord(
            nodeURLString: "https://node-a.test/api", meta: metaA,
            memberSeed: memberA.seed, deviceSeed: deviceA.seed)
        let recordB = FamilyRecord(
            nodeURLString: "https://node-b.test/api", meta: metaB,
            memberSeed: memberB.seed, deviceSeed: deviceB.seed)
        _ = try families.addFamily(recordA)
        _ = try families.addFamily(recordB, makeActive: false)

        // Cold relaunch: fresh managers over store(for:).
        let client = multiBoxClient()
        for (record, expectedPin) in [(recordA, nil as String?), (recordB, presentedPin as String?)] {
            let fresh = EnrollmentManager(
                store: families.store(for: record.id), client: client,
                now: { 1_700_000_000 })
            let signed = try fresh.signedClient(configuration:
                TinyWebClientConfiguration(baseURL: record.nodeURL, apiKey: "unit-test-key"))
            XCTAssertEqual(signed.configuration.tlsCertSha256, expectedPin,
                           "fresh manager pin for \(record.nodeURLString)")
            XCTAssertEqual(signed.configuration.baseURL, record.nodeURL)
        }

        // Switch away and back through the AppModel harness.
        let managerA = EnrollmentManager(
            store: families.store(for: recordA.id), client: client,
            now: { 1_700_000_000 })
        let phone = PhoneModel(first: makeModel(familyStore: families, manager: managerA, client: client))
        await phone.model.bootstrap()
        XCTAssertEqual(phone.model.activeFamilyId, recordA.id)
        XCTAssertNil(phone.model.signedClient?.configuration.tlsCertSha256)

        await phone.model.switchFamily(id: recordB.id)
        XCTAssertEqual(phone.model.activeFamilyId, recordB.id)
        XCTAssertEqual(phone.model.signedClient?.configuration.tlsCertSha256, presentedPin)

        await phone.model.switchFamily(id: recordA.id)
        XCTAssertEqual(phone.model.activeFamilyId, recordA.id)
        XCTAssertNil(phone.model.signedClient?.configuration.tlsCertSha256)

        // Records unchanged, pins never crossed.
        XCTAssertNil(families.record(id: recordA.id)?.meta.tlsCertSha256)
        XCTAssertEqual(families.record(id: recordB.id)?.meta.tlsCertSha256, presentedPin)
    }

    // MARK: Heal on refresh (Change 3, AppModel)

    @MainActor
    func testRefreshFamilyConfigHealsWrongPinAndRetriesOnce() async throws {
        let wrongPin = String(repeating: "aa", count: 32)
        let presentedPin = String(repeating: "bb", count: 32)
        final class AttemptBox: @unchecked Sendable { var configAttempts = 0 }
        let box = AttemptBox()
        let baseClient = TinyWebClient(
            configuration: TinyWebClientConfiguration(
                baseURL: URL(string: "https://node-a.test/api")!, apiKey: "unit-test-key"),
            transport: { request in
                let path = request.url?.path ?? ""
                func reply(_ status: Int, _ body: Data) -> (Data, URLResponse) {
                    (body, HTTPURLResponse(url: request.url!, statusCode: status,
                        httpVersion: "HTTP/1.1",
                        headerFields: ["Content-Type": "application/json"])!)
                }
                if path.hasSuffix("/household/config") {
                    box.configAttempts += 1
                    if box.configAttempts == 1 { throw URLError(.cancelled) }
                    return reply(200, Data(#"{"enabled_apps":["chat"]}"#.utf8))
                }
                if path.hasSuffix("/users") {
                    return reply(200, Data(#"{"users":[]}"#.utf8))
                }
                if path.hasSuffix("/messages/conversations") { return reply(200, Data()) }
                if path.hasSuffix("/groups") { return reply(200, Data(#"{"groups":[]}"#.utf8)) }
                if path.hasSuffix("/events") { return reply(200, Data(#"{"events":[]}"#.utf8)) }
                return reply(404, Data(#"{"error":"unexpected"}"#.utf8))
            },
            now: { Date(timeIntervalSince1970: 1_700_000_000) })

        let families = FamilyStore.inMemory(legacyStore: nil)
        let member = try SodiumKit.generateSignKeyPair()
        let device = try SodiumKit.generateSignKeyPair()
        let meta = EnrollmentMeta(
            displayName: "Ay Name", deviceLabel: "iPhone",
            memberPubkey: member.publicKey.twHex,
            devicePubkey: device.publicKey.twHex, phase: .enrolled,
            enrolledAt: 1_700_000_000, tlsCertSha256: wrongPin)
        let record = FamilyRecord(
            nodeURLString: "https://node-a.test/api", meta: meta,
            memberSeed: member.seed, deviceSeed: device.seed)
        _ = try families.addFamily(record)

        let manager = EnrollmentManager(
            store: families.store(for: record.id), client: baseClient,
            now: { 1_700_000_000 })
        manager.presentedFingerprintProbeForTesting = { _ in presentedPin }
        TlsPinRejectionLog.shared.record(
            expected: wrongPin, actual: presentedPin,
            baseURL: URL(string: "https://node-a.test/api")!)

        let model = makeModel(familyStore: families, manager: manager, client: baseClient)
        await model.bootstrap()

        XCTAssertEqual(box.configAttempts, 2, "one original attempt + one retry")
        XCTAssertEqual(model.familyConfig.enabledApps, ["chat"])
        XCTAssertNil(model.configWarning)
        XCTAssertEqual(families.record(id: record.id)?.meta.tlsCertSha256, presentedPin)
        XCTAssertEqual(model.signedClient?.configuration.tlsCertSha256, presentedPin)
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

    // MARK: Forget this family (hosted trust brief)

    func testForgetFamilyRemovesRecordKeysAndPin() throws {
        let families = FamilyStore.inMemory(legacyStore: nil)
        let pin = String(repeating: "aa", count: 32)
        let member = try SodiumKit.generateSignKeyPair()
        let device = try SodiumKit.generateSignKeyPair()
        let meta = EnrollmentMeta(
            displayName: "One", deviceLabel: "Phone",
            memberPubkey: member.publicKey.twHex,
            devicePubkey: device.publicKey.twHex, phase: .enrolled,
            tlsCertSha256: pin)
        let record = FamilyRecord(
            nodeURLString: "https://home.tinyweb.win/api", meta: meta,
            memberSeed: member.seed, deviceSeed: device.seed)
        _ = try families.addFamily(record)
        XCTAssertEqual(families.record(id: record.id)?.meta.tlsCertSha256, pin)
        XCTAssertNotNil(families.record(id: record.id)?.memberSeed)

        try families.removeFamily(id: record.id)

        // Record, keys and pin all go with the family.
        XCTAssertNil(families.record(id: record.id))
        XCTAssertTrue(families.families.isEmpty)
        XCTAssertNil(families.activeFamilyId)
        XCTAssertNil(try families.store(for: record.id).loadMeta()?.tlsCertSha256)
        XCTAssertNil(try families.store(for: record.id).loadMemberSeed())
        XCTAssertNil(try families.store(for: record.id).loadDeviceSeed())
    }

    @MainActor
    func testForgetFamilyThroughModelRemovesOnlyThatFamily() async throws {
        let families = FamilyStore.inMemory(legacyStore: nil)
        let pinA = String(repeating: "aa", count: 32)
        let memberA = try SodiumKit.generateSignKeyPair()
        let deviceA = try SodiumKit.generateSignKeyPair()
        let metaA = EnrollmentMeta(
            displayName: "Ay Name", deviceLabel: "iPhone",
            memberPubkey: memberA.publicKey.twHex,
            devicePubkey: deviceA.publicKey.twHex, phase: .enrolled,
            tlsCertSha256: pinA)
        let recordA = FamilyRecord(
            nodeURLString: "https://node-a.test/api", meta: metaA,
            memberSeed: memberA.seed, deviceSeed: deviceA.seed)
        let memberB = try SodiumKit.generateSignKeyPair()
        let deviceB = try SodiumKit.generateSignKeyPair()
        let metaB = EnrollmentMeta(
            displayName: "Bee Name", deviceLabel: "iPhone",
            memberPubkey: memberB.publicKey.twHex,
            devicePubkey: deviceB.publicKey.twHex, phase: .enrolled)
        let recordB = FamilyRecord(
            nodeURLString: "https://node-b.test/api", meta: metaB,
            memberSeed: memberB.seed, deviceSeed: deviceB.seed)
        _ = try families.addFamily(recordA)
        _ = try families.addFamily(recordB, makeActive: false)
        let client = multiBoxClient()
        let manager = EnrollmentManager(
            store: families.store(for: recordA.id), client: client,
            now: { 1_700_000_000 })
        let phone = PhoneModel(first: makeModel(familyStore: families, manager: manager, client: client))
        await phone.model.bootstrap()
        XCTAssertEqual(phone.model.families.count, 2)

        // Forgetting the non-active family leaves the active one untouched.
        await phone.model.forgetFamily(id: recordB.id)
        XCTAssertNil(phone.model.familyStore.record(id: recordB.id))
        XCTAssertEqual(phone.model.activeFamilyId, recordA.id)
        XCTAssertEqual(phone.model.familyStore.record(id: recordA.id)?.meta.tlsCertSha256, pinA)

        // Forgetting the active (last) family clears it and returns to the gate.
        await phone.model.forgetFamily(id: recordA.id)
        XCTAssertNil(phone.model.familyStore.record(id: recordA.id))
        XCTAssertTrue(phone.model.families.isEmpty)
        XCTAssertNil(phone.model.activeFamilyId)
        XCTAssertNil(phone.model.signedClient)
        XCTAssertEqual(phone.model.shellRoute, .startGate)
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
        let phone = PhoneModel(first: makeModel(familyStore: families, manager: manager, client: client))
        await phone.model.bootstrap()
        XCTAssertTrue(phone.model.families.isEmpty)
        XCTAssertEqual(phone.model.shellRoute, .startGate)
        XCTAssertTrue(phone.model.showsEnrollmentGate)

        // First family by the gate's own scan flow: setup.
        phone.model.joining.displayNameDraft = "Founder"
        let setupText = EntryCode.setupString(nodeBase: "https://node-a.test/api")
        phone.model.joining.handleScannedEntryCode(setupText)
        await phone.model.joining.submitScannedEntry()

        XCTAssertEqual(phone.model.families.count, 1)
        XCTAssertTrue(phone.model.isEnrolled)
        XCTAssertEqual(phone.model.shellRoute, .house)
        XCTAssertFalse(phone.model.showsEnrollmentGate)
    }

    @MainActor
    func testFirstFamilyJoinCodeIsRefusedAtTheGate() async throws {
        let families = FamilyStore.inMemory(
            legacyStore: InMemoryEnrollmentStore())
        let client = multiBoxClient()
        let manager = EnrollmentManager(
            store: InMemoryEnrollmentStore(), client: client,
            now: { 1_700_000_000 })
        let phone = PhoneModel(first: makeModel(familyStore: families, manager: manager, client: client))
        await phone.model.bootstrap()
        XCTAssertEqual(phone.model.shellRoute, .startGate)

        let joinText = "tinyweb://v1/join?node=https%3A%2F%2Fnode-b.test%2Fapi&code=abc123"
        phone.model.joining.handleScannedEntryCode(joinText)
        await phone.model.joining.submitScannedEntry()

        XCTAssertNil(phone.model.joining.entryRoute)
        XCTAssertNotNil(phone.model.joining.scanMessage)
        XCTAssertTrue(phone.model.families.isEmpty)
        XCTAssertEqual(phone.model.shellRoute, .startGate)
        phone.model.joining.cancelPolling()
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

    // MARK: Scanned setup registers through the saved record (identfix)

    /// The Dec 16 add-family seam: with a family already on the
    /// phone, scanning a box setup code must register the NEW
    /// family's keys and switch to them. The member key the box
    /// registered (captured from the setup POST) is the key the
    /// record holds and every client built for the new family
    /// presents, with no relaunch — one identity source, the
    /// record the box registered. The old record is
    /// byte-identical afterwards.
    @MainActor
    func testScannedSetupSecondFamilyPresentsRegisteredKeys() async throws {
        let families = FamilyStore.inMemory(legacyStore: nil)
        let memberA = try SodiumKit.generateSignKeyPair()
        let deviceA = try SodiumKit.generateSignKeyPair()
        let metaA = EnrollmentMeta(
            displayName: "Ay Name", deviceLabel: "iPhone",
            memberPubkey: memberA.publicKey.twHex,
            devicePubkey: deviceA.publicKey.twHex, phase: .enrolled)
        let recordA = FamilyRecord(
            nodeURLString: "https://node-a.test/api", meta: metaA,
            memberSeed: memberA.seed, deviceSeed: deviceA.seed)
        _ = try families.addFamily(recordA)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let snapshotA = try encoder.encode(families.record(id: recordA.id))

        var posted: (member: String, device: String)?
        let client = multiBoxClient(onSetupFounder: { member, device in
            posted = (member, device)
        })
        let managerA = EnrollmentManager(
            store: families.store(for: recordA.id), client: client,
            now: { 1_700_000_000 })
        let phone = PhoneModel(first: makeModel(familyStore: families, manager: managerA, client: client))
        await phone.model.bootstrap()
        XCTAssertEqual(phone.model.activeFamilyId, recordA.id)

        phone.model.joining.displayNameDraft = "Bee Founder"
        phone.model.joining.handleScannedEntryCode(
            EntryCode.setupString(nodeBase: "https://node-b.test/api"))
        await phone.model.joining.submitScannedEntry()

        let captured = try XCTUnwrap(posted, "setup POST must reach box B")
        XCTAssertEqual(phone.model.families.count, 2)
        let recordB = try XCTUnwrap(phone.model.activeFamily)
        XCTAssertEqual(phone.model.activeFamilyId, recordB.id)
        XCTAssertNotEqual(recordB.id, recordA.id)
        XCTAssertTrue(phone.model.isEnrolled)
        // The registered keys ARE the record's keys (no copy skew):
        // meta agrees with the POST, and the stored seeds derive it.
        XCTAssertEqual(recordB.meta.memberPubkey, captured.member)
        XCTAssertEqual(recordB.meta.devicePubkey, captured.device)
        let derivedMember = try SodiumKit.signKeyPair(
            seed: try XCTUnwrap(recordB.memberSeed)).publicKey.twHex
        XCTAssertEqual(derivedMember, captured.member)
        let derivedDevice = try SodiumKit.signKeyPair(
            seed: try XCTUnwrap(recordB.deviceSeed)).publicKey.twHex
        XCTAssertEqual(derivedDevice, captured.device)
        // ... and the keys every client presents for the new family.
        XCTAssertEqual(try phone.model.activeIdentity().memberPubkeyHex, captured.member)
        XCTAssertEqual(try phone.model.activeIdentity().devicePubkeyHex, captured.device)
        let signed = try phone.model.activeSignedClient()
        XCTAssertEqual(signed.identity?.memberPubkeyHex, captured.member)
        XCTAssertEqual(signed.identity?.devicePubkeyHex, captured.device)
        XCTAssertEqual(phone.model.signedClient?.identity?.memberPubkeyHex, captured.member)
        XCTAssertEqual(phone.model.signedClient?.identity?.devicePubkeyHex, captured.device)
        XCTAssertEqual(
            phone.model.signedClient?.configuration.baseURL,
            URL(string: "https://node-b.test/api")!)
        XCTAssertEqual(
            (phone.model.enrollmentManager.store as? FamilyRecordStore)?.familyId,
            recordB.id)
        // Box B's people loaded on the new family through that client.
        XCTAssertEqual(phone.model.users.map(\.username), ["Bee Person"])
        // The first family is still held, exactly as it was.
        XCTAssertEqual(try encoder.encode(families.record(id: recordA.id)), snapshotA)
        // The switch landed, so the scan route cleared.
        XCTAssertNil(phone.model.joining.entryRoute)
    }

    /// A refused setup (409: the box already has a household)
    /// stages nothing: no second record, the active family
    /// unchanged, and the scan route kept so the same scan can
    /// be retried.
    @MainActor
    func testScannedSetupRefusalStagesNoRecord() async throws {
        let families = FamilyStore.inMemory(legacyStore: nil)
        let memberA = try SodiumKit.generateSignKeyPair()
        let deviceA = try SodiumKit.generateSignKeyPair()
        let metaA = EnrollmentMeta(
            displayName: "Ay Name", deviceLabel: "iPhone",
            memberPubkey: memberA.publicKey.twHex,
            devicePubkey: deviceA.publicKey.twHex, phase: .enrolled)
        let recordA = FamilyRecord(
            nodeURLString: "https://node-a.test/api", meta: metaA,
            memberSeed: memberA.seed, deviceSeed: deviceA.seed)
        _ = try families.addFamily(recordA)

        let client = multiBoxClient(founderStatusByHost: ["node-b.test": 409])
        let managerA = EnrollmentManager(
            store: families.store(for: recordA.id), client: client,
            now: { 1_700_000_000 })
        let phone = PhoneModel(first: makeModel(familyStore: families, manager: managerA, client: client))
        await phone.model.bootstrap()

        phone.model.joining.displayNameDraft = "Bee Founder"
        phone.model.joining.handleScannedEntryCode(
            EntryCode.setupString(nodeBase: "https://node-b.test/api"))
        await phone.model.joining.submitScannedEntry()

        XCTAssertEqual(phone.model.families.count, 1)
        XCTAssertEqual(phone.model.activeFamilyId, recordA.id)
        XCTAssertTrue(phone.model.isEnrolled)
        XCTAssertEqual(phone.model.meta?.memberPubkey, metaA.memberPubkey)
        XCTAssertNotNil(phone.model.joining.entryRoute)
        XCTAssertNotNil(phone.model.errorMessage)
    }

    /// The clan-setup twin of the setup seam: founding through a
    /// neighborhood setup code registers on the primary box, and
    /// the registered keys are likewise the ones the record
    /// holds and the new family's clients present.
    @MainActor
    func testScannedClanSetupPresentsRegisteredKeys() async throws {
        let families = FamilyStore.inMemory(legacyStore: nil)
        let memberA = try SodiumKit.generateSignKeyPair()
        let deviceA = try SodiumKit.generateSignKeyPair()
        let metaA = EnrollmentMeta(
            displayName: "Ay Name", deviceLabel: "iPhone",
            memberPubkey: memberA.publicKey.twHex,
            devicePubkey: deviceA.publicKey.twHex, phase: .enrolled)
        let recordA = FamilyRecord(
            nodeURLString: "https://node-a.test/api", meta: metaA,
            memberSeed: memberA.seed, deviceSeed: deviceA.seed)
        _ = try families.addFamily(recordA)

        var posted: (member: String, device: String)?
        let client = multiBoxClient(neighborhoodsByHost: [
            "node-b.test": #"{"dataset":"hood","name":"The Hood","status":"active"}"#,
        ], onSetupFounder: { member, device in
            posted = (member, device)
        })
        let managerA = EnrollmentManager(
            store: families.store(for: recordA.id), client: client,
            now: { 1_700_000_000 })
        let phone = PhoneModel(first: makeModel(familyStore: families, manager: managerA, client: client))
        await phone.model.bootstrap()

        phone.model.joining.displayNameDraft = "Hood Founder"
        phone.model.joining.handleScannedEntryCode(
            EntryCode.clanSetupString(nodeBase: "https://node-b.test/api/d/hood"))
        await phone.model.joining.submitScannedEntry()

        let captured = try XCTUnwrap(posted, "setup POST must reach the primary box")
        let record = try XCTUnwrap(phone.model.activeFamily)
        XCTAssertEqual(record.meta.memberPubkey, captured.member)
        XCTAssertEqual(record.meta.devicePubkey, captured.device)
        XCTAssertEqual(try phone.model.activeIdentity().memberPubkeyHex, captured.member)
        XCTAssertEqual(
            phone.model.signedClient?.identity?.memberPubkeyHex, captured.member)
        XCTAssertEqual(record.nodeURLString, "https://node-b.test/api")
        XCTAssertEqual(record.kind, .home)
        XCTAssertEqual(
            record.neighborhoodMemberships.first?.hoodBaseURLString,
            "https://node-b.test/api/d/hood")
        XCTAssertTrue(phone.model.hasNeighborhoodMembership)
        XCTAssertNil(phone.model.joining.entryRoute)
    }

    /// The record-mirror gate: only the manager scoped to the
    /// active record may mirror into it. A legacy manager (or one
    /// scoped to another family) leaves the active record
    /// byte-identical instead of overwriting its registered
    /// identity. Unreachable via public flows today — every
    /// completion path rebinds first — and pinned here so it
    /// stays that way.
    @MainActor
    func testSyncRefusesForeignManagerButMirrorsOwnScopedManager() throws {
        let legacyStore = InMemoryEnrollmentStore()
        _ = try seedLegacyEnrollment(store: legacyStore, displayName: "Legacy William")
        let families = FamilyStore.inMemory(legacyStore: legacyStore)
        let memberB = try SodiumKit.generateSignKeyPair()
        let deviceB = try SodiumKit.generateSignKeyPair()
        let metaB = EnrollmentMeta(
            displayName: "Bee Name", deviceLabel: "iPhone",
            memberPubkey: memberB.publicKey.twHex,
            devicePubkey: deviceB.publicKey.twHex, phase: .enrolled)
        let recordB = FamilyRecord(
            nodeURLString: "https://node-b.test/api", meta: metaB,
            memberSeed: memberB.seed, deviceSeed: deviceB.seed)
        _ = try families.addFamily(recordB)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let snapshotB = try encoder.encode(families.record(id: recordB.id))

        let client = multiBoxClient()
        // Stored manager on the legacy store with an active
        // record present: the hole's precondition. No bootstrap
        // (bootstrap would rebind and close it).
        let legacyManager = EnrollmentManager(
            store: legacyStore, client: client, now: { 1_700_000_000 })
        let model = makeModel(familyStore: families, manager: legacyManager, client: client)

        model.syncActiveRecordFromManager()

        XCTAssertEqual(try encoder.encode(families.record(id: recordB.id)), snapshotB)

        // The pre-existing other-family refusal is preserved too.
        let memberA = try SodiumKit.generateSignKeyPair()
        let deviceA = try SodiumKit.generateSignKeyPair()
        let metaA = EnrollmentMeta(
            displayName: "Ay Name", deviceLabel: "iPhone",
            memberPubkey: memberA.publicKey.twHex,
            devicePubkey: deviceA.publicKey.twHex, phase: .enrolled)
        let recordA = FamilyRecord(
            nodeURLString: "https://node-a.test/api", meta: metaA,
            memberSeed: memberA.seed, deviceSeed: deviceA.seed)
        _ = try families.addFamily(recordA, makeActive: false)
        XCTAssertEqual(families.activeFamilyId, recordB.id)
        let otherManager = EnrollmentManager(
            store: families.store(for: recordA.id), client: client,
            now: { 1_700_000_000 })
        let otherModel = makeModel(
            familyStore: families, manager: otherManager, client: client)

        otherModel.syncActiveRecordFromManager()

        XCTAssertEqual(try encoder.encode(families.record(id: recordB.id)), snapshotB)
    }
}

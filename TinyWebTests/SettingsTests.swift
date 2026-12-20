import XCTest
@testable import TinyWeb

/// Settings tab: the enrolled tab set gains Settings (never
/// Join), and the Settings scan entry reads codes through the
/// same handler as the front-door gate. A good code for another
/// family now leads to the name step and ADDS that family —
/// the first family stays untouched. All node calls go
/// through a stub transport, like SetupTests.
final class SettingsTests: XCTestCase {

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

    @MainActor
    private func makeModel(
        store: InMemoryEnrollmentStore,
        client: TinyWebClient
    ) -> AppModel {
        let manager = EnrollmentManager(store: store, client: client, now: { 1_700_000_000 })
        let sessions = GroupSessionManager(
            identityProvider: { try manager.identity() },
            stateFileURL: FileManager.default.temporaryDirectory
                .appendingPathComponent("tw-settings-\(UUID().uuidString).json")
        )
        return AppModel(
            enrollmentManager: manager,
            groupSessions: sessions,
            configuration: client.configuration
        )
    }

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

    @MainActor
    private func enrolledModel(store: InMemoryEnrollmentStore) async -> AppModel {
        let model = makeModel(store: store, client: stubNode(fresh: true))
        model.joining.displayNameDraft = "Founder Parent"
        model.joining.deviceLabelDraft = "Parent iPhone"
        await model.joining.submitFounderSetup()
        return model
    }

    // MARK: Tab set

    @MainActor
    func testEnrolledTabSetIsExactlyPeopleMessagesEventsSettings() async {
        let store = InMemoryEnrollmentStore()
        let model = await enrolledModel(store: store)
        let ids = model.visibleFeatures.map(\.id)
        XCTAssertEqual(ids, ["people", "chat", "events", "settings"])
        XCTAssertFalse(ids.contains(FeatureRegistry.joinId))
        XCTAssertEqual(model.shellRoute, .house)
    }

    func testSettingsTabIsEnrolledOnlyAndIgnoresFamilyConfig() {
        let restricted = FamilyConfig(enabledApps: ["events"])
        let restrictedIds = FeatureRegistry.visibleFeatureIds(
            config: restricted, isEnrolled: true)
        XCTAssertEqual(restrictedIds, ["events", "settings"])
        let unenrolledIds = FeatureRegistry.visibleFeatureIds(
            config: .unrestricted, isEnrolled: false)
        XCTAssertEqual(unenrolledIds, [])
        XCTAssertFalse(FeatureRegistry.isVisible(
            featureId: FeatureRegistry.settingsId,
            config: .unrestricted, isEnrolled: false))
        XCTAssertTrue(FeatureRegistry.isVisible(
            featureId: FeatureRegistry.settingsId,
            config: restricted, isEnrolled: true))
    }

    // MARK: Settings scan routing matches the gate

    @MainActor
    func testSettingsScanRoutesSetupPayloadLikeTheGate() {
        let gateModel = makeModel(
            store: InMemoryEnrollmentStore(), client: stubNode(fresh: false))
        let settingsModel = makeModel(
            store: InMemoryEnrollmentStore(), client: stubNode(fresh: false))
        let setupText = EntryCode.setupString(nodeBase: "https://box.example/api")

        gateModel.joining.handleScannedEntryCode(setupText)
        settingsModel.joining.handleSettingsScannedCode(setupText)

        let gateRoute = gateModel.joining.entryRoute
        let settingsRoute = settingsModel.joining.entryRoute
        let expectedRoute = EntryRoute.setup(
            nodeURL: URL(string: "https://box.example/api")!)
        XCTAssertEqual(gateRoute, expectedRoute)
        XCTAssertEqual(settingsRoute, expectedRoute)
        XCTAssertNil(settingsModel.joining.settingsScanMessage)
        XCTAssertNil(settingsModel.joining.scanMessage)
    }

    @MainActor
    func testSettingsScanRefusesJoinCodeLikeTheGate() {
        let gateModel = makeModel(
            store: InMemoryEnrollmentStore(), client: stubNode(fresh: false))
        let settingsModel = makeModel(
            store: InMemoryEnrollmentStore(), client: stubNode(fresh: false))
        let joinText = "tinyweb://v1/join?node=https%3A%2F%2Fbox.example%2Fapi&code=abc123code"

        gateModel.joining.handleScannedEntryCode(joinText)
        settingsModel.joining.handleSettingsScannedCode(joinText)

        XCTAssertNil(gateModel.joining.entryRoute)
        XCTAssertNil(settingsModel.joining.entryRoute)
        XCTAssertNotNil(gateModel.joining.scanMessage)
        XCTAssertEqual(settingsModel.joining.settingsScanMessage, gateModel.joining.scanMessage)
        XCTAssertEqual(settingsModel.joining.scanMessage, gateModel.joining.scanMessage)
    }

    @MainActor
    func testSettingsScanBadCodeMatchesGateMessage() {
        let gateModel = makeModel(
            store: InMemoryEnrollmentStore(), client: stubNode(fresh: false))
        let settingsModel = makeModel(
            store: InMemoryEnrollmentStore(), client: stubNode(fresh: false))

        gateModel.joining.handleScannedEntryCode("hello world")
        settingsModel.joining.handleSettingsScannedCode("hello world")

        XCTAssertNil(settingsModel.joining.entryRoute)
        let gateMessage = gateModel.joining.scanMessage
        XCTAssertNotNil(gateMessage)
        XCTAssertEqual(settingsModel.joining.settingsScanMessage, gateMessage)
        XCTAssertEqual(settingsModel.joining.scanMessage, gateMessage)
    }

    // MARK: A second family is added, the first is untouched

    @MainActor
    func testEnrolledSettingsScanSetupRoutesToNameStepAndKeepsEnrollment() async throws {
        let store = InMemoryEnrollmentStore()
        let model = await enrolledModel(store: store)
        let metaBefore = model.meta
        let storedMetaBefore = try store.loadMeta()
        let nodeBefore = model.configuration.baseURL

        let otherSetup = EntryCode.setupString(nodeBase: "https://other.example/api")
        model.joining.handleSettingsScannedCode(otherSetup)

        let expectedRoute = EntryRoute.setup(
            nodeURL: URL(string: "https://other.example/api")!)
        XCTAssertEqual(model.joining.entryRoute, expectedRoute)
        XCTAssertNil(model.joining.settingsScanMessage)
        // Nothing is added or moved until the name step completes.
        XCTAssertTrue(model.isEnrolled)
        XCTAssertEqual(model.meta, metaBefore)
        let storedMetaAfter = try store.loadMeta()
        XCTAssertEqual(storedMetaAfter, storedMetaBefore)
        XCTAssertEqual(model.configuration.baseURL, nodeBefore)
        XCTAssertEqual(model.families.count, 1)
    }

    @MainActor
    func testSettingsScanAcceptsRawUnencodedSetupPayload() async throws {
        let store = InMemoryEnrollmentStore()
        let model = await enrolledModel(store: store)
        let metaBefore = model.meta
        let nodeBefore = model.configuration.baseURL
        let activeFamilyBefore = model.activeFamilyId

        // The exact payload a real box's setup code carried:
        // the node value is NOT percent-encoded.
        model.joining.handleSettingsScannedCode(
            "tinyweb://v1/setup?node=https://home.tinyweb.win")

        XCTAssertEqual(
            model.joining.entryRoute,
            .setup(nodeURL: URL(string: "https://home.tinyweb.win")!))
        XCTAssertNil(model.joining.settingsScanMessage)
        // Nothing is added or moved until the name step completes;
        // the model is still enrolled on the original family.
        XCTAssertEqual(model.families.count, 1)
        XCTAssertTrue(model.isEnrolled)
        XCTAssertEqual(model.meta, metaBefore)
        XCTAssertEqual(model.configuration.baseURL, nodeBefore)
        XCTAssertEqual(model.activeFamilyId, activeFamilyBefore)
    }

    @MainActor
    func testEnrolledSettingsScanJoinCodeIsRefusedAndKeepsEnrollment() async throws {
        let store = InMemoryEnrollmentStore()
        let model = await enrolledModel(store: store)
        let metaBefore = model.meta
        let storedMetaBefore = try store.loadMeta()
        let nodeBefore = model.configuration.baseURL

        let otherJoin = "tinyweb://v1/join?node=https%3A%2F%2Fother.example%2Fapi&code=abc123code"
        model.joining.handleSettingsScannedCode(otherJoin)

        XCTAssertNil(model.joining.entryRoute)
        XCTAssertNotNil(model.joining.settingsScanMessage)
        XCTAssertTrue(model.isEnrolled)
        XCTAssertEqual(model.meta, metaBefore)
        let storedMetaAfter = try store.loadMeta()
        XCTAssertEqual(storedMetaAfter, storedMetaBefore)
        XCTAssertEqual(model.configuration.baseURL, nodeBefore)
        XCTAssertEqual(model.families.count, 1)
    }

    @MainActor
    func testEnrolledSubmitScannedSetupAddsSecondFamilyAndSwitches() async throws {
        let store = InMemoryEnrollmentStore()
        let phone = PhoneModel(first: await enrolledModel(store: store))
        let firstMeta = phone.model.meta
        let firstFamilyId = phone.model.activeFamilyId
        let firstRecord = phone.model.activeFamily
        phone.model.joining.displayNameDraft = "Second Family Name"

        let otherSetup = EntryCode.setupString(nodeBase: "https://other.example/api")
        phone.model.joining.handleSettingsScannedCode(otherSetup)
        XCTAssertNotNil(phone.model.joining.entryRoute)
        await phone.model.joining.submitScannedEntry()

        // The new family was added with its own fresh keys and
        // is now active.
        XCTAssertNil(phone.model.joining.entryRoute)
        XCTAssertEqual(phone.model.families.count, 2)
        XCTAssertTrue(phone.model.isEnrolled)
        XCTAssertEqual(phone.model.meta?.displayName, "Second Family Name")
        XCTAssertEqual(
            phone.model.configuration.baseURL,
            URL(string: "https://other.example/api")!)
        XCTAssertNotEqual(phone.model.activeFamilyId, firstFamilyId)
        XCTAssertNotEqual(phone.model.meta?.memberPubkey, firstMeta?.memberPubkey)
        // The first family is still held, exactly as it was.
        let firstAfter = phone.model.families.first { $0.id == firstFamilyId }
        XCTAssertEqual(firstAfter, firstRecord)
        // Signed identity follows the active (second) family.
        let signedIdentity = phone.model.signedClient?.identity
        XCTAssertNotNil(signedIdentity)
        XCTAssertEqual(signedIdentity?.memberPubkeyHex, phone.model.meta?.memberPubkey)
        XCTAssertEqual(
            phone.model.signedClient?.configuration.baseURL,
            URL(string: "https://other.example/api")!)
    }
}

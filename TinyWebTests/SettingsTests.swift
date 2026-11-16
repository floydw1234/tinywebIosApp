import XCTest
@testable import TinyWeb

/// Settings tab: the enrolled tab set gains Settings (never
/// Join), and the Settings scan entry reads codes through the
/// same handler as the front-door gate. An enrolled phone holds
/// a single enrollment, so a good code for another family stops
/// with a plain message and leaves the first family untouched.
/// All node calls go through a stub transport, like SetupTests.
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
        model.displayNameDraft = "Founder Parent"
        model.deviceLabelDraft = "Parent iPhone"
        await model.submitFounderSetup()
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
        XCTAssertEqual(model.shellRoute, .tabs)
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

        gateModel.handleScannedEntryCode(setupText)
        settingsModel.handleSettingsScannedCode(setupText)

        let gateRoute = gateModel.entryRoute
        let settingsRoute = settingsModel.entryRoute
        let expectedRoute = EntryRoute.setup(
            nodeURL: URL(string: "https://box.example/api")!)
        XCTAssertEqual(gateRoute, expectedRoute)
        XCTAssertEqual(settingsRoute, expectedRoute)
        XCTAssertNil(settingsModel.settingsScanMessage)
        XCTAssertNil(settingsModel.scanMessage)
    }

    @MainActor
    func testSettingsScanRoutesJoinPayloadLikeTheGate() {
        let gateModel = makeModel(
            store: InMemoryEnrollmentStore(), client: stubNode(fresh: false))
        let settingsModel = makeModel(
            store: InMemoryEnrollmentStore(), client: stubNode(fresh: false))
        let joinText = EntryCode.joinString(
            nodeBase: "https://box.example/api", inviteCode: "abc123code")

        gateModel.handleScannedEntryCode(joinText)
        settingsModel.handleSettingsScannedCode(joinText)

        let gateRoute = gateModel.entryRoute
        let settingsRoute = settingsModel.entryRoute
        let expectedRoute = EntryRoute.join(
            nodeURL: URL(string: "https://box.example/api")!,
            inviteCode: "abc123code")
        XCTAssertEqual(gateRoute, expectedRoute)
        XCTAssertEqual(settingsRoute, expectedRoute)
        XCTAssertNil(settingsModel.settingsScanMessage)
    }

    @MainActor
    func testSettingsScanBadCodeMatchesGateMessage() {
        let gateModel = makeModel(
            store: InMemoryEnrollmentStore(), client: stubNode(fresh: false))
        let settingsModel = makeModel(
            store: InMemoryEnrollmentStore(), client: stubNode(fresh: false))

        gateModel.handleScannedEntryCode("hello world")
        settingsModel.handleSettingsScannedCode("hello world")

        XCTAssertNil(settingsModel.entryRoute)
        let gateMessage = gateModel.scanMessage
        XCTAssertNotNil(gateMessage)
        XCTAssertEqual(settingsModel.settingsScanMessage, gateMessage)
        XCTAssertEqual(settingsModel.scanMessage, gateMessage)
    }

    // MARK: Second family is stopped, first family untouched

    @MainActor
    func testEnrolledSettingsScanSetupStopsAndKeepsEnrollment() async throws {
        let store = InMemoryEnrollmentStore()
        let model = await enrolledModel(store: store)
        let metaBefore = model.meta
        let storedMetaBefore = try store.loadMeta()
        let nodeBefore = model.configuration.baseURL

        let otherSetup = EntryCode.setupString(nodeBase: "https://other.example/api")
        model.handleSettingsScannedCode(otherSetup)

        XCTAssertEqual(
            model.settingsScanMessage, AppModel.alreadyInFamilyMessage)
        XCTAssertEqual(
            AppModel.alreadyInFamilyMessage,
            "Already part of a family — multi-family support is coming")
        XCTAssertNil(model.entryRoute)
        XCTAssertTrue(model.isEnrolled)
        XCTAssertEqual(model.meta, metaBefore)
        let storedMetaAfter = try store.loadMeta()
        XCTAssertEqual(storedMetaAfter, storedMetaBefore)
        XCTAssertEqual(model.configuration.baseURL, nodeBefore)
    }

    @MainActor
    func testEnrolledSettingsScanJoinStopsAndKeepsEnrollment() async throws {
        let store = InMemoryEnrollmentStore()
        let model = await enrolledModel(store: store)
        let metaBefore = model.meta
        let storedMetaBefore = try store.loadMeta()
        let nodeBefore = model.configuration.baseURL

        let otherJoin = EntryCode.joinString(
            nodeBase: "https://other.example/api", inviteCode: "abc123code")
        model.handleSettingsScannedCode(otherJoin)

        XCTAssertEqual(
            model.settingsScanMessage, AppModel.alreadyInFamilyMessage)
        XCTAssertNil(model.entryRoute)
        XCTAssertTrue(model.isEnrolled)
        XCTAssertEqual(model.meta, metaBefore)
        let storedMetaAfter = try store.loadMeta()
        XCTAssertEqual(storedMetaAfter, storedMetaBefore)
        XCTAssertEqual(model.configuration.baseURL, nodeBefore)
    }

    @MainActor
    func testEnrolledSubmitScannedEntryNeverOverwritesEnrollment() async throws {
        let store = InMemoryEnrollmentStore()
        let model = await enrolledModel(store: store)
        let metaBefore = model.meta
        let storedMetaBefore = try store.loadMeta()
        let nodeBefore = model.configuration.baseURL
        model.displayNameDraft = "Second Family Name"

        // Route a code through the gate handler directly, then
        // try to complete it: the submit must still stop.
        let otherSetup = EntryCode.setupString(nodeBase: "https://other.example/api")
        model.handleScannedEntryCode(otherSetup)
        XCTAssertNotNil(model.entryRoute)
        await model.submitScannedEntry()

        XCTAssertEqual(
            model.settingsScanMessage, AppModel.alreadyInFamilyMessage)
        XCTAssertNil(model.entryRoute)
        XCTAssertTrue(model.isEnrolled)
        XCTAssertEqual(model.meta, metaBefore)
        let storedMetaAfter = try store.loadMeta()
        XCTAssertEqual(storedMetaAfter, storedMetaBefore)
        XCTAssertEqual(model.configuration.baseURL, nodeBefore)
    }
}

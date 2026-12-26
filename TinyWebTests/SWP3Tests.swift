import XCTest
@testable import TinyWeb

/// SWP3 unit tests: FamilyConfig parsing/fetch semantics and
/// FeatureRegistry visibility rules (stub transport, no network).
final class SWP3Tests: XCTestCase {

    override func setUp() {
        super.setUp()
        SodiumKit.initialize()
    }

    private func identity() throws -> TinyWebIdentity {
        TinyWebIdentity(
            member: try SodiumKit.signKeyPair(seed: Data(repeating: 0xC1, count: 32)),
            device: try SodiumKit.signKeyPair(seed: Data(repeating: 0xC2, count: 32))
        )
    }

    private func stubClient(
        identity: TinyWebIdentity?,
        handler: @escaping (URLRequest) -> (status: Int, body: Data)
    ) -> TinyWebClient {
        TinyWebClient(
            configuration: TinyWebClientConfiguration(
                baseURL: URL(string: "https://node.test/api")!,
                apiKey: "unit-test-key"
            ),
            identity: identity,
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

    private func json(_ string: String) -> Data { Data(string.utf8) }

    // MARK: FamilyConfig parsing

    func testFamilyConfigParsesEnabledApps() throws {
        let config = try JSONDecoder().decode(
            FamilyConfig.self, from: json(#"{"enabled_apps":["chat","events"]}"#)
        )
        XCTAssertEqual(config.enabledApps, ["chat", "events"])
    }

    func testFamilyConfigMissingFieldIsUnrestricted() throws {
        let config = try JSONDecoder().decode(FamilyConfig.self, from: json("{}"))
        XCTAssertNil(config.enabledApps)
    }

    func testFamilyConfigNullFieldIsUnrestricted() throws {
        let config = try JSONDecoder().decode(
            FamilyConfig.self, from: json(#"{"enabled_apps":null}"#)
        )
        XCTAssertNil(config.enabledApps)
    }

    // MARK: fetchFamilyConfig semantics

    func testFetchFamilyConfigReturnsEnabledApps() async throws {
        let client = stubClient(identity: try identity()) { _ in
            (200, self.json(#"{"enabled_apps":["chat"]}"#))
        }
        let config = try await client.fetchFamilyConfig()
        XCTAssertEqual(config.enabledApps, ["chat"])
    }

    func testFetchFamilyConfig404IsUnrestricted() async throws {
        let client = stubClient(identity: try identity()) { _ in
            (404, self.json(#"{"error":"not found"}"#))
        }
        let config = try await client.fetchFamilyConfig()
        XCTAssertNil(config.enabledApps)
    }

    func testFetchFamilyConfig500Throws() async throws {
        let client = stubClient(identity: try identity()) { _ in
            (500, self.json(#"{"error":"boom"}"#))
        }
        do {
            _ = try await client.fetchFamilyConfig()
            XCTFail("500 must throw")
        } catch let error as TinyWebClientError {
            XCTAssertEqual(error.status, 500)
        }
    }

    // MARK: FeatureRegistry visibility

    func testRegistryUnrestrictedShowsAllWhenEnrolled() {
        let ids = FeatureRegistry.visibleFeatureIds(config: .unrestricted, isEnrolled: true)
        XCTAssertEqual(ids, ["people", "chat", "events", "settings"])
    }

    func testRegistryRestrictedListFiltersFeatures() {
        let config = FamilyConfig(enabledApps: ["events"])
        let ids = FeatureRegistry.visibleFeatureIds(config: config, isEnrolled: true)
        XCTAssertEqual(ids, ["events", "settings"])
    }

    func testRegistryJoinInConfigIsIgnoredNotATab() {
        let config = FamilyConfig(enabledApps: ["join", "people", "chat", "events"])
        let ids = FeatureRegistry.visibleFeatureIds(config: config, isEnrolled: true)
        XCTAssertEqual(ids, ["people", "chat", "events", "settings"])
        XCTAssertFalse(ids.contains(FeatureRegistry.joinId))
        let joinOnly = FeatureRegistry.visibleFeatureIds(
            config: FamilyConfig(enabledApps: ["join"]), isEnrolled: true)
        XCTAssertEqual(joinOnly, ["settings"])
        XCTAssertFalse(FeatureRegistry.isVisible(
            featureId: FeatureRegistry.joinId, config: .unrestricted, isEnrolled: true))
    }

    func testRegistryMessagesAliasEnablesChatAndPeople() {
        let config = FamilyConfig(enabledApps: ["messages"])
        let ids = FeatureRegistry.visibleFeatureIds(config: config, isEnrolled: true)
        XCTAssertTrue(ids.contains("chat"))
        XCTAssertTrue(ids.contains("people"))
        XCTAssertFalse(ids.contains("events"))
    }

    func testRegistryPeopleFollowsChatListing() {
        let config = FamilyConfig(enabledApps: ["chat"])
        XCTAssertTrue(FeatureRegistry.isVisible(
            featureId: "people", config: config, isEnrolled: true
        ))
    }

    func testRegistryCalendarAliasEnablesEvents() {
        let config = FamilyConfig(enabledApps: ["calendar"])
        let ids = FeatureRegistry.visibleFeatureIds(config: config, isEnrolled: true)
        XCTAssertTrue(ids.contains("events"))
        XCTAssertFalse(ids.contains("chat"))
        XCTAssertEqual(
            FeatureRegistry.normalizedEnabledApps(config),
            Set(["calendar", "events"]))
    }

    // MARK: House room visibility (family config gating)

    /// The box's full default list, as `GET /household/config`
    /// returns it when every app is on.
    private var allBoxApps: [String] {
        ["messages", "calendar", "photos", "location", "files"]
    }

    private func boxConfig(without app: String) -> FamilyConfig {
        FamilyConfig(enabledApps: allBoxApps.filter { $0 != app })
    }

    func testHouseUnrestrictedShowsEveryRoomAndSection() {
        for room in [HouseRoomID.livingRoom, .kitchen, .gameRoom, .frontDoor, .utilityRoom, .bedroom("aa")] {
            XCTAssertTrue(FeatureRegistry.isHouseRoomVisible(
                room, config: .unrestricted, isEnrolled: true), "\(room) should show")
        }
        XCTAssertTrue(FeatureRegistry.isFamilyMapVisible(config: .unrestricted, isEnrolled: true))
        XCTAssertTrue(FeatureRegistry.isPhotoWallVisible(config: .unrestricted, isEnrolled: true))
    }

    func testHouseMessagesOffHidesBedroomsAndLivingRoomOnly() {
        let config = boxConfig(without: "messages")
        XCTAssertFalse(FeatureRegistry.isBedroomsVisible(config: config, isEnrolled: true))
        XCTAssertFalse(FeatureRegistry.isLivingRoomVisible(config: config, isEnrolled: true))
        XCTAssertFalse(FeatureRegistry.isHouseRoomVisible(
            .bedroom("aa"), config: config, isEnrolled: true))
        XCTAssertFalse(FeatureRegistry.isHouseRoomVisible(
            .livingRoom, config: config, isEnrolled: true))
        XCTAssertTrue(FeatureRegistry.isKitchenVisible(config: config, isEnrolled: true))
        XCTAssertTrue(FeatureRegistry.isFamilyMapVisible(config: config, isEnrolled: true))
        XCTAssertTrue(FeatureRegistry.isPhotoWallVisible(config: config, isEnrolled: true))
    }

    func testHouseCalendarOffHidesKitchenOnly() {
        let config = boxConfig(without: "calendar")
        XCTAssertFalse(FeatureRegistry.isKitchenVisible(config: config, isEnrolled: true))
        XCTAssertFalse(FeatureRegistry.isHouseRoomVisible(
            .kitchen, config: config, isEnrolled: true))
        XCTAssertTrue(FeatureRegistry.isBedroomsVisible(config: config, isEnrolled: true))
        XCTAssertTrue(FeatureRegistry.isLivingRoomVisible(config: config, isEnrolled: true))
    }

    func testHouseLocationOffKeepsKitchenWithoutMapCard() {
        let config = boxConfig(without: "location")
        XCTAssertTrue(FeatureRegistry.isKitchenVisible(config: config, isEnrolled: true))
        XCTAssertFalse(FeatureRegistry.isFamilyMapVisible(config: config, isEnrolled: true))
        XCTAssertTrue(FeatureRegistry.isPhotoWallVisible(config: config, isEnrolled: true))
    }

    func testHousePhotosOffKeepsLivingRoomWithoutPhotoWall() {
        let config = boxConfig(without: "photos")
        XCTAssertTrue(FeatureRegistry.isLivingRoomVisible(config: config, isEnrolled: true))
        XCTAssertFalse(FeatureRegistry.isPhotoWallVisible(config: config, isEnrolled: true))
        XCTAssertTrue(FeatureRegistry.isFamilyMapVisible(config: config, isEnrolled: true))
    }

    func testHouseUngatedRoomsShowEvenWhenEveryBoxAppIsOff() {
        // The box has no ids for games, joining or settings, so
        // these rooms have nothing to gate on and always show.
        let config = FamilyConfig(enabledApps: [])
        for room in [HouseRoomID.gameRoom, .frontDoor, .utilityRoom] {
            XCTAssertTrue(FeatureRegistry.isHouseRoomVisible(
                room, config: config, isEnrolled: true), "\(room) should show")
        }
        XCTAssertFalse(FeatureRegistry.isBedroomsVisible(config: config, isEnrolled: true))
        XCTAssertFalse(FeatureRegistry.isKitchenVisible(config: config, isEnrolled: true))
        XCTAssertFalse(FeatureRegistry.isFamilyMapVisible(config: config, isEnrolled: true))
        XCTAssertFalse(FeatureRegistry.isPhotoWallVisible(config: config, isEnrolled: true))
        // `files` has no House room: listing it alone opens none
        // of the gated rooms.
        let filesOnly = FamilyConfig(enabledApps: ["files"])
        XCTAssertFalse(FeatureRegistry.isBedroomsVisible(config: filesOnly, isEnrolled: true))
        XCTAssertFalse(FeatureRegistry.isKitchenVisible(config: filesOnly, isEnrolled: true))
        XCTAssertFalse(FeatureRegistry.isFamilyMapVisible(config: filesOnly, isEnrolled: true))
        XCTAssertFalse(FeatureRegistry.isPhotoWallVisible(config: filesOnly, isEnrolled: true))
    }

    func testHouseNothingShowsWhenUnenrolled() {
        for room in [HouseRoomID.livingRoom, .kitchen, .gameRoom, .frontDoor, .utilityRoom, .bedroom("aa")] {
            XCTAssertFalse(FeatureRegistry.isHouseRoomVisible(
                room, config: .unrestricted, isEnrolled: false), "\(room) should hide")
        }
        XCTAssertFalse(FeatureRegistry.isFamilyMapVisible(config: .unrestricted, isEnrolled: false))
        XCTAssertFalse(FeatureRegistry.isPhotoWallVisible(config: .unrestricted, isEnrolled: false))
    }

    func testRegistryUnenrolledShowsNoTabs() {
        XCTAssertEqual(
            FeatureRegistry.visibleFeatureIds(config: .unrestricted, isEnrolled: false),
            []
        )
        XCTAssertEqual(
            FeatureRegistry.visibleFeatureIds(
                config: FamilyConfig(enabledApps: ["chat", "events"]), isEnrolled: false
            ),
            []
        )
    }
}

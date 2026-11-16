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

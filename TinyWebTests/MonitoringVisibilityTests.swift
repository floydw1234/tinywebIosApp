import XCTest
@testable import TinyWeb

/// Brief A3: per-kid Monitored switch + visibility settings.
/// Fixtures use the exact shapes verified against the box
/// parser (`handle_family_visibility_get` / `_put`).
final class MonitoringVisibilityTests: XCTestCase {

    override func setUp() {
        super.setUp()
        SodiumKit.initialize()
    }

    private let kidHex = String(repeating: "c", count: 64)
    private let founderHex = String(repeating: "a", count: 64)

    // MARK: Decoder tests (both GET shapes + PUT response)

    func testSingleGetDecodesExactBriefShape() throws {
        let json = "{\"member_pubkey\":\"\(kidHex)\",\"level\":\"full\",\"monitored\":true,\"effective_level\":\"none\",\"monitoring_enabled\":false}"
        let reply = try JSONDecoder().decode(FamilyVisibilityResponse.self, from: Data(json.utf8))
        XCTAssertEqual(reply.monitoringEnabled, false)
        XCTAssertEqual(reply.settings, [
            FamilyVisibilitySetting(member: kidHex, level: .full,
                                    effectiveLevel: FamilyVisibilityLevel.none, monitored: true),
        ])
    }

    func testListGetDecodesExactBriefShape() throws {
        let json = "{\"visibility\":[{\"member_pubkey\":\"\(kidHex)\",\"level\":\"recipients_and_times\",\"monitored\":true,\"effective_level\":\"recipients_and_times\",\"set_by\":\"\(founderHex)\",\"updated_at\":1764800000}],\"monitoring_enabled\":true}"
        let reply = try JSONDecoder().decode(FamilyVisibilityResponse.self, from: Data(json.utf8))
        XCTAssertEqual(reply.monitoringEnabled, true)
        XCTAssertEqual(reply.settings, [
            FamilyVisibilitySetting(member: kidHex, level: .recipientsTimes,
                                    effectiveLevel: .recipientsTimes, monitored: true,
                                    setBy: founderHex, updatedAt: 1_764_800_000),
        ])
    }

    func testPutResponseDecodesStoredValues() throws {
        let json = "{\"member_pubkey\":\"\(kidHex)\",\"level\":\"full\",\"monitored\":true}"
        let result = try JSONDecoder().decode(FamilyVisibilityWriteResult.self, from: Data(json.utf8))
        XCTAssertEqual(result, FamilyVisibilityWriteResult(
            memberPubkey: kidHex, level: .full, monitored: true))
    }

    // MARK: Write shape

    func testSwitchFlipBodyCarriesCurrentLevelAndNewMonitored() {
        let body = TinyWebClient.familyVisibilityPutBody(
            member: kidHex, level: .recipientsTimes, monitored: true)
        XCTAssertEqual(Set(body.keys), ["member_pubkey", "level", "monitored"])
        XCTAssertEqual(body["member_pubkey"] as? String, kidHex)
        XCTAssertEqual(body["level"] as? String, "recipients_and_times")
        XCTAssertEqual(body["monitored"] as? Bool, true)
    }

    func testLevelChangeBodyOmitsMonitored() {
        let body = TinyWebClient.familyVisibilityPutBody(
            member: kidHex, level: .full, monitored: nil)
        XCTAssertEqual(Set(body.keys), ["member_pubkey", "level"])
        XCTAssertEqual(body["level"] as? String, "full")
        XCTAssertNil(body["monitored"])
    }

    func testSwitchFlipOverTheWireSendsExactBody() async throws {
        var seenFields: [String: Any] = [:]
        let client = stubClient { request in
            seenFields = self.bodyFields(request)
            return (200, Data("{\"member_pubkey\":\"\(self.kidHex)\",\"level\":\"recipients_and_times\",\"monitored\":true}".utf8))
        }.withIdentity(try identity())
        let written = try await client.setFamilyVisibility(
            member: kidHex, level: .recipientsTimes, monitored: true)
        XCTAssertEqual(seenFields["member_pubkey"] as? String, kidHex)
        XCTAssertEqual(seenFields["level"] as? String, "recipients_and_times")
        XCTAssertEqual(seenFields["monitored"] as? Bool, true)
        XCTAssertEqual(written, FamilyVisibilityWriteResult(
            memberPubkey: kidHex, level: .recipientsTimes, monitored: true))
    }

    // MARK: Gating

    func testControlsPresentOnlyForKidMembers() {
        let kid = FamilyMemberRole(member: kidHex, role: .user)
        let founder = FamilyMemberRole(member: founderHex, role: .founder)
        let superUser = FamilyMemberRole(member: "bb", role: .superUser)
        let fledgling = FamilyMemberRole(member: "dd", role: .fledgling)
        XCTAssertTrue(FamilyPermissions.showsMonitoringControls(target: kid))
        XCTAssertFalse(FamilyPermissions.showsMonitoringControls(target: founder))
        XCTAssertFalse(FamilyPermissions.showsMonitoringControls(target: superUser))
        XCTAssertFalse(FamilyPermissions.showsMonitoringControls(target: fledgling))
        for viewer in [FamilyRole.founder, .superUser] {
            XCTAssertTrue(FamilyPermissions.canChangeVisibility(viewerRole: viewer, target: kid))
            XCTAssertFalse(FamilyPermissions.canChangeVisibility(viewerRole: viewer, target: fledgling))
            XCTAssertFalse(FamilyPermissions.canChangeVisibility(viewerRole: viewer, target: superUser))
            XCTAssertFalse(FamilyPermissions.canChangeVisibility(viewerRole: viewer, target: founder))
        }
        XCTAssertFalse(FamilyPermissions.canChangeVisibility(viewerRole: .user, target: kid))
        XCTAssertFalse(FamilyPermissions.canChangeVisibility(viewerRole: nil, target: kid))
    }

    // MARK: Dormancy

    func testMasterOffRendersDormantAndEffectiveNotStored() {
        let settings = [FamilyVisibilitySetting(
            member: kidHex, level: .full, effectiveLevel: .none, monitored: true)]
        let state = FamilyPermissions.presentation(
            for: kidHex, in: settings, monitoringEnabled: false)
        XCTAssertTrue(state.isDormant)
        XCTAssertEqual(state.storedLevel, .full)
        XCTAssertEqual(state.liveLevel, .none)
        XCTAssertFalse(FamilyVisibilityPresentation.dormantNote.isEmpty)
    }

    func testMasterOnSwitchOffIsStoredButInactive() {
        let settings = [FamilyVisibilitySetting(
            member: kidHex, level: .full, effectiveLevel: .full, monitored: false)]
        let state = FamilyPermissions.presentation(
            for: kidHex, in: settings, monitoringEnabled: true)
        XCTAssertFalse(state.isDormant)
        XCTAssertTrue(state.showsStoredButInactive)
        XCTAssertEqual(state.liveLevel, .none)
    }

    func testMasterAndSwitchOnShowsEffectiveLive() {
        let settings = [FamilyVisibilitySetting(
            member: kidHex, level: .recipientsTimes,
            effectiveLevel: .recipientsTimes, monitored: true)]
        let state = FamilyPermissions.presentation(
            for: kidHex, in: settings, monitoringEnabled: true)
        XCTAssertEqual(state.liveLevel, .recipientsTimes)
        XCTAssertFalse(state.showsStoredButInactive)
    }

    func testNoStoredRowReadsAsNoneAndUnmonitored() {
        let state = FamilyPermissions.presentation(
            for: kidHex, in: [], monitoringEnabled: true)
        XCTAssertEqual(state.storedLevel, .none)
        XCTAssertFalse(state.monitored)
        XCTAssertEqual(state.liveLevel, .none)
    }

    // MARK: Stub transport helpers

    private func identity() throws -> TinyWebIdentity {
        let member = try SodiumKit.signKeyPair(seed: twFill(0x71, 32))
        let device = try SodiumKit.signKeyPair(seed: twFill(0x72, 32))
        return TinyWebIdentity(member: member, device: device)
    }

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

    private func bodyFields(_ request: URLRequest) -> [String: Any] {
        guard let body = request.httpBody,
              let object = try? JSONSerialization.jsonObject(with: body),
              let fields = object as? [String: Any] else { return [:] }
        return fields
    }
}

import XCTest
@testable import TinyWeb

/// People & permissions (Utility Room): role/visibility plain
/// words, box reply decoding, who-may-manage-whom rules that
/// mirror the box, and the signed client shapes for the
/// `/family/*` endpoints through a stub transport.
final class FamilyPermissionsTests: XCTestCase {

    override func setUp() {
        super.setUp()
        SodiumKit.initialize()
    }

    // MARK: Plain words

    func testRoleDisplayNamesArePlainWords() {
        XCTAssertEqual(FamilyRole.founder.displayName, "Founder")
        XCTAssertEqual(FamilyRole.superUser.displayName, "Super user")
        XCTAssertEqual(FamilyRole.user.displayName, "Member")
        XCTAssertEqual(FamilyRole.fledgling.displayName, "Fledgling")
    }

    func testVisibilityDisplayNamesArePlainWords() {
        XCTAssertEqual(FamilyVisibilityLevel.none.displayName, "No monitoring")
        XCTAssertEqual(FamilyVisibilityLevel.recipientsTimes.displayName, "Who they message and when")
        XCTAssertEqual(FamilyVisibilityLevel.full.displayName, "Full access")
    }

    func testWireValuesRoundTrip() {
        XCTAssertEqual(FamilyRole(wireValue: "super_user"), .superUser)
        XCTAssertEqual(FamilyRole(wireValue: "Super user"), .superUser)
        XCTAssertEqual(FamilyRole(wireValue: "member"), .user)
        XCTAssertNil(FamilyRole(wireValue: "owner"))
        XCTAssertEqual(FamilyVisibilityLevel(wireValue: "recipients_times"), .recipientsTimes)
        XCTAssertEqual(FamilyVisibilityLevel(wireValue: "recipients_and_times"), .recipientsTimes)
        XCTAssertEqual(FamilyVisibilityLevel.recipientsTimes.rawValue, "recipients_and_times")
        XCTAssertEqual(FamilyVisibilityLevel(wireValue: "full"), .full)
        XCTAssertNil(FamilyVisibilityLevel(wireValue: "everything"))
    }

    // MARK: Decoding box replies

    func testRolesDecodeFromMembersWrapper() throws {
        let data = Data(#"{"members":[{"member_pubkey":"aa11","username":"Will","role":"founder"},{"member_pubkey":"bb22","username":"Sam","role":"super_user"},{"member_pubkey":"cc33","username":"Jo","role":"user"},{"member_pubkey":"dd44","username":"Kit","role":"fledgling"}]}"#.utf8)
        let reply = try JSONDecoder().decode(FamilyRolesResponse.self, from: data)
        XCTAssertEqual(reply.members.map(\.role), [.founder, .superUser, .user, .fledgling])
        XCTAssertEqual(reply.members.map(\.name), ["Will", "Sam", "Jo", "Kit"])
        XCTAssertEqual(reply.members.map(\.member), ["aa11", "bb22", "cc33", "dd44"])
    }

    func testRolesDecodeFromBareArrayWithPubkeyKeys() throws {
        let data = Data(#"[{"member_pubkey":"aa11","display_name":"Will","role":"founder"}]"#.utf8)
        let reply = try JSONDecoder().decode(FamilyRolesResponse.self, from: data)
        XCTAssertEqual(reply.members, [FamilyMemberRole(member: "aa11", name: "Will", role: .founder)])
    }

    func testVisibilityDecodesListAndSingleObject() throws {
        let list = Data(#"{"settings":[{"member_pubkey":"cc33","level":"recipients_times"},{"member_pubkey":"dd44","level":"none"}]}"#.utf8)
        let reply = try JSONDecoder().decode(FamilyVisibilityResponse.self, from: list)
        XCTAssertEqual(reply.settings.map(\.level), [.recipientsTimes, .none])

        let single = Data(#"{"member_pubkey":"cc33","level":"full"}"#.utf8)
        let own = try JSONDecoder().decode(FamilyVisibilityResponse.self, from: single)
        XCTAssertEqual(own.settings, [FamilyVisibilitySetting(member: "cc33", level: .full)])
    }

    /// Box exact list shape (`handle_family_visibility_get`):
    /// `{"visibility":[{member_pubkey,level,effective_level,set_by,updated_at}],"monitoring_enabled":…}`.
    func testVisibilityDecodesBoxListWithEffectiveLevel() throws {
        let data = Data(#"{"visibility":[{"member_pubkey":"cc33","level":"full","effective_level":"none","set_by":"aa11","updated_at":1700000000}],"monitoring_enabled":false}"#.utf8)
        let reply = try JSONDecoder().decode(FamilyVisibilityResponse.self, from: data)
        XCTAssertEqual(reply.monitoringEnabled, false)
        XCTAssertEqual(reply.settings.count, 1)
        XCTAssertEqual(reply.settings[0].level, .full)
        XCTAssertEqual(reply.settings[0].effectiveLevel, .none)
        XCTAssertEqual(
            FamilyPermissions.visibilityLevel(for: "cc33", in: reply.settings),
            FamilyVisibilityLevel.none)
        XCTAssertEqual(
            FamilyPermissions.storedVisibilityLevel(for: "cc33", in: reply.settings), .full)
    }

    /// Box exact `?member=` single shape.
    func testVisibilityDecodesBoxSingleMemberShape() throws {
        let data = Data(#"{"member_pubkey":"cc33","level":"recipients_and_times","effective_level":"recipients_and_times","monitoring_enabled":true}"#.utf8)
        let reply = try JSONDecoder().decode(FamilyVisibilityResponse.self, from: data)
        XCTAssertEqual(reply.monitoringEnabled, true)
        XCTAssertEqual(reply.settings, [
            FamilyVisibilitySetting(member: "cc33", level: .recipientsTimes, effectiveLevel: .recipientsTimes),
        ])
    }

    func testUnknownWrapperThrowsInsteadOfEmptyList() {
        XCTAssertThrowsError(try JSONDecoder().decode(
            FamilyRolesResponse.self, from: Data(#"{"people2":[]}"#.utf8)))
        XCTAssertThrowsError(try JSONDecoder().decode(
            FamilyVisibilityResponse.self, from: Data(#"{"settings2":[]}"#.utf8)))
    }

    func testMissingMemberKeyIsDecodeError() {
        XCTAssertThrowsError(try JSONDecoder().decode(
            FamilyRolesResponse.self,
            from: Data(#"{"members":[{"username":"Will","role":"founder"}]}"#.utf8)))
        XCTAssertThrowsError(try JSONDecoder().decode(
            FamilyVisibilityResponse.self,
            from: Data(#"{"visibility":[{"level":"full"}]}"#.utf8)))
    }

    func testMonitoringDecodesBoxShape() throws {
        let data = Data(#"{"enabled":true,"set_by":"aa11","updated_at":1700000000}"#.utf8)
        let monitoring = try JSONDecoder().decode(FamilyMonitoring.self, from: data)
        XCTAssertEqual(monitoring, FamilyMonitoring(enabled: true, setBy: "aa11", updatedAt: 1_700_000_000))
    }

    // MARK: Who may manage whom (mirrors the box)

    private let founder = FamilyMemberRole(member: "aa", name: "Founder", role: .founder)
    private let superUser = FamilyMemberRole(member: "bb", name: "Super", role: .superUser)
    private let member = FamilyMemberRole(member: "cc", name: "Member", role: .user)
    private let fledgling = FamilyMemberRole(member: "dd", name: "Fledgling", role: .fledgling)

    func testFounderManagesEveryoneButSelfAndFounder() {
        XCTAssertTrue(FamilyPermissions.canManage(viewerRole: .founder, viewerMember: "aa", target: superUser))
        XCTAssertTrue(FamilyPermissions.canManage(viewerRole: .founder, viewerMember: "aa", target: member))
        XCTAssertTrue(FamilyPermissions.canManage(viewerRole: .founder, viewerMember: "aa", target: fledgling))
        XCTAssertFalse(FamilyPermissions.canManage(viewerRole: .founder, viewerMember: "aa", target: founder))
    }

    func testSuperUserManagesOnlyNonAdminsAndNeverSelf() {
        XCTAssertTrue(FamilyPermissions.canManage(viewerRole: .superUser, viewerMember: "bb", target: member))
        XCTAssertTrue(FamilyPermissions.canManage(viewerRole: .superUser, viewerMember: "bb", target: fledgling))
        XCTAssertFalse(FamilyPermissions.canManage(viewerRole: .superUser, viewerMember: "bb", target: superUser))
        XCTAssertFalse(FamilyPermissions.canManage(viewerRole: .superUser, viewerMember: "bb", target: founder))
    }

    func testNonAdminsManageNobody() {
        XCTAssertFalse(FamilyPermissions.canManage(viewerRole: .user, viewerMember: "cc", target: fledgling))
        XCTAssertFalse(FamilyPermissions.canManage(viewerRole: .fledgling, viewerMember: "dd", target: member))
        XCTAssertFalse(FamilyPermissions.canManage(viewerRole: nil, viewerMember: nil, target: member))
    }

    func testAssignableRolesByViewer() {
        XCTAssertEqual(FamilyPermissions.assignableRoles(by: .founder), [.superUser, .user, .fledgling])
        XCTAssertEqual(FamilyPermissions.assignableRoles(by: .superUser), [.user, .fledgling])
        XCTAssertEqual(FamilyPermissions.assignableRoles(by: .user), [])
        XCTAssertEqual(FamilyPermissions.assignableRoles(by: nil), [])
    }

    func testVisibilityOnlyForKidTargetsByAdmins() {
        XCTAssertTrue(FamilyPermissions.canChangeVisibility(viewerRole: .founder, target: member))
        XCTAssertTrue(FamilyPermissions.canChangeVisibility(viewerRole: .superUser, target: member))
        XCTAssertFalse(FamilyPermissions.canChangeVisibility(viewerRole: .founder, target: fledgling))
        XCTAssertFalse(FamilyPermissions.canChangeVisibility(viewerRole: .superUser, target: fledgling))
        XCTAssertFalse(FamilyPermissions.canChangeVisibility(viewerRole: .founder, target: superUser))
        XCTAssertFalse(FamilyPermissions.canChangeVisibility(viewerRole: .founder, target: founder))
        XCTAssertFalse(FamilyPermissions.canChangeVisibility(viewerRole: .user, target: member))
    }

    func testRemoveRulesAndFounderIsNeverRemovable() {
        XCTAssertTrue(FamilyPermissions.canRemove(viewerRole: .founder, viewerMember: "aa", target: superUser))
        XCTAssertTrue(FamilyPermissions.canRemove(viewerRole: .founder, viewerMember: "aa", target: member))
        XCTAssertTrue(FamilyPermissions.canRemove(viewerRole: .superUser, viewerMember: "bb", target: fledgling))
        XCTAssertFalse(FamilyPermissions.canRemove(viewerRole: .superUser, viewerMember: "bb", target: member))
        XCTAssertFalse(FamilyPermissions.canRemove(viewerRole: .superUser, viewerMember: "bb", target: superUser))
        XCTAssertFalse(FamilyPermissions.canRemove(viewerRole: .founder, viewerMember: "aa", target: founder))
        XCTAssertFalse(FamilyPermissions.canRemove(viewerRole: .user, viewerMember: "cc", target: fledgling))
    }

    func testOnlyFounderChangesMonitoring() {
        XCTAssertTrue(FamilyPermissions.canChangeMonitoring(viewerRole: .founder))
        XCTAssertFalse(FamilyPermissions.canChangeMonitoring(viewerRole: .superUser))
        XCTAssertFalse(FamilyPermissions.canChangeMonitoring(viewerRole: .user))
        XCTAssertFalse(FamilyPermissions.canChangeMonitoring(viewerRole: nil))
    }

    // MARK: Client shapes (stub transport)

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

    func testGetFamilyRolesHitsRolesEndpointSigned() async throws {
        var seenPath: String?
        var seenMethod: String?
        var sawSignature = false
        let client = stubClient { request in
            seenPath = request.url?.path
            seenMethod = request.httpMethod
            sawSignature = request.value(forHTTPHeaderField: "X-Signature") != nil
            return (200, Data(#"{"members":[{"member_pubkey":"aa11","username":"Will","role":"founder"}]}"#.utf8))
        }.withIdentity(try identity())
        let roles = try await client.getFamilyRoles()
        XCTAssertEqual(seenPath, "/api/family/roles")
        XCTAssertEqual(seenMethod, "GET")
        XCTAssertTrue(sawSignature)
        XCTAssertEqual(roles, [FamilyMemberRole(member: "aa11", name: "Will", role: .founder)])
    }

    func testSetFamilyRolePostsMemberPubkeyAndRole() async throws {
        var seenPath: String?
        var seenMethod: String?
        var seenFields: [String: Any] = [:]
        let client = stubClient { request in
            seenPath = request.url?.path
            seenMethod = request.httpMethod
            seenFields = self.bodyFields(request)
            return (200, Data(#"{"ok":true}"#.utf8))
        }.withIdentity(try identity())
        try await client.setFamilyRole(member: "cc33", role: .superUser)
        XCTAssertEqual(seenPath, "/api/family/roles")
        XCTAssertEqual(seenMethod, "POST")
        XCTAssertEqual(seenFields["member_pubkey"] as? String, "cc33")
        XCTAssertEqual(seenFields["role"] as? String, "super_user")
    }

    func testSetFamilyVisibilityPutsMemberPubkeyAndLevel() async throws {
        var seenPath: String?
        var seenMethod: String?
        var seenFields: [String: Any] = [:]
        let client = stubClient { request in
            seenPath = request.url?.path
            seenMethod = request.httpMethod
            seenFields = self.bodyFields(request)
            return (200, Data(#"{"member_pubkey":"dd44","level":"recipients_and_times","monitored":false}"#.utf8))
        }.withIdentity(try identity())
        try await client.setFamilyVisibility(member: "dd44", level: .recipientsTimes)
        XCTAssertEqual(seenPath, "/api/family/visibility")
        XCTAssertEqual(seenMethod, "PUT")
        XCTAssertEqual(seenFields["member_pubkey"] as? String, "dd44")
        XCTAssertEqual(seenFields["level"] as? String, "recipients_and_times")
        XCTAssertNil(seenFields["monitored"])
    }

    /// Wire round-trip for every level: the exact `level` bytes
    /// `setFamilyVisibility` sends must be the spellings the box's
    /// `parse_visibility_level` accepts, and must decode back.
    func testVisibilityLevelsRoundTripOnWire() async throws {
        for (level, wire) in [
            (FamilyVisibilityLevel.none, "none"),
            (.recipientsTimes, "recipients_and_times"),
            (.full, "full"),
        ] {
            var seenFields: [String: Any] = [:]
            let client = stubClient { request in
                seenFields = self.bodyFields(request)
                return (200, Data(#"{"member_pubkey":"dd44","level":"none","monitored":false}"#.utf8))
            }.withIdentity(try identity())
            try await client.setFamilyVisibility(member: "dd44", level: level)
            XCTAssertEqual(seenFields["level"] as? String, wire)
            XCTAssertEqual(FamilyVisibilityLevel(wireValue: wire), level)
        }
    }

    func testMonitoringGetAndPutShapes() async throws {
        var seen: [(path: String, method: String, fields: [String: Any])] = []
        let client = stubClient { request in
            seen.append((request.url?.path ?? "", request.httpMethod ?? "", self.bodyFields(request)))
            if request.httpMethod == "GET" {
                return (200, Data(#"{"enabled":false,"set_by":"aa11","updated_at":1700000000}"#.utf8))
            }
            return (200, Data(#"{"ok":true}"#.utf8))
        }.withIdentity(try identity())
        let monitoring = try await client.getFamilyMonitoring()
        XCTAssertEqual(monitoring.enabled, false)
        try await client.setFamilyMonitoring(enabled: true)
        XCTAssertEqual(seen.map(\.path), ["/api/family/monitoring", "/api/family/monitoring"])
        XCTAssertEqual(seen.map(\.method), ["GET", "PUT"])
        XCTAssertEqual(seen[1].fields["enabled"] as? Bool, true)
    }

    func testRemoveFamilyMemberPostsMemberPubkey() async throws {
        var seenPath: String?
        var seenMethod: String?
        var seenFields: [String: Any] = [:]
        let client = stubClient { request in
            seenPath = request.url?.path
            seenMethod = request.httpMethod
            seenFields = self.bodyFields(request)
            return (200, Data(#"{"ok":true}"#.utf8))
        }.withIdentity(try identity())
        try await client.removeFamilyMember(member: "dd44")
        XCTAssertEqual(seenPath, "/api/family/remove")
        XCTAssertEqual(seenMethod, "POST")
        XCTAssertEqual(seenFields["member_pubkey"] as? String, "dd44")
    }

    func testSetFledglingRoleSendsSponsor() async throws {
        var seenFields: [String: Any] = [:]
        let client = stubClient { request in
            seenFields = self.bodyFields(request)
            return (200, Data(#"{"member_pubkey":"cc33","role":"fledgling"}"#.utf8))
        }.withIdentity(try identity())
        try await client.setFamilyRole(
            member: "cc33", role: .fledgling, fledglingSponsorMemberPubkey: "aa11")
        XCTAssertEqual(seenFields["member_pubkey"] as? String, "cc33")
        XCTAssertEqual(seenFields["role"] as? String, "fledgling")
        XCTAssertEqual(seenFields["fledgling_sponsor_member_pubkey"] as? String, "aa11")
    }

    func testSetFledglingRoleWithoutSponsorFailsLocally() async throws {
        let client = stubClient { _ in (200, Data(#"{"ok":true}"#.utf8)) }
            .withIdentity(try identity())
        do {
            try await client.setFamilyRole(member: "cc33", role: .fledgling)
            XCTFail("Expected a local sponsor failure")
        } catch let error as TinyWebClientError {
            XCTAssertTrue(error.message.contains("sponsor"))
        }
    }

    func testGetMyFamilyVisibilityUsesMemberQuery() async throws {
        var seenQuery: String?
        let client = stubClient { request in
            seenQuery = request.url?.query
            return (200, Data(#"{"member_pubkey":"cc33","level":"full","effective_level":"none","monitoring_enabled":false}"#.utf8))
        }.withIdentity(try identity())
        let reply = try await client.getMyFamilyVisibility(member: "cc33")
        XCTAssertEqual(seenQuery, "member=cc33")
        XCTAssertEqual(reply.monitoringEnabled, false)
        XCTAssertEqual(reply.settings[0].effectiveLevel, .none)
    }

    /// Box `handle_get_users` omits null fields per row: a sparse
    /// row must degrade alone, never empty the whole list.
    func testGetUsersSkipsSparseRows() async throws {
        let client = stubClient { _ in
            (200, Data(#"{"users":[{"pubkey":"aa11","username":"Will","age":40},{"username":"Ghost"},{"pubkey":"bb22"}]}"#.utf8))
        }.withIdentity(try identity())
        let users = try await client.getUsers()
        XCTAssertEqual(users.map(\.pubkey), ["aa11", "bb22"])
        XCTAssertEqual(users[0].username, "Will")
        XCTAssertEqual(users[1].username, TinyWebHex.short("bb22"))
    }

    func testRecordDigestsRejectBadLengths() throws {
        XCTAssertThrowsError(try Digests.calendarEventDigest(event: CalendarEvent(
            eventId: Data(repeating: 1, count: 15), title: "", notes: "", location: "",
            startUnix: 0, endUnix: 0, timezone: "", allDay: false, rrule: "",
            createdBy: Data(repeating: 2, count: 32),
            actorMemberPubkey: Data(repeating: 3, count: 32),
            actorDevicePubkey: Data(repeating: 4, count: 32),
            createdAt: 0, updatedAt: 0, deleted: false, signature: Data()))) {
            XCTAssertEqual($0 as? DigestError, .invalidIdLength("event_id"))
        }
    }

    func testRefusedRoleChangeSurfacesServerMessageInPlainWords() async throws {
        let client = stubClient { _ in
            (403, Data(#"{"error":"Only the founder can make a super user"}"#.utf8))
        }.withIdentity(try identity())
        do {
            try await client.setFamilyRole(member: "cc33", role: .superUser)
            XCTFail("Expected the 403 to throw")
        } catch let error as TinyWebClientError {
            XCTAssertEqual(error.status, 403)
            XCTAssertEqual(
                FriendlyError.message(for: error),
                "Only the founder can make a super user")
        }
    }
}

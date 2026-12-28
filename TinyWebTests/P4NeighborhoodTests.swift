import XCTest
@testable import TinyWeb

/// Neighborhood P4 iOS slice: hosted `/d/<name>` bases carried
/// unchanged through enrollment, `household_name` display,
/// helper memberships (caption, no bedrooms), and membership
/// fields kept in decoding.
final class P4NeighborhoodTests: XCTestCase {

    override func setUp() {
        super.setUp()
        SodiumKit.initialize()
        TlsPinRejectionLog.shared.reset()
    }

    override func tearDown() {
        TlsPinRejectionLog.shared.reset()
        super.tearDown()
    }

    private func stubClient(
        base: String = "https://node-a.test/api",
        handler: @escaping (URLRequest) -> (status: Int, body: Data)
    ) -> TinyWebClient {
        TinyWebClient(
            configuration: TinyWebClientConfiguration(
                baseURL: URL(string: base)!, apiKey: "unit-test-key"),
            transport: { request in
                let reply = stubTurn.withLock { handler(request) }
                return (reply.body, HTTPURLResponse(
                    url: request.url!, statusCode: reply.status,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"])!)
            },
            now: { Date(timeIntervalSince1970: 1_700_000_000) })
    }

    // MARK: household_name contract

    func testFamilyConfigDecodesHouseholdNameExactly() throws {
        let config = try JSONDecoder().decode(FamilyConfig.self, from: Data(
            #"{"enabled_apps":["chat"],"household_name":"The Smiths"}"#.utf8))
        XCTAssertEqual(config.householdName, "The Smiths")
        XCTAssertEqual(config.trimmedHouseholdName, "The Smiths")
        let blank = try JSONDecoder().decode(FamilyConfig.self, from: Data(
            #"{"household_name":"  "}"#.utf8))
        XCTAssertNil(blank.trimmedHouseholdName)
        let absent = try JSONDecoder().decode(FamilyConfig.self, from: Data(
            #"{"enabled_apps":["chat"]}"#.utf8))
        XCTAssertNil(absent.householdName)
    }

    func testFamilyRecordHouseholdDisplayNameFallsBackToDisplayName() throws {
        let member = try SodiumKit.generateSignKeyPair()
        let device = try SodiumKit.generateSignKeyPair()
        let meta = EnrollmentMeta(
            displayName: "Will", deviceLabel: "Phone",
            memberPubkey: member.publicKey.twHex,
            devicePubkey: device.publicKey.twHex, phase: .enrolled)
        var record = FamilyRecord(nodeURLString: "https://box.test/api", meta: meta)
        XCTAssertEqual(record.householdDisplayName, "Will")
        record.householdName = "The Smiths"
        XCTAssertEqual(record.householdDisplayName, "The Smiths")
        // Legacy JSON without the new fields still decodes.
        let data = try JSONEncoder().encode(record)
        var fields = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: data) as? [String: Any])
        fields.removeValue(forKey: "householdName")
        fields.removeValue(forKey: "myMembershipKind")
        let decoded = try JSONDecoder().decode(
            FamilyRecord.self, from: JSONSerialization.data(withJSONObject: fields))
        XCTAssertNil(decoded.householdName)
        XCTAssertEqual(decoded.householdDisplayName, "Will")
    }

    // MARK: Hosted base

    func testHostedDatasetDetectionAndKindInference() {
        XCTAssertEqual(
            FamilyRecord.hostedDatasetName(forNodeURLString: "https://box.test/d/smiths"),
            "smiths")
        XCTAssertEqual(
            FamilyRecord.hostedDatasetName(forNodeURLString: "https://box.test/api/d/smiths"),
            "smiths")
        XCTAssertNil(FamilyRecord.hostedDatasetName(forNodeURLString: "https://box.test/api"))
        XCTAssertNil(FamilyRecord.hostedDatasetName(forNodeURLString: "https://box.test/d/"))
        XCTAssertEqual(
            FamilyRecord.kind(forNodeURL: URL(string: "https://box.test/d/smiths")!), .hosted)
        XCTAssertEqual(
            FamilyRecord.kind(forNodeURL: URL(string: "https://box.test/api")!), .home)
    }

    func testEntryCodeCarriesHostedBaseUnchanged() throws {
        let setup = EntryCode.setupString(nodeBase: "https://box.test/d/smiths")
        guard case .setup(let setupURL) = try EntryCode.parse(setup) else {
            return XCTFail("expected setup route")
        }
        XCTAssertEqual(setupURL.absoluteString, "https://box.test/d/smiths")
        let inviteId = String(repeating: "a", count: 32)
        let invite = EntryCode.inviteString(nodeBase: "https://box.test/d/smiths", inviteId: inviteId)
        guard case .invite(let inviteURL, let parsedId) = try EntryCode.parse(invite) else {
            return XCTFail("expected invite route")
        }
        XCTAssertEqual(inviteURL.absoluteString, "https://box.test/d/smiths")
        XCTAssertEqual(parsedId, inviteId)
    }

    func testClientRequestsKeepHostedPrefix() async throws {
        final class Seen: @unchecked Sendable { var urls: [String] = [] }
        let seen = Seen()
        let member = try SodiumKit.generateSignKeyPair()
        let device = try SodiumKit.generateSignKeyPair()
        let client = stubClient(base: "https://box.test/d/smiths") { request in
            seen.urls.append(request.url?.absoluteString ?? "")
            return (200, Data(#"{"enabled_apps":["chat"],"household_name":"The Smiths"}"#.utf8))
        }
        let signed = client.withIdentity(TinyWebIdentity(member: member, device: device))
        let config = try await signed.fetchFamilyConfig()
        XCTAssertEqual(config.trimmedHouseholdName, "The Smiths")
        XCTAssertEqual(seen.urls, ["https://box.test/d/smiths/household/config"])
    }

    // MARK: Membership fields are kept

    func testRolesKeepMembershipKindSponsorAndRemoteAdded() throws {
        let data = Data(#"{"members":[{"member_pubkey":"aa11","username":"Will","role":"user","membership_kind":"helper","sponsor":"bb22","remote_added":true,"remote_added_at":1700000000},{"member_pubkey":"cc33","username":"Jo","role":"fledgling","membership_kind":"resident","fledgling_sponsor_member_pubkey":"aa11","remote_added":false}]}"#.utf8)
        let reply = try JSONDecoder().decode(FamilyRolesResponse.self, from: data)
        XCTAssertEqual(reply.members.count, 2)
        let helper = reply.members[0]
        XCTAssertEqual(helper.membershipKind, "helper")
        XCTAssertTrue(helper.isHelper)
        XCTAssertEqual(helper.sponsor, "bb22")
        XCTAssertEqual(helper.remoteAdded, true)
        XCTAssertEqual(helper.remoteAddedAt, 1_700_000_000)
        let resident = reply.members[1]
        XCTAssertEqual(resident.membershipKind, "resident")
        XCTAssertFalse(resident.isHelper)
        XCTAssertEqual(resident.sponsor, "aa11")
        XCTAssertEqual(resident.remoteAdded, false)
        // Re-encoding keeps the fields on the wire.
        let encoded = try JSONEncoder().encode(helper)
        let fields = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(fields["membership_kind"] as? String, "helper")
        XCTAssertEqual(fields["sponsor"] as? String, "bb22")
        XCTAssertEqual(fields["remote_added"] as? Bool, true)
    }

    func testRedeemAndStatusKeepMembershipAndRemoteAdded() throws {
        let redeem = try JSONDecoder().decode(RemoteRedeemResult.self, from: Data(
            #"{"status":"ok","role":"user","membership_kind":"helper","sponsor":"bb22","household_id":"h1","remote_added":true,"remote_added_at":1700000000}"#.utf8))
        XCTAssertTrue(redeem.isHelperMembership)
        XCTAssertEqual(redeem.sponsor, "bb22")
        XCTAssertEqual(redeem.remote_added, true)
        XCTAssertEqual(redeem.remote_added_at, 1_700_000_000)
        let status = try JSONDecoder().decode(RemoteInviteStatus.self, from: Data(
            #"{"invite_id":"ab","role":"user","membership_kind":"helper","sponsor":"bb22","remote_added":true}"#.utf8))
        XCTAssertEqual(status.membership_kind, "helper")
        XCTAssertEqual(status.sponsor, "bb22")
        XCTAssertEqual(status.remote_added, true)
    }

    // MARK: AppModel flows

    @MainActor
    private func makeModel(
        familyStore: FamilyStore, manager: EnrollmentManager, client: TinyWebClient
    ) -> AppModel {
        AppModel(
            enrollmentManager: manager,
            groupSessions: GroupSessionManager(
                identityProvider: { try manager.identity() },
                stateFileURL: FileManager.default.temporaryDirectory
                    .appendingPathComponent("tw-p4-\(UUID().uuidString).json")),
            configuration: client.configuration,
            familyStore: familyStore)
    }

    private func boxClient(
        householdName: String? = "The Smiths", myKind: String? = nil, myPubkey: String = ""
    ) -> TinyWebClient {
        stubClient { request in
            let path = request.url?.path ?? ""
            if path.hasSuffix("/setup/founder") {
                guard let body = request.httpBody,
                      let fields = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                      let member = fields["member_pubkey"] as? String,
                      let device = fields["device_pubkey"] as? String else {
                    return (400, Data(#"{"error":"bad founder body"}"#.utf8))
                }
                return (200, Data("{\"member_pubkey\":\"\(member)\",\"device_pubkey\":\"\(device)\"}".utf8))
            }
            if path.hasSuffix("/household/config") {
                let name = householdName.map { ",\"household_name\":\"\($0)\"" } ?? ""
                return (200, Data("{\"enabled_apps\":[\"chat\"]\(name)}".utf8))
            }
            if path.hasSuffix("/family/roles") {
                let kind = myKind.map { ",\"membership_kind\":\"\($0)\",\"sponsor\":\"bb22\",\"remote_added\":true" } ?? ""
                return (200, Data("{\"members\":[{\"member_pubkey\":\"\(myPubkey)\",\"username\":\"Me\",\"role\":\"user\"\(kind)},{\"member_pubkey\":\"bb22\",\"username\":\"Bee\",\"role\":\"founder\"}]}".utf8))
            }
            if path.hasSuffix("/family/visibility") {
                return (200, Data(#"{"visibility":[],"monitoring_enabled":false}"#.utf8))
            }
            if path.hasSuffix("/family/monitoring") {
                return (200, Data(#"{"enabled":false}"#.utf8))
            }
            if path.hasSuffix("/users") {
                return (200, Data(#"{"users":[{"pubkey":"bb22","username":"Bee"}]}"#.utf8))
            }
            if path.hasSuffix("/messages/conversations") { return (200, Data()) }
            if path.hasSuffix("/groups") { return (200, Data(#"{"groups":[]}"#.utf8)) }
            if path.hasSuffix("/events") { return (200, Data(#"{"events":[]}"#.utf8)) }
            return (404, Data(#"{"error":"unexpected"}"#.utf8))
        }
    }

    @MainActor
    func testHostedFamilyAddedFromHostedBaseEnrollsAndWorks() async throws {
        let families = FamilyStore.inMemory(legacyStore: InMemoryEnrollmentStore())
        let client = boxClient()
        let manager = EnrollmentManager(
            store: InMemoryEnrollmentStore(), client: client, now: { 1_700_000_000 })
        let phone = PhoneModel(first: makeModel(familyStore: families, manager: manager, client: client))
        await phone.model.bootstrap()
        XCTAssertEqual(phone.model.shellRoute, .startGate)

        phone.model.joining.displayNameDraft = "Founder"
        phone.model.joining.handleScannedEntryCode(
            EntryCode.setupString(nodeBase: "https://box.test/d/smiths"))
        await phone.model.joining.submitScannedEntry()

        XCTAssertEqual(phone.model.families.count, 1)
        let record = try XCTUnwrap(phone.model.families.first)
        XCTAssertEqual(record.nodeURLString, "https://box.test/d/smiths")
        XCTAssertEqual(record.kind, .hosted)
        XCTAssertEqual(record.hostedDatasetName, "smiths")
        XCTAssertTrue(phone.model.isEnrolled)
        XCTAssertEqual(phone.model.shellRoute, .house)
        XCTAssertEqual(
            phone.model.signedClient?.configuration.baseURL?.absoluteString,
            "https://box.test/d/smiths")
        XCTAssertEqual(phone.model.familyConfig.trimmedHouseholdName, "The Smiths")
        XCTAssertEqual(families.record(id: record.id)?.householdName, "The Smiths")
        XCTAssertEqual(phone.model.householdDisplayName(for: record), "The Smiths")
    }

    @MainActor
    func testHelperMembershipShowsCaptionAndNoBedrooms() async throws {
        let families = FamilyStore.inMemory(legacyStore: nil)
        let member = try SodiumKit.generateSignKeyPair()
        let device = try SodiumKit.generateSignKeyPair()
        let meta = EnrollmentMeta(
            displayName: "Me", deviceLabel: "Phone",
            memberPubkey: member.publicKey.twHex,
            devicePubkey: device.publicKey.twHex, phase: .enrolled)
        let record = FamilyRecord(
            nodeURLString: "https://node-a.test/api", meta: meta,
            memberSeed: member.seed, deviceSeed: device.seed)
        _ = try families.addFamily(record)
        let client = boxClient(myKind: "helper", myPubkey: member.publicKey.twHex)
        let manager = EnrollmentManager(
            store: families.store(for: record.id), client: client, now: { 1_700_000_000 })
        let model = makeModel(familyStore: families, manager: manager, client: client)
        await model.bootstrap()
        await model.people.loadFamilyPermissions()

        XCTAssertTrue(model.isHelperMembership)
        XCTAssertEqual(model.helperMembershipCaption, "You help run this family")
        XCTAssertFalse(model.showsBedroomRooms)
        XCTAssertTrue(model.houseLayout.bedrooms.isEmpty)
        XCTAssertEqual(model.myFamilyMemberRole?.sponsor, "bb22")
        XCTAssertEqual(model.myFamilyMemberRole?.remoteAdded, true)
        XCTAssertEqual(families.record(id: record.id)?.myMembershipKind, "helper")
        XCTAssertEqual(record.membershipCaption, nil)
        XCTAssertEqual(
            families.record(id: record.id)?.membershipCaption, "You help run this family")
    }

    @MainActor
    func testResidentMembershipKeepsBedrooms() async throws {
        let families = FamilyStore.inMemory(legacyStore: nil)
        let member = try SodiumKit.generateSignKeyPair()
        let device = try SodiumKit.generateSignKeyPair()
        let meta = EnrollmentMeta(
            displayName: "Me", deviceLabel: "Phone",
            memberPubkey: member.publicKey.twHex,
            devicePubkey: device.publicKey.twHex, phase: .enrolled)
        let record = FamilyRecord(
            nodeURLString: "https://node-a.test/api", meta: meta,
            memberSeed: member.seed, deviceSeed: device.seed)
        _ = try families.addFamily(record)
        let client = boxClient(myKind: "resident", myPubkey: member.publicKey.twHex)
        let manager = EnrollmentManager(
            store: families.store(for: record.id), client: client, now: { 1_700_000_000 })
        let model = makeModel(familyStore: families, manager: manager, client: client)
        await model.bootstrap()
        await model.people.loadFamilyPermissions()

        XCTAssertFalse(model.isHelperMembership)
        XCTAssertNil(model.helperMembershipCaption)
        XCTAssertTrue(model.showsBedroomRooms)
        XCTAssertEqual(model.houseLayout.bedrooms.map(\.pubkeyHex), ["bb22"])
    }

    func testHouseLayoutWithoutBedroomsKeepsBulletin() {
        let users = [NodeUser(pubkey: "aa", username: "Ay"),
                     NodeUser(pubkey: "bb", username: "Bee")]
        let layout = HouseViewModel.layout(
            users: users, groups: [], conversations: [],
            myPubkeyHex: "aa", includeBedrooms: false)
        XCTAssertTrue(layout.bedrooms.isEmpty)
        let withRooms = HouseViewModel.layout(
            users: users, groups: [], conversations: [], myPubkeyHex: "aa")
        XCTAssertEqual(withRooms.bedrooms.map(\.pubkeyHex), ["bb"])
    }
}


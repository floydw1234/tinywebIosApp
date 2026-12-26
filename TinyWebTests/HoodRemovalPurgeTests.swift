import XCTest
@testable import TinyWeb

/// A neighborhood the family is no longer in leaves the phone when the
/// family's own box says so, and founding is unblocked afterwards —
/// without deleting the family enrollment.
final class HoodRemovalPurgeTests: XCTestCase {
    /// The phone holds its family; a neighborhood only looks at it.
    private var kept: AppModel?
    override func tearDown() { kept = nil }

    override func setUp() { super.setUp(); SodiumKit.initialize() }

    private static let listed = #"{"neighborhoods":[{"dataset":"hood","name":"Maple Street","status":"active"}]}"#
    private static let none = #"{"neighborhoods":[]}"#

    private final class Capture {
        var membersJSON = #"{"members":[]}"#
        var clanJSON = #"{"clan_config":null,"members":[]}"#
        var visitsJSON = #"{"visits":[]}"#
        /// What the family's own box says it is in.
        var listJSON = HoodRemovalPurgeTests.listed
        /// The family's `/family/roles` reply, given this phone's key;
        /// nil = this phone is the founder.
        var rolesJSON: ((String) -> String)?
        /// The last knock body the phone sent, if any.
        var knockBody: [String: Any]?
        /// The query of the last "knocks at my door" request, if any.
        var visitsQuery: String?
    }

    private func rowJSON(_ founder: String, name: String, nf: String, status: String) -> String {
        #"{"household_founder_pubkey":"\#(founder)","household_name":"\#(name)","neighborhood_founder_pubkey":"\#(nf)","status":"\#(status)","admitted_at":1,"admit_signature":"aa"}"#
    }

    /// A phone with a home family and a neighborhood membership,
    /// with the neighborhood view open against the hood dataset.
    @MainActor
    private func makeModel(capture: Capture) async throws -> (model: AppModel, myHex: String, clanId: String, homeId: String) {
        let member = try SodiumKit.generateSignKeyPair()
        let device = try SodiumKit.generateSignKeyPair()
        let myHex = member.publicKey.twHex
        let client = TinyWebClient(
            configuration: TinyWebClientConfiguration(
                baseURL: URL(string: "https://hood.test/api")!, apiKey: "k"),
            transport: { request in
                let path = request.url?.path ?? ""
                let reply: (status: Int, body: Data)
                if path.hasSuffix("/family/neighborhoods") {
                    reply = (200, Data(capture.listJSON.utf8))
                } else if path.hasSuffix("/neighborhood/members") {
                    reply = (200, Data(capture.membersJSON.utf8))
                } else if path.hasSuffix("/neighborhood/clan") {
                    reply = (200, Data(capture.clanJSON.utf8))
                } else if path.hasSuffix("/neighborhood/visit/knock") {
                    capture.knockBody = request.httpBody
                        .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
                    reply = (200, Data(#"{"visit_id":"v1","visitor_member_pubkey":"aa","visitor_household_founder_pubkey":"bb","host_household_founder_pubkey":"cc","status":"pending","knocked_at":1,"knock_signature":"ss"}"#.utf8))
                } else if path.hasSuffix("/neighborhood/visits") {
                    capture.visitsQuery = request.url?.query
                    reply = (200, Data(capture.visitsJSON.utf8))
                } else if path.hasSuffix("/d/hood/family/roles") {
                    // As the box answers: a neighborhood dataset has no users
                    // of its own, so its roles list is empty.
                    reply = (200, Data(#"{"members":[],"residents":[]}"#.utf8))
                } else if path.hasSuffix("/family/roles") {
                    reply = (200, Data((capture.rolesJSON?(myHex) ?? "{\"members\":[{\"member_pubkey\":\"\(myHex)\",\"username\":\"Me\",\"role\":\"founder\",\"membership_kind\":\"resident\"}]}").utf8))
                } else if path.hasSuffix("/family/visibility") {
                    reply = (200, Data(#"{"visibility":[],"monitoring_enabled":false}"#.utf8))
                } else if path.hasSuffix("/family/monitoring") {
                    reply = (200, Data(#"{"enabled":false}"#.utf8))
                } else if path.hasSuffix("/household/config") {
                    reply = (200, Data(#"{"household_name":"Mine"}"#.utf8))
                } else {
                    reply = (404, Data(#"{"error":"unexpected"}"#.utf8))
                }
                return (reply.body, HTTPURLResponse(
                    url: request.url!, statusCode: reply.status,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"])!)
            },
            now: { Date(timeIntervalSince1970: 1_700_000_000) })
        let families = FamilyStore.inMemory(legacyStore: nil)
        let meta = EnrollmentMeta(
            displayName: "Me", deviceLabel: "Phone",
            memberPubkey: myHex, devicePubkey: device.publicKey.twHex,
            phase: .enrolled)
        let membership = NeighborhoodMembership(
            hoodBaseURLString: "https://hood.test/api/d/hood",
            neighborhoodName: "Maple Street")
        let home = FamilyRecord(
            nodeURLString: "https://hood.test/api", meta: meta,
            memberSeed: member.seed, deviceSeed: device.seed, kind: .home,
            neighborhoodMemberships: [membership])
        _ = try families.addFamily(home)
        let manager = EnrollmentManager(
            store: families.store(for: home.id), client: client, now: { 1_700_000_000 })
        let model = AppModel(
            enrollmentManager: manager,
            groupSessions: GroupSessionManager(
                identityProvider: { try manager.identity() },
                stateFileURL: FileManager.default.temporaryDirectory
                    .appendingPathComponent("tw-purge-\(UUID().uuidString).json")),
            configuration: client.configuration,
            familyStore: families)
        await model.bootstrap()
        await model.people.loadFamilyPermissions()
        _ = try XCTUnwrap(hoodModel(model))
        kept = model
        return (model, myHex, home.id, home.id)
    }

    @MainActor
    private func hoodModel(_ model: AppModel) -> AppModel? {
        model.neighborhoodModel(hoodBaseURLString: "https://hood.test/api/d/hood")
    }

    @MainActor
    private func assertFamilyIntactAfterNeighborhoodCleared(
        _ model: AppModel, familyId: String, file: StaticString = #filePath, line: UInt = #line
    ) {
        let record = model.familyStore.record(id: familyId)
        XCTAssertNotNil(record, file: file, line: line)
        XCTAssertFalse(record?.isClan ?? true, file: file, line: line)
        XCTAssertEqual(model.activeFamilyId, familyId, file: file, line: line)
        XCTAssertTrue(model.isEnrolled, file: file, line: line)
        XCTAssertNotNil(model.signedClient, file: file, line: line)
        XCTAssertNil(hoodModel(model), file: file, line: line)
        XCTAssertFalse(model.families.contains(where: \.isClan), file: file, line: line)
        XCTAssertNil(model.hood, "a family holds no neighborhood state", file: file, line: line)
        XCTAssertEqual(model.myFamilyRole, .founder, file: file, line: line)
        XCTAssertNotNil(model.frontDoor.foundingNotice, file: file, line: line)
    }

    /// Legacy clan-only record migrates to a home record plus
    /// membership on bootstrap; losing it keeps that one family.
    @MainActor
    func testLosingTheNeighborhoodKeepsSingleFamilyRecord() async throws {
        var list = Self.listed
        let member = try SodiumKit.generateSignKeyPair()
        let device = try SodiumKit.generateSignKeyPair()
        let myHex = member.publicKey.twHex
        let client = TinyWebClient(
            configuration: TinyWebClientConfiguration(
                baseURL: URL(string: "https://hood.test/api")!, apiKey: "k"),
            transport: { request in
                let path = request.url?.path ?? ""
                let reply: (status: Int, body: Data)
                if path.hasSuffix("/family/roles") {
                    reply = (200, Data("{\"members\":[{\"member_pubkey\":\"\(myHex)\",\"username\":\"Me\",\"role\":\"founder\",\"membership_kind\":\"resident\"}]}".utf8))
                } else if path.hasSuffix("/family/neighborhoods") {
                    reply = (200, Data(list.utf8))
                } else if path.hasSuffix("/neighborhood/members") {
                    reply = (200, Data(#"{"members":[]}"#.utf8))
                } else if path.hasSuffix("/neighborhood/clan") {
                    reply = (200, Data(#"{"clan_config":null,"members":[]}"#.utf8))
                } else if path.hasSuffix("/family/visibility") {
                    reply = (200, Data(#"{"visibility":[],"monitoring_enabled":false}"#.utf8))
                } else if path.hasSuffix("/family/monitoring") {
                    reply = (200, Data(#"{"enabled":false}"#.utf8))
                } else if path.hasSuffix("/household/config") {
                    reply = (200, Data(#"{"household_name":"Floyd Dev"}"#.utf8))
                } else {
                    reply = (404, Data(#"{"error":"unexpected"}"#.utf8))
                }
                return (reply.body, HTTPURLResponse(
                    url: request.url!, statusCode: reply.status,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"])!)
            },
            now: { Date(timeIntervalSince1970: 1_700_000_000) })
        let families = FamilyStore.inMemory(legacyStore: nil)
        let meta = EnrollmentMeta(
            displayName: "Me", deviceLabel: "Phone",
            memberPubkey: myHex, devicePubkey: device.publicKey.twHex,
            phase: .enrolled)
        let clan = FamilyRecord(
            nodeURLString: "https://hood.test/api/d/hood", meta: meta,
            memberSeed: member.seed, deviceSeed: device.seed, kind: .clan)
        _ = try families.addFamily(clan)
        let manager = EnrollmentManager(
            store: families.store(for: clan.id), client: client, now: { 1_700_000_000 })
        let model = AppModel(
            enrollmentManager: manager,
            groupSessions: GroupSessionManager(
                identityProvider: { try manager.identity() },
                stateFileURL: FileManager.default.temporaryDirectory
                    .appendingPathComponent("tw-purge-single-\(UUID().uuidString).json")),
            configuration: client.configuration,
            familyStore: families)
        await model.bootstrap()
        await model.people.loadFamilyPermissions()
        let homeId = try XCTUnwrap(model.families.first?.id)
        XCTAssertEqual(model.families.count, 1)
        XCTAssertFalse(model.families.contains(where: \.isClan))
        XCTAssertTrue(model.hasNeighborhoodMembership)
        let membership = try XCTUnwrap(model.activeFamilyNeighborhoodMemberships.first)
        XCTAssertEqual(membership.hoodBaseURLString, "https://hood.test/api/d/hood")

        list = Self.none
        await hoodModel(model)?.hood?.loadNeighborhoodMembers()

        XCTAssertEqual(model.families.count, 1)
        assertFamilyIntactAfterNeighborhoodCleared(model, familyId: homeId)
        XCTAssertEqual(
            model.familyStore.record(id: homeId)?.nodeURLString,
            "https://hood.test/api")
    }

    /// A neighborhood's lists that leave this family out are a reason to
    /// ask, not the answer: while the family's box lists it, it stays.
    @MainActor
    func testNeighborhoodStaysWhileTheFamilysBoxListsIt() async throws {
        let capture = Capture()
        let otherHex = String(repeating: "b", count: 64)
        capture.membersJSON = "{\"members\":[\(rowJSON(otherHex, name: "Others", nf: otherHex, status: "active"))]}"
        capture.clanJSON = clanJSON(founder: otherHex)
        let (model, _, _, _) = try await makeModel(capture: capture)

        let hood = try XCTUnwrap(hoodModel(model)?.hood)
        await hood.loadNeighborhoodMembers()
        XCTAssertTrue(model.hasNeighborhoodMembership)
        XCTAssertNil(model.frontDoor.foundingNotice)
        XCTAssertEqual(hood.neighborhoodMembers.map(\.household_name), ["Others"])

        // A box that cannot say takes nothing away either.
        capture.listJSON = "{}"
        await hood.loadNeighborhoodMembers()
        XCTAssertTrue(model.hasNeighborhoodMembership)
        XCTAssertNotNil(hood.neighborhoodMembersError)
    }

    @MainActor
    func testReconcileClearsNeighborhoodWhenBoxReportsNoNeighborhood() async throws {
        let capture = Capture()
        capture.membersJSON = #"{"members":[]}"#
        capture.clanJSON = #"{"clan_config":null,"members":[]}"#
        let (model, _, clanId, _) = try await makeModel(capture: capture)
        XCTAssertEqual(hoodModel(model)?.isClanFamily, true)
        capture.listJSON = Self.none

        await hoodModel(model)?.hood?.loadNeighborhoodMembers()

        assertFamilyIntactAfterNeighborhoodCleared(model, familyId: clanId)
        let notice = try XCTUnwrap(model.frontDoor.foundingNotice,
                                   "reconcile must leave a plain-language notice, not vanish silently")
        XCTAssertTrue(notice.contains("no longer in that neighborhood"))
        XCTAssertFalse(notice.lowercased().contains("clan"),
                       "user-facing copy never says clan")
    }

    @MainActor
    func testReconcileClearsNeighborhoodWhenThisFamilyIsNotAMember() async throws {
        let capture = Capture()
        let otherHex = String(repeating: "b", count: 64)
        let (model, myHex, clanId, _) = try await makeModel(capture: capture)
        capture.membersJSON = "{\"members\":[\(rowJSON(otherHex, name: "Others", nf: otherHex, status: "active"))]}"
        capture.clanJSON = "{\"clan_config\":{\"neighborhood_name\":\"Maple Street\",\"neighborhood_founder_pubkey\":\"\(otherHex)\",\"neighborhood_id\":\"4444444444444444444444444444444444444444444444444444444444444444\",\"founded_at\":1,\"signature\":\"sig\"},\"members\":[]}"
        XCTAssertNotEqual(myHex, otherHex)
        capture.listJSON = Self.none

        await hoodModel(model)?.hood?.loadNeighborhoodMembers()

        assertFamilyIntactAfterNeighborhoodCleared(model, familyId: clanId)
    }

    @MainActor
    func testReconcileKeepsRecordWhenBoxReportsActiveMembership() async throws {
        let capture = Capture()
        let (model, myHex, clanId, _) = try await makeModel(capture: capture)
        capture.membersJSON = "{\"members\":[\(rowJSON(myHex, name: "Mine", nf: myHex, status: "active"))]}"
        capture.clanJSON = "{\"clan_config\":{\"neighborhood_name\":\"Maple Street\",\"neighborhood_founder_pubkey\":\"\(myHex)\",\"neighborhood_id\":\"4444444444444444444444444444444444444444444444444444444444444444\",\"founded_at\":1,\"signature\":\"sig\"},\"members\":[]}"

        await hoodModel(model)?.hood?.loadNeighborhoodMembers()

        XCTAssertTrue(model.hasNeighborhoodMembership,
                      "a healthy neighborhood is never reconciled away")
        XCTAssertFalse(model.families.contains(where: \.isClan))
        XCTAssertEqual(hoodModel(model)?.hood?.neighborhoodName, "Maple Street")
        XCTAssertEqual(hoodModel(model)?.hood?.neighborhoodMembers.count, 1)
    }

    private func clanJSON(founder: String) -> String {
        "{\"clan_config\":{\"neighborhood_name\":\"Maple Street\",\"neighborhood_founder_pubkey\":\"\(founder)\",\"neighborhood_id\":\"4444444444444444444444444444444444444444444444444444444444444444\",\"founded_at\":1,\"signature\":\"sig\"},\"members\":[]}"
    }

    /// `/family/roles` with `founder` as founder and this phone as a
    /// plain member: a non-founder phone in a member family.
    private func rolesWithFounder(_ founder: String) -> (String) -> String {
        { me in
            "{\"members\":[{\"member_pubkey\":\"\(founder)\",\"username\":\"Dad\",\"role\":\"founder\",\"membership_kind\":\"resident\"},{\"member_pubkey\":\"\(me)\",\"username\":\"Me\",\"role\":\"user\",\"membership_kind\":\"resident\"}]}"
        }
    }

    /// A parent (not the founder) of a member family keeps the
    /// neighborhood: the box lists families by founder key, so the
    /// reconcile must look for the family founder, not this phone.
    @MainActor
    func testReconcileKeepsNeighborhoodForNonFounderPhoneOfAMemberFamily() async throws {
        let capture = Capture()
        let founderHex = String(repeating: "d", count: 64)
        capture.rolesJSON = rolesWithFounder(founderHex)
        let (model, myHex, _, _) = try await makeModel(capture: capture)
        XCTAssertNotEqual(myHex, founderHex)
        XCTAssertNotEqual(model.myFamilyRole, .founder)
        XCTAssertEqual(model.familyFounderPubkeyHex, founderHex)
        capture.membersJSON = "{\"members\":[\(rowJSON(founderHex, name: "Mine", nf: founderHex, status: "active"))]}"
        capture.clanJSON = clanJSON(founder: founderHex)

        let hood = try XCTUnwrap(hoodModel(model)?.hood)
        XCTAssertEqual(hoodModel(model)?.familyFounderPubkeyHex, founderHex,
                       "a neighborhood model reads the family's founder, not its own dataset's roles")
        await hood.loadNeighborhoodMembers()

        XCTAssertTrue(model.hasNeighborhoodMembership,
                      "a member family's non-founder phone must keep its neighborhood")
        XCTAssertNil(model.frontDoor.foundingNotice)
        XCTAssertEqual(hoodModel(model)?.hood?.neighborhoodMembers.count, 1)
    }

    /// A non-founder phone still drops a neighborhood its family was
    /// really removed from.
    @MainActor
    func testReconcileClearsNeighborhoodForNonFounderPhoneWhenFamilyRemoved() async throws {
        let capture = Capture()
        let founderHex = String(repeating: "d", count: 64)
        let otherHex = String(repeating: "b", count: 64)
        capture.rolesJSON = rolesWithFounder(founderHex)
        let (model, _, homeId, _) = try await makeModel(capture: capture)
        capture.membersJSON = "{\"members\":[\(rowJSON(otherHex, name: "Others", nf: otherHex, status: "active")),\(rowJSON(founderHex, name: "Mine", nf: otherHex, status: "removed"))]}"
        capture.clanJSON = clanJSON(founder: otherHex)
        capture.listJSON = Self.none

        await hoodModel(model)?.hood?.loadNeighborhoodMembers()

        XCTAssertFalse(model.hasNeighborhoodMembership)
        XCTAssertNil(hoodModel(model))
        XCTAssertNotNil(model.familyStore.record(id: homeId), "the family itself stays")
        XCTAssertNotNil(model.frontDoor.foundingNotice)
    }

    /// With the family's founder unknown (no founder in the family
    /// list), the reconcile never guesses and never drops anything.
    @MainActor
    func testReconcileLeavesNeighborhoodAloneWhenFamilyFounderUnknown() async throws {
        let capture = Capture()
        capture.rolesJSON = { me in
            "{\"members\":[{\"member_pubkey\":\"\(me)\",\"username\":\"Me\",\"role\":\"user\",\"membership_kind\":\"resident\"}]}"
        }
        let (model, _, _, _) = try await makeModel(capture: capture)
        XCTAssertNil(model.familyFounderPubkeyHex)
        capture.membersJSON = #"{"members":[]}"#
        capture.clanJSON = #"{"clan_config":null,"members":[]}"#

        await hoodModel(model)?.hood?.loadNeighborhoodMembers()

        XCTAssertTrue(model.hasNeighborhoodMembership,
                      "an unknown founder is not proof the neighborhood is gone")
        XCTAssertNil(model.frontDoor.foundingNotice)
    }

    // MARK: - Knocks name the family by its founder

    /// A parent (not the founder) knocks on another family's door: the
    /// knock names the parent's own family by its founder's key, and the
    /// street marks the parent's family house as theirs.
    @MainActor
    func testNonFounderKnockNamesTheFamilyFounder() async throws {
        let capture = Capture()
        let founderHex = String(repeating: "d", count: 64)
        let hostHex = String(repeating: "e", count: 64)
        capture.rolesJSON = rolesWithFounder(founderHex)
        let (model, myHex, _, _) = try await makeModel(capture: capture)
        capture.membersJSON = "{\"members\":[\(rowJSON(founderHex, name: "Mine", nf: founderHex, status: "active")),\(rowJSON(hostHex, name: "Hosts", nf: founderHex, status: "active"))]}"
        capture.clanJSON = clanJSON(founder: founderHex)
        let hood = try XCTUnwrap(hoodModel(model)?.hood)
        let hoodPeople = try XCTUnwrap(hoodModel(model)).people
        await hoodPeople.loadFamilyPermissions()
        XCTAssertTrue(hoodPeople.familyRoles.isEmpty, "the neighborhood dataset has no roles of its own")
        await hood.loadNeighborhoodMembers()

        XCTAssertEqual(hood.streetHouses.first { $0.householdFounderPubkey == founderHex }?.isYours, true,
                       "a parent's family house is theirs")
        XCTAssertEqual(hood.streetHouses.first { $0.householdFounderPubkey == hostHex }?.isVisitable, true)
        XCTAssertEqual(hood.streetHouses.first { $0.householdFounderPubkey == founderHex }?.isVisitable, false,
                       "nobody knocks on their own family's door")

        await hood.knockOnHouse(hostHouseholdFounderHex: hostHex)

        let body = try XCTUnwrap(capture.knockBody, "the knock was sent")
        XCTAssertEqual(body["visitor_household_founder_pubkey"] as? String, founderHex,
                       "the knock names the family by its founder, never this phone")
        XCTAssertEqual(body["visitor_member_pubkey"] as? String, myHex)
        XCTAssertEqual(body["host_household_founder_pubkey"] as? String, hostHex)
        XCTAssertNil(hood.streetVisitError)
    }

    /// The founder's own knock still names the founder.
    @MainActor
    func testFounderKnockNamesTheFounder() async throws {
        let capture = Capture()
        let hostHex = String(repeating: "e", count: 64)
        let (model, myHex, _, _) = try await makeModel(capture: capture)
        capture.membersJSON = "{\"members\":[\(rowJSON(myHex, name: "Mine", nf: myHex, status: "active")),\(rowJSON(hostHex, name: "Hosts", nf: myHex, status: "active"))]}"
        capture.clanJSON = clanJSON(founder: myHex)
        let hood = try XCTUnwrap(hoodModel(model)?.hood)
        await hood.loadNeighborhoodMembers()
        XCTAssertEqual(hood.streetHouses.first { $0.householdFounderPubkey == myHex }?.isYours, true)

        await hood.knockOnHouse(hostHouseholdFounderHex: hostHex)

        let body = try XCTUnwrap(capture.knockBody)
        XCTAssertEqual(body["visitor_household_founder_pubkey"] as? String, myHex)
        XCTAssertEqual(body["visitor_member_pubkey"] as? String, myHex)
    }

    /// With the family founder unknown, no knock goes out and the
    /// person is told why: never this phone's key in the founder's place.
    @MainActor
    func testKnockWithFamilyFounderUnknownSendsNothing() async throws {
        let capture = Capture()
        let hostHex = String(repeating: "e", count: 64)
        capture.rolesJSON = { me in
            "{\"members\":[{\"member_pubkey\":\"\(me)\",\"username\":\"Me\",\"role\":\"user\",\"membership_kind\":\"resident\"}]}"
        }
        let (model, _, _, _) = try await makeModel(capture: capture)
        XCTAssertNil(model.familyFounderPubkeyHex)
        let hood = try XCTUnwrap(hoodModel(model)?.hood)

        await hood.knockOnHouse(hostHouseholdFounderHex: hostHex)

        XCTAssertNil(capture.knockBody, "no knock may be sent without the family's founder")
        XCTAssertEqual(hood.streetVisitError, NeighborhoodModel.familyNotLoadedForKnock)
    }

    // MARK: - What this person may do here is the box's to say

    private func visitJSON(_ id: String, canDecide: Bool) -> String {
        "{\"visit_id\":\"\(id)\",\"visitor_member_pubkey\":\"aa\",\"visitor_household_founder_pubkey\":\"bb\",\"host_household_founder_pubkey\":\"cc\",\"status\":\"pending\",\"knocked_at\":1,\"knock_signature\":\"ss\",\"capabilities\":{\"can_decide\":\(canDecide),\"can_end\":false}}"
    }

    /// A plain member the box says yes to gets every control; their
    /// role is not consulted.
    @MainActor
    func testNeighborhoodControlsFollowTheBoxNotTheRole() async throws {
        let capture = Capture()
        let founderHex = String(repeating: "d", count: 64)
        capture.rolesJSON = rolesWithFounder(founderHex)
        let (model, _, _, _) = try await makeModel(capture: capture)
        let row = rowJSON(founderHex, name: "Mine", nf: founderHex, status: "active").dropLast()
        capture.membersJSON = "{\"capabilities\":{\"can_approve_families\":true},\"members\":[\(row),\"capabilities\":{\"can_remove\":true,\"can_withdraw\":true}}]}"
        capture.clanJSON = clanJSON(founder: founderHex)
        capture.visitsJSON = "{\"visits\":[\(visitJSON("v1", canDecide: true)),\(visitJSON("v2", canDecide: false))]}"
        let hood = try XCTUnwrap(hoodModel(model)?.hood)
        await hood.loadNeighborhoodMembers()

        XCTAssertEqual(hoodModel(model)?.myFamilyRole, .user)
        XCTAssertTrue(hood.neighborhoodCan.may(.approveFamilies))
        XCTAssertTrue(hood.canWithdrawFromNeighborhood)
        XCTAssertEqual(hood.neighborhoodMembers.first?.may(.remove), true)
        XCTAssertEqual(capture.visitsQuery, "host_household_founder_pubkey=\(founderHex)",
                       "the door list is the family's, by its founder")
        XCTAssertEqual(hood.hostPendingVisits.map(\.visit_id), ["v1"], "only knocks this person may answer")
    }

    /// The family's founder, on a box that says nothing, gets nothing.
    @MainActor
    func testFounderWithoutAYesFromTheBoxGetsNoControls() async throws {
        let capture = Capture()
        let (model, myHex, _, _) = try await makeModel(capture: capture)
        capture.membersJSON = "{\"members\":[\(rowJSON(myHex, name: "Mine", nf: myHex, status: "active"))]}"
        capture.clanJSON = clanJSON(founder: myHex)
        capture.visitsJSON = "{\"visits\":[\(visitJSON("v1", canDecide: false))]}"
        let hood = try XCTUnwrap(hoodModel(model)?.hood)
        await hood.loadNeighborhoodMembers()

        XCTAssertEqual(hoodModel(model)?.myFamilyRole, .founder)
        XCTAssertEqual(hood.neighborhoodCan, .nothing)
        XCTAssertFalse(hood.canWithdrawFromNeighborhood)
        XCTAssertTrue(hood.hostPendingVisits.isEmpty)
    }

    func testStaleCheckIgnoresUnknownIdentityAndRemovedRows() {
        let me = String(repeating: "a", count: 64)
        let config = ClanConfig(
            neighborhood_name: "Maple Street", neighborhood_founder_pubkey: me,
            neighborhood_id: String(repeating: "4", count: 64),
            founded_at: 1, signature: "sig")
        let removed = NeighborhoodMemberRow(
            household_founder_pubkey: me, household_name: "Mine",
            neighborhood_founder_pubkey: me, status: "removed",
            admitted_at: 1, admit_signature: "aa",
            accepted_at: nil, accept_signature: nil,
            removed_at: 2, removed_signature: "bb")
        XCTAssertTrue(NeighborhoodStaleCheck.isGone(
            clanConfig: nil, members: [], myHouseholdFounderPubkey: me))
        XCTAssertTrue(NeighborhoodStaleCheck.isGone(
            clanConfig: config, members: [removed], myHouseholdFounderPubkey: me))
        XCTAssertFalse(NeighborhoodStaleCheck.isGone(
            clanConfig: nil, members: [], myHouseholdFounderPubkey: nil),
            "without a known identity the check must stay its hand")
        XCTAssertFalse(NeighborhoodStaleCheck.isGone(
            clanConfig: config, members: [], myHouseholdFounderPubkey: me),
            "an empty roster while the box still reports a neighborhood is not proof of removal (mid-founding lag)")
    }
}
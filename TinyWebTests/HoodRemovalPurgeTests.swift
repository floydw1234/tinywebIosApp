import XCTest
@testable import TinyWeb

/// Hood-removal purge: local forget, reconcile, and best-effort
/// server call. The phone must be able to drop a neighborhood the
/// box has lost, with no server round-trip, and founding must be
/// unblocked afterwards — without deleting the family enrollment.
final class HoodRemovalPurgeTests: XCTestCase {
    override func setUp() { super.setUp(); SodiumKit.initialize() }

    private final class Capture {
        var membersJSON = #"{"members":[]}"#
        var clanJSON = #"{"clan_config":null,"members":[]}"#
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
                if path.hasSuffix("/neighborhood/members") {
                    reply = (200, Data(capture.membersJSON.utf8))
                } else if path.hasSuffix("/neighborhood/clan") {
                    reply = (200, Data(capture.clanJSON.utf8))
                } else if path.hasSuffix("/neighborhood/visit/knock") {
                    capture.knockBody = request.httpBody
                        .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
                    reply = (200, Data(#"{"visit_id":"v1","visitor_member_pubkey":"aa","visitor_household_founder_pubkey":"bb","host_household_founder_pubkey":"cc","status":"pending","knocked_at":1,"knock_signature":"ss"}"#.utf8))
                } else if path.hasSuffix("/neighborhood/visits") {
                    capture.visitsQuery = request.url?.query
                    reply = (200, Data(#"{"visits":[]}"#.utf8))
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
        await model.loadFamilyPermissions()
        _ = try XCTUnwrap(hoodModel(model))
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
        XCTAssertTrue(model.neighborhoodMembers.isEmpty, file: file, line: line)
        XCTAssertNil(model.cachedClanConfig, file: file, line: line)
        XCTAssertNil(model.neighborhoodName, file: file, line: line)
        XCTAssertTrue(model.isFamilyFounder, file: file, line: line)
        XCTAssertNotNil(model.foundingNotice, file: file, line: line)
    }

    /// Legacy clan-only record migrates to a home record plus
    /// membership on bootstrap; local forget keeps that one family.
    @MainActor
    func testLocalForgetKeepsSingleNeighborhoodFamilyRecord() async throws {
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
        await model.loadFamilyPermissions()
        let homeId = try XCTUnwrap(model.families.first?.id)
        XCTAssertEqual(model.families.count, 1)
        XCTAssertFalse(model.families.contains(where: \.isClan))
        XCTAssertTrue(model.hasNeighborhoodMembership)
        let membership = try XCTUnwrap(model.activeFamilyNeighborhoodMemberships.first)
        XCTAssertEqual(membership.hoodBaseURLString, "https://hood.test/api/d/hood")

        await hoodModel(model)?.forgetNeighborhoodLocally(serverCall: {})

        XCTAssertEqual(model.families.count, 1)
        assertFamilyIntactAfterNeighborhoodCleared(model, familyId: homeId)
        XCTAssertEqual(
            model.familyStore.record(id: homeId)?.nodeURLString,
            "https://hood.test/api")
    }

    @MainActor
    func testLocalForgetClearsNeighborhoodAndUnblocksFounding() async throws {
        let capture = Capture()
        let (model, _, clanId, _) = try await makeModel(capture: capture)
        XCTAssertEqual(hoodModel(model)?.isClanFamily, true)
        XCTAssertEqual(hoodModel(model)?.canForgetNeighborhoodLocally, true)
        XCTAssertFalse(model.families.contains(where: \.isClan))

        await hoodModel(model)?.forgetNeighborhoodLocally(serverCall: {})

        assertFamilyIntactAfterNeighborhoodCleared(model, familyId: clanId)
    }

    @MainActor
    func testLocalForgetSucceedsWhileServerCallFails() async throws {
        let capture = Capture()
        let (model, _, clanId, _) = try await makeModel(capture: capture)
        var serverCallRan = false
        var neighborhoodAlreadyClearedAtServerCall = false

        await hoodModel(model)?.forgetNeighborhoodLocally(serverCall: {
            serverCallRan = true
            neighborhoodAlreadyClearedAtServerCall = !model.hasNeighborhoodMembership
            throw NSError(domain: "HoodRemovalPurgeTests", code: 1)
        })

        XCTAssertTrue(serverCallRan, "the best-effort server call fires after the local clear")
        XCTAssertTrue(neighborhoodAlreadyClearedAtServerCall,
                      "the local clear happens before the server call")
        assertFamilyIntactAfterNeighborhoodCleared(model, familyId: clanId)
        XCTAssertNil(model.neighborhoodMembersError)
    }

    @MainActor
    func testReconcileClearsNeighborhoodWhenBoxReportsNoNeighborhood() async throws {
        let capture = Capture()
        capture.membersJSON = #"{"members":[]}"#
        capture.clanJSON = #"{"clan_config":null,"members":[]}"#
        let (model, _, clanId, _) = try await makeModel(capture: capture)
        XCTAssertEqual(hoodModel(model)?.isClanFamily, true)

        await hoodModel(model)?.loadNeighborhoodMembers()

        assertFamilyIntactAfterNeighborhoodCleared(model, familyId: clanId)
        let notice = try XCTUnwrap(model.foundingNotice,
                                   "reconcile must leave a plain-language notice, not vanish silently")
        XCTAssertTrue(notice.contains("no longer on your box"))
        XCTAssertFalse(notice.lowercased().contains("clan"),
                       "user-facing copy never says clan")
    }

    @MainActor
    func testReconcileClearsNeighborhoodWhenThisFamilyIsNotAMember() async throws {
        let capture = Capture()
        let otherHex = String(repeating: "b", count: 64)
        let (model, myHex, clanId, _) = try await makeModel(capture: capture)
        capture.membersJSON = "{\"members\":[\(rowJSON(otherHex, name: "Others", nf: otherHex, status: "active"))]}"
        capture.clanJSON = "{\"clan_config\":{\"neighborhood_name\":\"Maple Street\",\"neighborhood_founder_pubkey\":\"\(otherHex)\",\"household_id\":\"\(otherHex)\",\"founding_household_name\":\"Others\",\"founded_at\":1,\"signature\":\"sig\"},\"members\":[]}"
        XCTAssertNotEqual(myHex, otherHex)

        await hoodModel(model)?.loadNeighborhoodMembers()

        assertFamilyIntactAfterNeighborhoodCleared(model, familyId: clanId)
    }

    @MainActor
    func testReconcileKeepsRecordWhenBoxReportsActiveMembership() async throws {
        let capture = Capture()
        let (model, myHex, clanId, _) = try await makeModel(capture: capture)
        capture.membersJSON = "{\"members\":[\(rowJSON(myHex, name: "Mine", nf: myHex, status: "active"))]}"
        capture.clanJSON = "{\"clan_config\":{\"neighborhood_name\":\"Maple Street\",\"neighborhood_founder_pubkey\":\"\(myHex)\",\"household_id\":\"\(myHex)\",\"founding_household_name\":\"Mine\",\"founded_at\":1,\"signature\":\"sig\"},\"members\":[]}"

        await hoodModel(model)?.loadNeighborhoodMembers()

        XCTAssertTrue(model.hasNeighborhoodMembership,
                      "a healthy neighborhood is never reconciled away")
        XCTAssertFalse(model.families.contains(where: \.isClan))
        XCTAssertEqual(hoodModel(model)?.neighborhoodName, "Maple Street")
        XCTAssertEqual(hoodModel(model)?.neighborhoodMembers.count, 1)
    }

    private func clanJSON(founder: String) -> String {
        "{\"clan_config\":{\"neighborhood_name\":\"Maple Street\",\"neighborhood_founder_pubkey\":\"\(founder)\",\"household_id\":\"\(founder)\",\"founding_household_name\":\"Founders\",\"founded_at\":1,\"signature\":\"sig\"},\"members\":[]}"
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
        XCTAssertFalse(model.isFamilyFounder)
        XCTAssertEqual(model.familyFounderPubkeyHex, founderHex)
        capture.membersJSON = "{\"members\":[\(rowJSON(founderHex, name: "Mine", nf: founderHex, status: "active"))]}"
        capture.clanJSON = clanJSON(founder: founderHex)

        let hood = try XCTUnwrap(hoodModel(model))
        XCTAssertEqual(hood.familyFounderPubkeyHex, founderHex,
                       "a neighborhood model reads the family's founder, not its own dataset's roles")
        await hood.loadNeighborhoodMembers()

        XCTAssertTrue(model.hasNeighborhoodMembership,
                      "a member family's non-founder phone must keep its neighborhood")
        XCTAssertNil(model.foundingNotice)
        XCTAssertEqual(hoodModel(model)?.neighborhoodMembers.count, 1)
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

        await hoodModel(model)?.loadNeighborhoodMembers()

        XCTAssertFalse(model.hasNeighborhoodMembership)
        XCTAssertNil(hoodModel(model))
        XCTAssertNotNil(model.familyStore.record(id: homeId), "the family itself stays")
        XCTAssertNotNil(model.foundingNotice)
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

        await hoodModel(model)?.loadNeighborhoodMembers()

        XCTAssertTrue(model.hasNeighborhoodMembership,
                      "an unknown founder is not proof the neighborhood is gone")
        XCTAssertNil(model.foundingNotice)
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
        let hood = try XCTUnwrap(hoodModel(model))
        await hood.loadFamilyPermissions()
        XCTAssertTrue(hood.familyRoles.isEmpty, "the neighborhood dataset has no roles of its own")
        await hood.loadNeighborhoodMembers()

        XCTAssertEqual(hood.streetHouse(forFounderPubkey: founderHex)?.isYours, true,
                       "a parent's family house is theirs")
        XCTAssertEqual(hood.streetHouse(forFounderPubkey: hostHex)?.isVisitable, true)
        XCTAssertEqual(hood.streetHouse(forFounderPubkey: founderHex)?.isVisitable, false,
                       "nobody knocks on their own family's door")

        await hood.beginStreetHouseVisit(hostHouseholdFounderHex: hostHex)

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
        let hood = try XCTUnwrap(hoodModel(model))
        await hood.loadNeighborhoodMembers()
        XCTAssertEqual(hood.streetHouse(forFounderPubkey: myHex)?.isYours, true)

        await hood.beginStreetHouseVisit(hostHouseholdFounderHex: hostHex)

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
        let hood = try XCTUnwrap(hoodModel(model))

        await hood.knockOnHouse(hostHouseholdFounderHex: hostHex)

        XCTAssertNil(capture.knockBody, "no knock may be sent without the family's founder")
        XCTAssertEqual(hood.streetVisitError, AppModel.familyNotLoadedForKnock)
    }

    // MARK: - Neighborhood standing comes from the family's own roles

    /// `/family/roles` with founder `founder` and this phone in `role`.
    private func rolesWithMe(as role: String, founder: String) -> (String) -> String {
        { me in
            "{\"members\":[{\"member_pubkey\":\"\(founder)\",\"username\":\"Dad\",\"role\":\"founder\",\"membership_kind\":\"resident\"},{\"member_pubkey\":\"\(me)\",\"username\":\"Me\",\"role\":\"\(role)\",\"membership_kind\":\"resident\"}]}"
        }
    }

    /// A neighborhood model with the hood's (empty) roles loaded and
    /// the member list in, as on screen.
    @MainActor
    private func openHood(_ capture: Capture, familyFounder: String) async throws -> (hood: AppModel, myHex: String) {
        let (model, myHex, _, _) = try await makeModel(capture: capture)
        let founder = familyFounder.isEmpty ? myHex : familyFounder
        capture.membersJSON = "{\"members\":[\(rowJSON(founder, name: "Mine", nf: founder, status: "active"))]}"
        capture.clanJSON = clanJSON(founder: founder)
        let hood = try XCTUnwrap(hoodModel(model))
        await hood.loadFamilyPermissions()
        XCTAssertTrue(hood.familyRoles.isEmpty, "the neighborhood dataset has no roles of its own")
        await hood.loadNeighborhoodMembers()
        return (hood, myHex)
    }

    /// The family founder may announce, sees knocks at the family's
    /// door, and may withdraw the family.
    @MainActor
    func testFamilyFounderIsNeighborhoodAdmin() async throws {
        let capture = Capture()
        let (hood, myHex) = try await openHood(capture, familyFounder: "")
        XCTAssertEqual(hood.myFamilyRole, .founder)
        XCTAssertTrue(hood.isClanAdmin)
        XCTAssertTrue(hood.canPostAnnouncement)
        XCTAssertTrue(hood.canWithdrawFromNeighborhood)
        XCTAssertEqual(capture.visitsQuery, "host_household_founder_pubkey=\(myHex)",
                       "the founder's door list loads")
    }

    /// A family super user sees and answers knocks at the family's door
    /// (the box's host approvers), but may not announce or withdraw:
    /// in the neighborhood the box counts them as a plain member.
    @MainActor
    func testFamilySuperUserAnswersKnocksButDoesNotAnnounce() async throws {
        let capture = Capture()
        let founderHex = String(repeating: "d", count: 64)
        capture.rolesJSON = rolesWithMe(as: "super_user", founder: founderHex)
        let (hood, _) = try await openHood(capture, familyFounder: founderHex)
        XCTAssertEqual(hood.myFamilyRole, .superUser)
        XCTAssertTrue(hood.isClanAdmin)
        XCTAssertEqual(capture.visitsQuery, "host_household_founder_pubkey=\(founderHex)",
                       "the door list is the family's, by its founder")
        XCTAssertFalse(hood.canPostAnnouncement)
        XCTAssertFalse(hood.canWithdrawFromNeighborhood)
    }

    /// An ordinary member or a kid gets no admin actions.
    @MainActor
    func testFamilyMemberAndKidAreNotNeighborhoodAdmins() async throws {
        for role in ["user", "fledgling"] {
            let capture = Capture()
            let founderHex = String(repeating: "d", count: 64)
            capture.rolesJSON = rolesWithMe(as: role, founder: founderHex)
            let (hood, _) = try await openHood(capture, familyFounder: founderHex)
            XCTAssertFalse(hood.isClanAdmin, role)
            XCTAssertFalse(hood.canPostAnnouncement, role)
            XCTAssertFalse(hood.canWithdrawFromNeighborhood, role)
            XCTAssertNil(capture.visitsQuery, "\(role): no door list")
        }
    }

    /// With the family's roles not known, nobody is an admin.
    @MainActor
    func testUnknownFamilyRoleGivesNoNeighborhoodAdmin() async throws {
        let capture = Capture()
        capture.rolesJSON = { _ in #"{"members":[]}"# }
        let (hood, _) = try await openHood(capture, familyFounder: String(repeating: "d", count: 64))
        XCTAssertNil(hood.myFamilyRole)
        XCTAssertFalse(hood.isClanAdmin)
        XCTAssertFalse(hood.canPostAnnouncement)
        XCTAssertFalse(hood.canWithdrawFromNeighborhood)
        XCTAssertNil(capture.visitsQuery)
    }

    func testStaleCheckIgnoresUnknownIdentityAndRemovedRows() {
        let me = String(repeating: "a", count: 64)
        let config = ClanConfig(
            neighborhood_name: "Maple Street", neighborhood_founder_pubkey: me,
            household_id: me, founding_household_name: "Mine",
            founded_at: 1, signature: "sig")
        let removed = NeighborhoodMemberRow(
            household_founder_pubkey: me, household_name: "Mine",
            neighborhood_founder_pubkey: me, status: "removed",
            admitted_at: 1, admit_signature: "aa",
            accepted_at: nil, accept_signature: nil,
            removed_at: 2, removed_signature: "bb")
        XCTAssertTrue(NeighborhoodStaleCheck.shouldForgetNeighborhood(
            clanConfig: nil, members: [], myHouseholdFounderPubkey: me))
        XCTAssertTrue(NeighborhoodStaleCheck.shouldForgetNeighborhood(
            clanConfig: config, members: [removed], myHouseholdFounderPubkey: me))
        XCTAssertFalse(NeighborhoodStaleCheck.shouldForgetNeighborhood(
            clanConfig: nil, members: [], myHouseholdFounderPubkey: nil),
            "without a known identity the check must stay its hand")
        XCTAssertFalse(NeighborhoodStaleCheck.shouldForgetNeighborhood(
            clanConfig: config, members: [], myHouseholdFounderPubkey: me),
            "an empty roster while the box still reports a neighborhood is not proof of removal (mid-founding lag)")
    }
}
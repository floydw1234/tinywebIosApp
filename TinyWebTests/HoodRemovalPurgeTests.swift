import XCTest
@testable import TinyWeb

/// Hood-removal purge: local forget, reconcile, and best-effort
/// server call. The phone must be able to drop a neighborhood the
/// box has lost, with no server round-trip, and founding must be
/// unblocked afterwards.
final class HoodRemovalPurgeTests: XCTestCase {
    override func setUp() { super.setUp(); SodiumKit.initialize() }

    private final class Capture {
        var membersJSON = #"{"members":[]}"#
        var clanJSON = #"{"clan_config":null,"members":[]}"#
    }

    private func rowJSON(_ founder: String, name: String, nf: String, status: String) -> String {
        #"{"household_founder_pubkey":"\#(founder)","household_name":"\#(name)","neighborhood_founder_pubkey":"\#(nf)","status":"\#(status)","admitted_at":1,"admit_signature":"aa"}"#
    }

    /// A phone with a home family and an active neighborhood
    /// (clan) record sharing the same founder keys, as founding
    /// and invite-accept build them.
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
                } else if path.hasSuffix("/family/roles") {
                    reply = (200, Data("{\"members\":[{\"member_pubkey\":\"\(myHex)\",\"username\":\"Me\",\"role\":\"founder\",\"membership_kind\":\"resident\"}]}".utf8))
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
        let home = FamilyRecord(
            nodeURLString: "https://hood.test/api", meta: meta,
            memberSeed: member.seed, deviceSeed: device.seed, kind: .home)
        _ = try families.addFamily(home)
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
                    .appendingPathComponent("tw-purge-\(UUID().uuidString).json")),
            configuration: client.configuration,
            familyStore: families)
        await model.bootstrap()
        await model.loadFamilyPermissions()
        return (model, myHex, clan.id, home.id)
    }

    @MainActor
    func testLocalForgetRemovesRecordAndUnblocksFounding() async throws {
        let capture = Capture()
        let (model, _, clanId, homeId) = try await makeModel(capture: capture)
        XCTAssertTrue(model.isClanFamily)
        XCTAssertTrue(model.canForgetNeighborhoodLocally)
        XCTAssertTrue(model.families.contains { $0.id == clanId && $0.isClan })

        await model.forgetNeighborhoodLocally(serverCall: {})

        XCTAssertFalse(model.families.contains(where: \.isClan),
                       "the local neighborhood record must be gone")
        XCTAssertNil(model.familyStore.record(id: clanId))
        XCTAssertFalse(model.isClanFamily)
        XCTAssertEqual(model.activeFamilyId, homeId,
                       "the home family takes over after the forget")
        XCTAssertTrue(model.neighborhoodMembers.isEmpty)
        XCTAssertNil(model.cachedClanConfig)
        XCTAssertNil(model.neighborhoodName)
        // The exact Front Door gate for the "Start a neighborhood"
        // card: family founder, not in a neighborhood, and no
        // local neighborhood record left.
        XCTAssertTrue(model.isFamilyFounder)
        XCTAssertTrue(!model.isClanFamily && !model.families.contains(where: \.isClan),
                      "founding must be unblocked once the stale record is gone")
        XCTAssertNotNil(model.foundingNotice)
    }

    @MainActor
    func testLocalForgetSucceedsWhileServerCallFails() async throws {
        let capture = Capture()
        let (model, _, _, homeId) = try await makeModel(capture: capture)
        var serverCallRan = false
        var localRecordAlreadyGoneAtServerCall = false

        await model.forgetNeighborhoodLocally(serverCall: {
            serverCallRan = true
            localRecordAlreadyGoneAtServerCall = !model.families.contains(where: \.isClan)
            throw NSError(domain: "HoodRemovalPurgeTests", code: 1)
        })

        XCTAssertTrue(serverCallRan, "the best-effort server call fires after the local removal")
        XCTAssertTrue(localRecordAlreadyGoneAtServerCall,
                      "the local removal happens before the server call")
        XCTAssertFalse(model.families.contains(where: \.isClan),
                       "a failed server call must never roll back the local forget")
        XCTAssertEqual(model.activeFamilyId, homeId)
        XCTAssertNil(model.neighborhoodMembersError)
    }

    @MainActor
    func testReconcileDropsRecordWhenBoxReportsNoNeighborhood() async throws {
        let capture = Capture()
        capture.membersJSON = #"{"members":[]}"#
        capture.clanJSON = #"{"clan_config":null,"members":[]}"#
        let (model, _, _, homeId) = try await makeModel(capture: capture)
        XCTAssertTrue(model.isClanFamily)

        await model.loadNeighborhoodMembers()

        XCTAssertFalse(model.families.contains(where: \.isClan),
                       "a box with no neighborhood drops the stale local record")
        XCTAssertFalse(model.isClanFamily)
        XCTAssertEqual(model.activeFamilyId, homeId)
        let notice = try XCTUnwrap(model.foundingNotice,
                                   "reconcile must leave a plain-language notice, not vanish silently")
        XCTAssertTrue(notice.contains("no longer on your box"))
        XCTAssertFalse(notice.lowercased().contains("clan"),
                       "user-facing copy never says clan")
    }

    @MainActor
    func testReconcileDropsRecordWhenThisFamilyIsNotAMember() async throws {
        let capture = Capture()
        let otherHex = String(repeating: "b", count: 64)
        let (model, myHex, _, _) = try await makeModel(capture: capture)
        // Box still has a neighborhood, but this family is not on
        // its member list (only another family is).
        capture.membersJSON = "{\"members\":[\(rowJSON(otherHex, name: "Others", nf: otherHex, status: "active"))]}"
        capture.clanJSON = "{\"clan_config\":{\"neighborhood_name\":\"Maple Street\",\"neighborhood_founder_pubkey\":\"\(otherHex)\",\"household_id\":\"\(otherHex)\",\"founding_household_name\":\"Others\",\"founded_at\":1,\"signature\":\"sig\"},\"members\":[]}"
        XCTAssertNotEqual(myHex, otherHex)

        await model.loadNeighborhoodMembers()

        XCTAssertFalse(model.families.contains(where: \.isClan),
                       "not being a member drops the stale local record")
        XCTAssertNotNil(model.foundingNotice)
    }

    @MainActor
    func testReconcileKeepsRecordWhenBoxReportsActiveMembership() async throws {
        let capture = Capture()
        let (model, myHex, clanId, _) = try await makeModel(capture: capture)
        capture.membersJSON = "{\"members\":[\(rowJSON(myHex, name: "Mine", nf: myHex, status: "active"))]}"
        capture.clanJSON = "{\"clan_config\":{\"neighborhood_name\":\"Maple Street\",\"neighborhood_founder_pubkey\":\"\(myHex)\",\"household_id\":\"\(myHex)\",\"founding_household_name\":\"Mine\",\"founded_at\":1,\"signature\":\"sig\"},\"members\":[]}"

        await model.loadNeighborhoodMembers()

        XCTAssertTrue(model.families.contains { $0.id == clanId && $0.isClan },
                      "a healthy neighborhood is never reconciled away")
        XCTAssertTrue(model.isClanFamily)
        XCTAssertEqual(model.neighborhoodName, "Maple Street")
        XCTAssertEqual(model.neighborhoodMembers.count, 1)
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

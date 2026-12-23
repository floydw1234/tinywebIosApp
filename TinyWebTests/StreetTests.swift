import Combine
import XCTest
@testable import TinyWeb

/// STREET UI (Neighborhood P6, first cut): roster -> houses mapping
/// and navigation wiring to the existing neighborhood spaces.
final class StreetViewModelTests: XCTestCase {

    private let nf = String(repeating: "a", count: 64)
    private let mine = String(repeating: "b", count: 64)
    private let other = String(repeating: "c", count: 64)

    private func row(
        founder: String, name: String, status: String = "active",
        neighborhoodFounder: String? = nil
    ) throws -> NeighborhoodMemberRow {
        let nfHex = neighborhoodFounder ?? nf
        let json = """
        {"household_founder_pubkey":"\(founder)","household_name":"\(name)",\
        "neighborhood_founder_pubkey":"\(nfHex)","status":"\(status)",\
        "admitted_at":1,"admit_signature":"aa","accepted_at":2,\
        "accept_signature":"bb","removed_at":null,"removed_signature":null}
        """
        return try JSONDecoder().decode(NeighborhoodMemberRow.self, from: Data(json.utf8))
    }

    private func config() -> ClanConfig {
        ClanConfig(
            neighborhood_name: "Maple Street", neighborhood_founder_pubkey: nf,
            neighborhood_id: String(repeating: "4", count: 64),
            founded_at: 1, signature: "sig")
    }

    func testActiveFamiliesBecomeHousesFoundingFirstAndYoursMarked() throws {
        let houses = StreetViewModel.houses(
            members: [
                try row(founder: other, name: "Zephyrs"),
                try row(founder: mine, name: "Mine"),
                try row(founder: nf, name: "Founders"),
            ],
            clanConfig: config(), myFamilyFounderHex: mine)
        XCTAssertEqual(houses.map(\.householdName), ["Founders", "Mine", "Zephyrs"])
        XCTAssertTrue(houses[0].isFounding)
        XCTAssertFalse(houses[0].isYours)
        XCTAssertTrue(houses[1].isYours)
        XCTAssertFalse(houses[1].isFounding)
        XCTAssertFalse(houses[2].isFounding || houses[2].isYours)
    }

    func testAFamilyNotHeardFromIsStillShown() throws {
        let row = try JSONDecoder().decode(NeighborhoodMemberRow.self, from: Data(
            #"{"household_founder_pubkey":"aa","household_name":"","neighborhood_founder_pubkey":"aa","status":"active","admitted_at":1,"admit_signature":"a"}"#.utf8))
        XCTAssertEqual(row.familyName, "A family")
        let houses = StreetViewModel.houses(members: [row], clanConfig: nil, myFamilyFounderHex: nil)
        XCTAssertEqual(houses.map(\.householdName), ["A family"])
    }

    func testFoundingDetectedFromRosterWithoutClanConfig() throws {
        let houses = StreetViewModel.houses(
            members: [
                try row(founder: other, name: "Zephyrs"),
                try row(founder: nf, name: "Founders"),
            ],
            clanConfig: nil, myFamilyFounderHex: nil)
        XCTAssertEqual(houses.first?.householdName, "Founders")
        XCTAssertTrue(houses.first?.isFounding == true)
    }

    func testEmptyNeighborhoodHasNoHouses() throws {
        XCTAssertTrue(StreetViewModel.houses(
            members: [], clanConfig: config(), myFamilyFounderHex: mine).isEmpty)
        // A street with only a pending invitation is still empty.
        XCTAssertTrue(StreetViewModel.houses(
            members: [try row(founder: other, name: "Pending", status: "pending")],
            clanConfig: config(), myFamilyFounderHex: mine).isEmpty)
    }

    func testRemovedWithdrawnAndPendingFamiliesDoNotShow() throws {
        let houses = StreetViewModel.houses(
            members: [
                try row(founder: nf, name: "Founders"),
                try row(founder: other, name: "Gone", status: "removed"),
                try row(founder: String(repeating: "d", count: 64), name: "Left", status: "withdrawn"),
                try row(founder: String(repeating: "e", count: 64), name: "Waiting", status: "pending"),
            ],
            clanConfig: config(), myFamilyFounderHex: mine)
        XCTAssertEqual(houses.map(\.householdName), ["Founders"])
    }

    func testRemovedOwnFamilyIsNotMarkedYours() throws {
        let houses = StreetViewModel.houses(
            members: [try row(founder: mine, name: "Mine", status: "removed")],
            clanConfig: config(), myFamilyFounderHex: mine)
        XCTAssertTrue(houses.isEmpty)
    }

    func testYourHouseNotGuessedForNonFounderOrUnknownMember() throws {
        let rows = [
            try row(founder: nf, name: "Founders"),
            try row(founder: other, name: "Zephyrs"),
        ]
        XCTAssertFalse(StreetViewModel.houses(
            members: rows, clanConfig: config(), myFamilyFounderHex: nil).contains(where: \.isYours))
        XCTAssertFalse(StreetViewModel.houses(
            members: rows, clanConfig: config(),
            myFamilyFounderHex: String(repeating: "f", count: 64)).contains(where: \.isYours))
    }

    func testDuplicateFounderKeepsFirstRowAndNameOrderIsStable() throws {
        let houses = StreetViewModel.houses(
            members: [
                try row(founder: other, name: "beta"),
                try row(founder: other, name: "Duplicate"),
                try row(founder: String(repeating: "d", count: 64), name: "Alpha"),
            ],
            clanConfig: nil, myFamilyFounderHex: nil)
        XCTAssertEqual(houses.map(\.householdName), ["Alpha", "beta"])
    }

    func testHouseLookupByFounderPubkey() throws {
        let houses = StreetViewModel.houses(
            members: [try row(founder: other, name: "Zephyrs")],
            clanConfig: config(), myFamilyFounderHex: nil)
        XCTAssertEqual(
            StreetViewModel.house(forFounderPubkey: other, in: houses)?.householdName, "Zephyrs")
        XCTAssertNil(StreetViewModel.house(forFounderPubkey: mine, in: houses))
    }

    func testHousesHaveNoPorchSpacesKnockVisitOnly() throws {
        // No per-house porch/photo/chat entry points exist in the
        // model: houses present knock/visit only, and the Bulletin
        // Board is the one shared chat place. Other families'
        // houses are visitable; your own house is not a visitable
        // porch entry.
        let houses = StreetViewModel.houses(
            members: [
                try row(founder: nf, name: "Founders"),
                try row(founder: mine, name: "Mine"),
                try row(founder: other, name: "Zephyrs"),
            ],
            clanConfig: config(), myFamilyFounderHex: mine)
        let yours = try XCTUnwrap(houses.first(where: \.isYours))
        XCTAssertFalse(yours.isVisitable, "own house is not presented as a visitable porch entry")
        for house in houses where !house.isYours {
            XCTAssertTrue(house.isVisitable, "other houses present knock/visit")
        }
    }

    func testStreetHousesCarryNoSeparatePhotoOrChatSpaces() throws {
        // The model carries only identity/founding/yours data per
        // house — no porch, photo, or chat space hangs off a house.
        let house = try XCTUnwrap(StreetViewModel.houses(
            members: [try row(founder: other, name: "Zephyrs")],
            clanConfig: config(), myFamilyFounderHex: mine).first)
        XCTAssertEqual(house.householdName, "Zephyrs")
        XCTAssertTrue(house.isVisitable)
        XCTAssertFalse(house.isYours)
    }
}

final class StreetNavigationTests: XCTestCase {

    func testEntryPointsWireToExistingNeighborhoodSpaces() throws {
        // Merged successor of the porch-wiring test (Dec 15
        // knock-only Street): StreetEntryPoint (porch / community
        // board / block-party) no longer exists, so there are no
        // per-house entry points to wire. Navigation wires a knock
        // to another family's house by founder pubkey (the view
        // then links onward to the one shared Bulletin Board).
        // Your own house is not a visitable entry.
        let nfHex = String(repeating: "a", count: 64)
        let mineHex = String(repeating: "b", count: 64)
        let otherHex = String(repeating: "c", count: 64)
        func row(_ founder: String, _ name: String) throws -> NeighborhoodMemberRow {
            let json = """
            {"household_founder_pubkey":"\(founder)","household_name":"\(name)",\
            "neighborhood_founder_pubkey":"\(nfHex)","status":"active",\
            "admitted_at":1,"admit_signature":"aa","accepted_at":2,\
            "accept_signature":"bb","removed_at":null,"removed_signature":null}
            """
            return try JSONDecoder().decode(NeighborhoodMemberRow.self, from: Data(json.utf8))
        }
        let config = ClanConfig(
            neighborhood_name: "Maple Street", neighborhood_founder_pubkey: nfHex,
            neighborhood_id: String(repeating: "4", count: 64),
            founded_at: 1, signature: "sig")
        let houses = StreetViewModel.houses(
            members: [
                try row(nfHex, "Founders"),
                try row(mineHex, "Mine"),
                try row(otherHex, "Zephyrs"),
            ],
            clanConfig: config, myFamilyFounderHex: mineHex)
        // The visitable entries are exactly the other families'
        // houses, in Street order, each reachable by founder pubkey.
        XCTAssertEqual(houses.map(\.householdName),
                       ["Founders", "Mine", "Zephyrs"])
        XCTAssertEqual(houses.filter(\.isVisitable).map(\.householdFounderPubkey),
                       [nfHex, otherHex])
        for house in houses where house.isVisitable {
            XCTAssertEqual(
                StreetViewModel.house(
                    forFounderPubkey: house.householdFounderPubkey, in: houses),
                house)
        }
        // Your own house is on the Street but is not a visit entry.
        let yours = try XCTUnwrap(houses.first(where: \.isYours))
        XCTAssertFalse(yours.isVisitable)
        XCTAssertEqual(houses.filter(\.isVisitable).count, houses.count - 1)
    }

    func testStreetDestinationsCarryFounderPubkey() {
        let pubkey = String(repeating: "c", count: 64)
        XCTAssertEqual(HouseDestination.streetHouse(pubkey), .streetHouse(pubkey))
        XCTAssertNotEqual(HouseDestination.street, .streetHouse(pubkey))
    }

    @MainActor
    func testClanModelLoadsRosterIntoStreetHouses() async throws {
        SodiumKit.initialize()
        let member = try SodiumKit.generateSignKeyPair()
        let device = try SodiumKit.generateSignKeyPair()
        let myHex = member.publicKey.twHex
        let nfHex = String(repeating: "a", count: 64)
        let goneHex = String(repeating: "d", count: 64)
        let client = TinyWebClient(
            configuration: TinyWebClientConfiguration(
                baseURL: URL(string: "https://clan.test/api")!, apiKey: "k"),
            transport: { request in
                let path = request.url?.path ?? ""
                let reply: (status: Int, body: Data)
                if path.hasSuffix("/neighborhood/members") {
                    reply = (200, Data("""
                    {"members":[\
                    {"household_founder_pubkey":"\(nfHex)","household_name":"Founders","neighborhood_founder_pubkey":"\(nfHex)","status":"active","admitted_at":1,"admit_signature":"aa"},\
                    {"household_founder_pubkey":"\(myHex)","household_name":"Mine","neighborhood_founder_pubkey":"\(nfHex)","status":"active","admitted_at":1,"admit_signature":"aa"},\
                    {"household_founder_pubkey":"\(goneHex)","household_name":"Gone","neighborhood_founder_pubkey":"\(nfHex)","status":"removed","admitted_at":1,"admit_signature":"aa"}]}
                    """.utf8))
                } else if path.hasSuffix("/neighborhood/clan") {
                    reply = (200, Data("""
                    {"clan_config":{"neighborhood_name":"Maple Street","neighborhood_founder_pubkey":"\(nfHex)","neighborhood_id":"4444444444444444444444444444444444444444444444444444444444444444","founded_at":1,"signature":"sig"},"members":[]}
                    """.utf8))
                } else if path.hasSuffix("/family/roles") {
                    // "Your house" is found by the family's founder.
                    reply = (200, Data("{\"members\":[{\"member_pubkey\":\"\(myHex)\",\"username\":\"Me\",\"role\":\"founder\"}]}".utf8))
                } else if path.hasSuffix("/family/visibility") {
                    reply = (200, Data(#"{"visibility":[],"monitoring_enabled":false}"#.utf8))
                } else if path.hasSuffix("/family/monitoring") {
                    reply = (200, Data(#"{"enabled":false}"#.utf8))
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
            memberPubkey: myHex, devicePubkey: device.publicKey.twHex, phase: .enrolled)
        let record = FamilyRecord(
            nodeURLString: "https://clan.test/api", meta: meta,
            memberSeed: member.seed, deviceSeed: device.seed, kind: .clan)
        _ = try families.addFamily(record)
        let manager = EnrollmentManager(
            store: families.store(for: record.id), client: client, now: { 1_700_000_000 })
        let home = AppModel(
            enrollmentManager: manager,
            groupSessions: GroupSessionManager(
                identityProvider: { try manager.identity() },
                stateFileURL: FileManager.default.temporaryDirectory
                    .appendingPathComponent("tw-street-\(UUID().uuidString).json")),
            configuration: client.configuration,
            familyStore: families)
        await home.bootstrap()
        defer { withExtendedLifetime(home) {} }
        let model = try XCTUnwrap(home.neighborhoodModel(
            hoodBaseURLString: try XCTUnwrap(home.activeFamilyNeighborhoodMemberships.first).hoodBaseURLString)?.hood)
        XCTAssertTrue(model.streetHouses.isEmpty, "no houses before the roster loads")
        await model.loadNeighborhoodMembers()
        XCTAssertEqual(model.streetHouses.map(\.householdName), ["Founders", "Mine"])
        XCTAssertTrue(model.streetHouses[0].isFounding)
        XCTAssertTrue(model.streetHouses[1].isYours)
        XCTAssertEqual(model.neighborhoodName, "Maple Street")
        XCTAssertEqual(model.streetHouse(forFounderPubkey: myHex)?.householdName, "Mine")
        XCTAssertNil(model.streetHouse(forFounderPubkey: goneHex))
    }

    /// First paint: `loadNeighborhoodMembers()` publishes the roster
    /// before the clan config arrives, so the config itself must
    /// publish or SwiftUI never redraws with the neighborhood name
    /// and founding mark until a later reload. The roster rows here
    /// name an unknown neighborhood founder, so founding can only
    /// come from the clan config — the fallback cannot mask it.
    @MainActor
    func testClanConfigPublishesAfterRosterSoFirstPaintIsCorrect() async throws {
        SodiumKit.initialize()
        let member = try SodiumKit.generateSignKeyPair()
        let device = try SodiumKit.generateSignKeyPair()
        let myHex = member.publicKey.twHex
        let nfHex = String(repeating: "a", count: 64)
        let unknownHex = String(repeating: "f", count: 64)
        let client = TinyWebClient(
            configuration: TinyWebClientConfiguration(
                baseURL: URL(string: "https://clan.test/api")!, apiKey: "k"),
            transport: { request in
                let path = request.url?.path ?? ""
                let reply: (status: Int, body: Data)
                if path.hasSuffix("/neighborhood/members") {
                    reply = (200, Data("""
                    {"members":[\
                    {"household_founder_pubkey":"\(nfHex)","household_name":"Founders","neighborhood_founder_pubkey":"\(unknownHex)","status":"active","admitted_at":1,"admit_signature":"aa"},\
                    {"household_founder_pubkey":"\(myHex)","household_name":"Mine","neighborhood_founder_pubkey":"\(unknownHex)","status":"active","admitted_at":1,"admit_signature":"aa"}]}
                    """.utf8))
                } else if path.hasSuffix("/neighborhood/clan") {
                    reply = (200, Data("""
                    {"clan_config":{"neighborhood_name":"Maple Street","neighborhood_founder_pubkey":"\(nfHex)","neighborhood_id":"4444444444444444444444444444444444444444444444444444444444444444","founded_at":1,"signature":"sig"},"members":[]}
                    """.utf8))
                } else if path.hasSuffix("/family/roles") {
                    // "Your house" is found by the family's founder.
                    reply = (200, Data("{\"members\":[{\"member_pubkey\":\"\(myHex)\",\"username\":\"Me\",\"role\":\"founder\"}]}".utf8))
                } else if path.hasSuffix("/family/visibility") {
                    reply = (200, Data(#"{"visibility":[],"monitoring_enabled":false}"#.utf8))
                } else if path.hasSuffix("/family/monitoring") {
                    reply = (200, Data(#"{"enabled":false}"#.utf8))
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
            memberPubkey: myHex, devicePubkey: device.publicKey.twHex, phase: .enrolled)
        let record = FamilyRecord(
            nodeURLString: "https://clan.test/api", meta: meta,
            memberSeed: member.seed, deviceSeed: device.seed, kind: .clan)
        _ = try families.addFamily(record)
        let manager = EnrollmentManager(
            store: families.store(for: record.id), client: client, now: { 1_700_000_000 })
        let home = AppModel(
            enrollmentManager: manager,
            groupSessions: GroupSessionManager(
                identityProvider: { try manager.identity() },
                stateFileURL: FileManager.default.temporaryDirectory
                    .appendingPathComponent("tw-street-\(UUID().uuidString).json")),
            configuration: client.configuration,
            familyStore: families)
        await home.bootstrap()
        defer { withExtendedLifetime(home) {} }
        let model = try XCTUnwrap(home.neighborhoodModel(
            hoodBaseURLString: try XCTUnwrap(home.activeFamilyNeighborhoodMemberships.first).hoodBaseURLString)?.hood)
        XCTAssertNil(model.neighborhoodName)
        XCTAssertFalse(model.streetHouses.contains(where: \.isFounding))

        var publishedNames: [String?] = []
        var cancellables: Set<AnyCancellable> = []
        model.$cachedClanConfig
            .sink { publishedNames.append($0?.neighborhood_name) }
            .store(in: &cancellables)
        // What a view would see on each redraw: `@Published` sends in
        // `willSet`, so sample on the next main-queue turn, as SwiftUI
        // does when it re-renders after `objectWillChange`.
        var redraws: [(name: String?, foundingFirst: Bool)] = []
        model.objectWillChange
            .sink { _ in
                DispatchQueue.main.async {
                    redraws.append((
                        name: model.neighborhoodName,
                        foundingFirst: model.streetHouses.first?.isFounding == true))
                }
            }
            .store(in: &cancellables)

        await model.loadNeighborhoodMembers()
        // Drain the deferred redraw samples (serial main queue: this
        // continuation is enqueued after every sample above).
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }

        XCTAssertEqual(publishedNames, [nil, "Maple Street"])
        XCTAssertEqual(redraws.last?.name, "Maple Street")
        XCTAssertEqual(redraws.last?.foundingFirst, true)
        XCTAssertEqual(model.streetHouses.map(\.householdName), ["Founders", "Mine"])
        XCTAssertTrue(model.streetHouses[0].isFounding)
        XCTAssertTrue(model.streetHouses[1].isYours)
    }
}

final class NeighborhoodVisitWireTests: XCTestCase {

    override func setUp() {
        super.setUp()
        SodiumKit.initialize()
    }

    func testVisitKnockDigestRoundTrip() throws {
        let visitor = try SodiumKit.generateSignKeyPair()
        let hostFounder = Data(repeating: 0xcc, count: 32)
        let visitorFounder = try TinyWebHex.decode(visitor.publicKey.twHex)
        let digest = try Digests.neighborhoodVisitKnockDigest(
            visitor: visitor.publicKey,
            visitorHouseholdFounder: visitorFounder,
            hostHouseholdFounder: hostFounder,
            knockedAt: 1_700_000_000)
        let sig = try SodiumKit.signDetached(message: digest, secretKey: visitor.secretKey)
        XCTAssertTrue(SodiumKit.verifyDetached(
            signature: sig, message: digest, publicKey: visitor.publicKey))
    }

    func testVisitAdmitDigestAndBodyFields() throws {
        let visitId = String(repeating: "ab", count: 32)
        let visitor = Data(repeating: 0x11, count: 32)
        let host = Data(repeating: 0x22, count: 32)
        let digest = try Digests.neighborhoodVisitAdmitDigest(
            visitId: visitId, visitor: visitor, hostHouseholdFounder: host,
            admittedAt: 99, expiresAt: nil)
        XCTAssertEqual(digest.count, 32)
        let body = NeighborhoodVisitWire.admitBody(
            visitId: visitId, admittedAt: 99, admitSignatureHex: "aa", expiresAt: nil)
        XCTAssertEqual(body["visit_id"] as? String, visitId)
        XCTAssertEqual(body["admitted_at"] as? UInt64, 99)
    }

    func testKnockBodyLowercasesPubkeys() {
        let body = NeighborhoodVisitWire.knockBody(
            visitorMemberHex: String(repeating: "A", count: 64),
            visitorHouseholdFounderHex: String(repeating: "B", count: 64),
            hostHouseholdFounderHex: String(repeating: "C", count: 64),
            knockedAt: 42,
            knockSignatureHex: String(repeating: "D", count: 128))
        XCTAssertEqual(body["visitor_member_pubkey"] as? String, String(repeating: "a", count: 64))
        XCTAssertEqual(body["knocked_at"] as? UInt64, 42)
    }

    func testGuestVisitDecodesBoxJson() throws {
        let visitId = String(repeating: "11", count: 32)
        let json = """
        {"visit_id":"\(visitId)","visitor_member_pubkey":"\(String(repeating: "a", count: 64))",\
        "visitor_household_founder_pubkey":"\(String(repeating: "b", count: 64))",\
        "host_household_founder_pubkey":"\(String(repeating: "c", count: 64))",\
        "status":"pending","knocked_at":1700000000,"knock_signature":"\(String(repeating: "d", count: 128))"}
        """
        let visit = try JSONDecoder().decode(NeighborhoodGuestVisit.self, from: Data(json.utf8))
        XCTAssertEqual(visit.status, "pending")
        XCTAssertEqual(visit.knocked_at, 1_700_000_000)
        XCTAssertNil(visit.admit_signature)
    }

    func testDenyBodyIsVisitIdOnly() {
        let body = NeighborhoodVisitWire.visitIdBody(visitId: "deadbeef")
        XCTAssertEqual(body.count, 1)
        XCTAssertEqual(body["visit_id"] as? String, "deadbeef")
    }
}

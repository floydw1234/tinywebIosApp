import XCTest
@testable import TinyWeb

final class FoundingDigestTests: XCTestCase {
    override func setUp() { super.setUp(); SodiumKit.initialize() }

    func testClanFoundingAndAcceptDigestVectors() throws {
        let nf = Data(repeating: 0xAA, count: 32)
        let hf = Data(repeating: 0xBB, count: 32)
        let found = try Digests.clanFoundingDigest(
            neighborhoodFounderPubkey: nf,
            householdId: "household-test",
            neighborhoodName: "Maple Clan",
            foundedAt: 1_700_086_400)
        XCTAssertEqual(
            found.twHex,
            "35f5ac9ecfc2fe02e2ca70011f9e73bde27084d2fc7a76f631b85d419e451998")
        let accept = try Digests.neighborhoodAcceptDigest(
            neighborhoodFounderPubkey: nf,
            householdFounderPubkey: hf,
            householdName: "Household B",
            acceptedAt: 1_700_086_401)
        XCTAssertEqual(
            accept.twHex,
            "7bd2c45071732b679e68b6b50cc33aba6efb06287f3b9a62ae94680fb4cafef3")
    }
}

final class FrontDoorInboxViewModelTests: XCTestCase {
    func testInboxHiddenForNonFounder() {
        let vm = FrontDoorInboxViewModel.make(
            isFamilyFounder: false,
            inbox: FrontDoorInboxResponse(
                incoming: [FrontDoorInvite(
                    invite_id: "aa", neighborhood_name: "X",
                    neighborhood_founder_pubkey: "bb")],
                outgoing: []))
        XCTAssertFalse(vm.showsInbox)
        XCTAssertTrue(vm.incoming.isEmpty)
    }

    func testInboxShowsForFounder() {
        let invite = FrontDoorInvite(
            invite_id: "aa", neighborhood_name: "Maple",
            neighborhood_founder_pubkey: "bb")
        let vm = FrontDoorInboxViewModel.make(
            isFamilyFounder: true,
            inbox: FrontDoorInboxResponse(incoming: [invite], outgoing: []))
        XCTAssertTrue(vm.showsInbox)
        XCTAssertEqual(vm.incoming.count, 1)
    }
}

final class FoundingRecordTests: XCTestCase {
    override func setUp() { super.setUp(); SodiumKit.initialize() }

    @MainActor
    func testFoundNeighborhoodCreatesClanRecord() async throws {
        let member = try SodiumKit.generateSignKeyPair()
        let device = try SodiumKit.generateSignKeyPair()
        let myHex = member.publicKey.twHex
        var sawFound = false
        let client = TinyWebClient(
            configuration: TinyWebClientConfiguration(
                baseURL: URL(string: "https://home.test/api")!, apiKey: "k"),
            transport: { request in
                let path = request.url?.path ?? ""
                let reply: (status: Int, body: Data)
                if path.hasSuffix("/neighborhood/found") {
                    sawFound = true
                    reply = (200, Data(#"{"clan_config":{"neighborhood_name":"Maple","neighborhood_founder_pubkey":"\#(myHex)","household_id":"\#(myHex)","founding_household_name":"Smiths","founded_at":1,"signature":"sig"},"member":{"household_founder_pubkey":"\#(myHex)","household_name":"Smiths","neighborhood_founder_pubkey":"\#(myHex)","status":"active","admitted_at":1,"admit_signature":"a"}}"#.utf8))
                } else if path.hasSuffix("/family/roles") {
                    reply = (200, Data("{\"members\":[{\"member_pubkey\":\"\(myHex)\",\"username\":\"Me\",\"role\":\"founder\"}]}".utf8))
                } else if path.hasSuffix("/household/config") {
                    reply = (200, Data(#"{"household_name":"Smiths"}"#.utf8))
                } else if path.hasSuffix("/family/visibility") {
                    reply = (200, Data(#"{"visibility":[],"monitoring_enabled":false}"#.utf8))
                } else if path.hasSuffix("/family/monitoring") {
                    reply = (200, Data(#"{"enabled":false}"#.utf8))
                } else if path.hasSuffix("/users") {
                    reply = (200, Data(#"{"users":[]}"#.utf8))
                } else if path.hasSuffix("/neighborhood/members") {
                    reply = (200, Data(#"{"members":[]}"#.utf8))
                } else if path.hasSuffix("/neighborhood/clan") {
                    reply = (200, Data(#"{"clan_config":{"neighborhood_name":"Maple","neighborhood_founder_pubkey":"\#(myHex)","household_id":"\#(myHex)","founding_household_name":"Smiths","founded_at":1,"signature":"sig"}}"#.utf8))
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
        let record = FamilyRecord(
            nodeURLString: "https://home.test/api", meta: meta,
            memberSeed: member.seed, deviceSeed: device.seed, kind: .home)
        _ = try families.addFamily(record)
        let manager = EnrollmentManager(
            store: families.store(for: record.id), client: client, now: { 1_700_000_000 })
        let model = AppModel(
            enrollmentManager: manager,
            groupSessions: GroupSessionManager(
                identityProvider: { try manager.identity() },
                stateFileURL: FileManager.default.temporaryDirectory
                    .appendingPathComponent("tw-found-\(UUID().uuidString).json")),
            configuration: client.configuration,
            familyStore: families)
        await model.bootstrap()
        await model.loadFamilyPermissions()
        await model.foundNeighborhood(named: "Maple")
        XCTAssertTrue(sawFound)
        XCTAssertEqual(model.families.count, 2)
        XCTAssertTrue(model.families.contains(where: { $0.isClan }))
        XCTAssertNil(model.foundingError)
    }

    @MainActor
    func testAcceptInboxCreatesClanRecord() async throws {
        let member = try SodiumKit.generateSignKeyPair()
        let device = try SodiumKit.generateSignKeyPair()
        let myHex = member.publicKey.twHex
        let nfHex = String(repeating: "cc", count: 32)
        let client = TinyWebClient(
            configuration: TinyWebClientConfiguration(
                baseURL: URL(string: "https://home.test/api")!, apiKey: "k"),
            transport: { request in
                let path = request.url?.path ?? ""
                let reply: (status: Int, body: Data)
                if path.hasSuffix("/frontdoor/inbox/accept") {
                    reply = (200, Data(#"{"status":"accepted"}"#.utf8))
                } else if path.hasSuffix("/family/roles") {
                    reply = (200, Data("{\"members\":[{\"member_pubkey\":\"\(myHex)\",\"username\":\"Me\",\"role\":\"founder\"}]}".utf8))
                } else if path.hasSuffix("/household/config") {
                    reply = (200, Data(#"{"household_name":"House B"}"#.utf8))
                } else if path.hasSuffix("/family/visibility") {
                    reply = (200, Data(#"{"visibility":[],"monitoring_enabled":false}"#.utf8))
                } else if path.hasSuffix("/family/monitoring") {
                    reply = (200, Data(#"{"enabled":false}"#.utf8))
                } else if path.hasSuffix("/users") {
                    reply = (200, Data(#"{"users":[]}"#.utf8))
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
        let record = FamilyRecord(
            nodeURLString: "https://home.test/api", meta: meta,
            memberSeed: member.seed, deviceSeed: device.seed, kind: .home)
        _ = try families.addFamily(record)
        let manager = EnrollmentManager(
            store: families.store(for: record.id), client: client, now: { 1_700_000_000 })
        let model = AppModel(
            enrollmentManager: manager,
            groupSessions: GroupSessionManager(
                identityProvider: { try manager.identity() },
                stateFileURL: FileManager.default.temporaryDirectory
                    .appendingPathComponent("tw-accept-\(UUID().uuidString).json")),
            configuration: client.configuration,
            familyStore: families)
        await model.bootstrap()
        await model.loadFamilyPermissions()
        let invite = FrontDoorInvite(
            invite_id: String(repeating: "d", count: 32),
            neighborhood_name: "Maple",
            neighborhood_founder_pubkey: nfHex,
            invited_household_name: "House B")
        await model.acceptFrontDoorInvite(invite)
        XCTAssertTrue(model.families.contains(where: { $0.isClan }))
        XCTAssertEqual(
            model.families.first(where: { $0.isClan })?.nodeURLString,
            "https://home.test/api/d/hood")
        XCTAssertNil(model.foundingError)
    }
}
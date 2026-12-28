import XCTest
@testable import TinyWeb

/// Neighborhood home tile: membership on the family record,
/// neighborhood view without clan switcher entries.
final class HoodTileTests: XCTestCase {
    override func setUp() { super.setUp(); SodiumKit.initialize() }

    func testLegacyClanRecordMigratesToMembership() throws {
        let families = FamilyStore.inMemory(legacyStore: nil)
        let meta = EnrollmentMeta(
            displayName: "Me", deviceLabel: "Phone",
            memberPubkey: String(repeating: "a", count: 64),
            devicePubkey: String(repeating: "b", count: 64),
            phase: .enrolled)
        let clan = FamilyRecord(
            nodeURLString: "https://box.test/api/d/hood", meta: meta, kind: .clan)
        _ = try families.addFamily(clan)
        try NeighborhoodMembershipStore.migrateLegacyClanRecords(in: families)
        XCTAssertEqual(families.families.count, 1)
        let home = try XCTUnwrap(families.families.first)
        XCTAssertEqual(home.id, clan.id)
        XCTAssertEqual(families.activeFamilyId, clan.id)
        XCTAssertEqual(home.meta, meta, "the phone keeps its sign-in")
        XCTAssertEqual(home.kind, .home)
        XCTAssertEqual(home.nodeURLString, "https://box.test/api")
        XCTAssertEqual(home.neighborhoodMemberships.count, 1)
        XCTAssertEqual(
            home.neighborhoodMemberships[0].hoodBaseURLString,
            "https://box.test/api/d/hood")
    }

    @MainActor
    func testFoundingDoesNotSwitchFamily() async throws {
        let member = try SodiumKit.generateSignKeyPair()
        let device = try SodiumKit.generateSignKeyPair()
        let myHex = member.publicKey.twHex
        let client = TinyWebClient(
            configuration: TinyWebClientConfiguration(
                baseURL: URL(string: "https://home.test/api")!, apiKey: "k"),
            transport: { request in
                let path = request.url?.path ?? ""
                if path.hasSuffix("/node/info") {
                    return (Data("{\"node_pubkey\":\"\(String(repeating: "33", count: 32))\"}".utf8),
                            HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!)
                }
                if path.hasSuffix("/family/id") {
                    return (Data(#"{"family_id":"\#(testFamilyIdHex)"}"#.utf8),
                            HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!)
                }
                if path.hasSuffix("/neighborhoods/create") {
                    return (Data(#"{"neighborhood_dataset":"hood","clan_config":{"neighborhood_name":"Oak","neighborhood_founder_pubkey":"\#(myHex)","neighborhood_id":"4444444444444444444444444444444444444444444444444444444444444444","founded_at":1,"signature":"sig"}}"#.utf8),
                            HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!)
                }
                if path.hasSuffix("/family/roles") {
                    return (Data("{\"members\":[{\"member_pubkey\":\"\(myHex)\",\"username\":\"Me\",\"role\":\"founder\"}]}".utf8),
                            HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!)
                }
                return (Data(#"{"users":[]}"#.utf8),
                        HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!)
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
                    .appendingPathComponent("tw-hoodtile-\(UUID().uuidString).json")),
            configuration: client.configuration,
            familyStore: families)
        await model.bootstrap()
        let before = model.activeFamilyId
        await model.frontDoor.foundNeighborhood(named: "Oak")
        XCTAssertEqual(model.activeFamilyId, before)
        XCTAssertEqual(model.families.count, 1)
        XCTAssertFalse(model.families.contains(where: \.isClan))
    }

    @MainActor
    func testNeighborhoodRefreshOmitsHouseholdLoadSteps() async throws {
        final class Seen: @unchecked Sendable { var paths: [String] = [] }
        let seen = Seen()
        let member = try SodiumKit.generateSignKeyPair()
        let device = try SodiumKit.generateSignKeyPair()
        let myHex = member.publicKey.twHex
        let hoodBase = "https://home.test/api/d/hood"
        let client = TinyWebClient(
            configuration: TinyWebClientConfiguration(
                baseURL: URL(string: "https://home.test/api")!, apiKey: "k"),
            transport: { request in
                seen.paths.append(request.url?.path ?? "")
                let path = request.url?.path ?? ""
                if path.hasSuffix("/family/roles") {
                    return (Data("{\"members\":[{\"member_pubkey\":\"\(myHex)\",\"username\":\"Me\",\"role\":\"founder\"}]}".utf8),
                            HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!)
                }
                return (Data(#"{"users":[]}"#.utf8),
                        HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!)
            },
            now: { Date(timeIntervalSince1970: 1_700_000_000) })
        let families = FamilyStore.inMemory(legacyStore: nil)
        let meta = EnrollmentMeta(
            displayName: "Me", deviceLabel: "Phone",
            memberPubkey: myHex, devicePubkey: device.publicKey.twHex,
            phase: .enrolled)
        let record = FamilyRecord(
            nodeURLString: "https://home.test/api", meta: meta,
            memberSeed: member.seed, deviceSeed: device.seed, kind: .home,
            neighborhoodMemberships: [NeighborhoodMembership(hoodBaseURLString: hoodBase)])
        _ = try families.addFamily(record)
        let manager = EnrollmentManager(
            store: families.store(for: record.id), client: client, now: { 1_700_000_000 })
        let model = AppModel(
            enrollmentManager: manager,
            groupSessions: GroupSessionManager(
                identityProvider: { try manager.identity() },
                stateFileURL: FileManager.default.temporaryDirectory
                    .appendingPathComponent("tw-hoodtile-refresh-\(UUID().uuidString).json")),
            configuration: client.configuration,
            familyStore: families)
        // The stub answers most loads with the wrong shape; retry at once.
        model.refreshStepSleep = { _ in }
        await model.bootstrap()
        // The family's own call check runs every 2s; only the
        // neighborhood's requests are counted here.
        model.calls.stopCallPolling()
        seen.paths.removeAll()
        let hood = try XCTUnwrap(model.neighborhoodModel(hoodBaseURLString: hoodBase))
        await hood.refreshAll()
        // The house-only loaders themselves refuse to run here.
        await hood.loadHouseholdMembers()
        await hood.choreChart.loadChores()
        await hood.location.loadLocations()
        XCTAssertFalse(seen.paths.isEmpty)
        XCTAssertEqual(seen.paths.filter { !$0.contains("/d/hood/") }, [])
        XCTAssertFalse(seen.paths.contains { $0.hasSuffix("/household/config") })
        XCTAssertFalse(seen.paths.contains { $0.hasSuffix("/household/devices") })
        XCTAssertFalse(seen.paths.contains { $0.hasSuffix("/chores") })
        XCTAssertFalse(seen.paths.contains { $0.hasSuffix("/locations") })
    }

    @MainActor
    func testHomeAndNeighborhoodNeverShareClientStateOrWrites() async throws {
        final class Seen: @unchecked Sendable { var paths: [String] = [] }
        let seen = Seen()
        let member = try SodiumKit.generateSignKeyPair()
        let device = try SodiumKit.generateSignKeyPair()
        let myHex = member.publicKey.twHex
        let hoodBase = "https://home.test/api/d/hood"
        let client = TinyWebClient(
            configuration: TinyWebClientConfiguration(
                baseURL: URL(string: "https://home.test/api")!, apiKey: "k"),
            transport: { request in
                // Posts only: the call poll reads on its own clock.
                if request.httpMethod == "POST" { seen.paths.append(request.url?.path ?? "") }
                let path = request.url?.path ?? ""
                if path.hasSuffix("/family/roles") {
                    return (Data("{\"members\":[{\"member_pubkey\":\"\(myHex)\",\"username\":\"Me\",\"role\":\"founder\"}]}".utf8),
                            HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!)
                }
                if path.hasSuffix("/users") {
                    let name = path.contains("/d/hood/") ? "Neighbor" : "Housemate"
                    return (Data("{\"users\":[{\"pubkey\":\"bb22\",\"username\":\"\(name)\"}]}".utf8),
                            HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!)
                }
                return (Data(#"{"users":[]}"#.utf8),
                        HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!)
            },
            now: { Date(timeIntervalSince1970: 1_700_000_000) })
        let families = FamilyStore.inMemory(legacyStore: nil)
        let meta = EnrollmentMeta(
            displayName: "Me", deviceLabel: "Phone",
            memberPubkey: myHex, devicePubkey: device.publicKey.twHex,
            phase: .enrolled)
        let record = FamilyRecord(
            nodeURLString: "https://home.test/api", meta: meta,
            memberSeed: member.seed, deviceSeed: device.seed, kind: .home,
            neighborhoodMemberships: [NeighborhoodMembership(hoodBaseURLString: hoodBase)])
        _ = try families.addFamily(record)
        let manager = EnrollmentManager(
            store: families.store(for: record.id), client: client, now: { 1_700_000_000 })
        let model = AppModel(
            enrollmentManager: manager,
            groupSessions: GroupSessionManager(
                identityProvider: { try manager.identity() },
                stateFileURL: FileManager.default.temporaryDirectory
                    .appendingPathComponent("tw-hoodtile-leave-\(UUID().uuidString).json")),
            configuration: client.configuration,
            familyStore: families)
        await model.bootstrap()
        let homeClient = try XCTUnwrap(model.signedClient)
        let hood = try XCTUnwrap(model.neighborhoodModel(hoodBaseURLString: hoodBase))
        XCTAssertTrue(model.neighborhoodModel(hoodBaseURLString: hoodBase) === hood)
        XCTAssertEqual(homeClient.baseURLString, "https://home.test/api")
        XCTAssertEqual(hood.signedClient?.baseURLString, hoodBase)

        // Both refresh at once; each keeps its own people.
        model.showError("home banner")
        XCTAssertNil(hood.errorMessage)
        async let homeRefresh: Void = model.refreshAll()
        async let hoodRefresh: Void = hood.refreshAll()
        _ = await (homeRefresh, hoodRefresh)
        XCTAssertEqual(model.users.map(\.username), ["Housemate"])
        XCTAssertEqual(hood.users.map(\.username), ["Neighbor"])

        // Reading the client through the guarded accessor never
        // moves either model to the other dataset.
        XCTAssertTrue(try model.activeSignedClient() === homeClient)
        XCTAssertEqual(try hood.activeSignedClient().baseURLString, hoodBase)

        // A post from each lands only on its own dataset.
        let photo = String(repeating: "ab", count: 32)
        seen.paths.removeAll()
        await hood.photoWall.sendFeedComment(blobIdHex: photo, text: "Block party")
        XCTAssertFalse(seen.paths.isEmpty)
        XCTAssertTrue(seen.paths.allSatisfy { $0.contains("/d/hood/") })
        seen.paths.removeAll()
        await model.photoWall.sendFeedComment(blobIdHex: photo, text: "Dinner")
        XCTAssertFalse(seen.paths.isEmpty)
        XCTAssertFalse(seen.paths.contains { $0.contains("/d/hood/") })
        XCTAssertNotEqual(model.houseFamilyId, hood.houseFamilyId)
    }

    @MainActor
    func testMigrationFailureSurfacesError() async throws {
        let member = try SodiumKit.generateSignKeyPair()
        let device = try SodiumKit.generateSignKeyPair()
        let myHex = member.publicKey.twHex
        let client = TinyWebClient(
            configuration: TinyWebClientConfiguration(
                baseURL: URL(string: "https://home.test/api")!, apiKey: "k"),
            transport: { request in
                let path = request.url?.path ?? ""
                if path.hasSuffix("/family/roles") {
                    return (Data("{\"members\":[{\"member_pubkey\":\"\(myHex)\",\"username\":\"Me\",\"role\":\"founder\"}]}".utf8),
                            HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!)
                }
                return (Data(#"{"users":[]}"#.utf8),
                        HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!)
            },
            now: { Date(timeIntervalSince1970: 1_700_000_000) })
        let persisting = HoodTileFailingPersisting()
        let families = try FamilyStore(persisting: persisting, legacyStore: nil)
        let meta = EnrollmentMeta(
            displayName: "Me", deviceLabel: "Phone",
            memberPubkey: myHex, devicePubkey: device.publicKey.twHex,
            phase: .enrolled)
        _ = try families.addFamily(FamilyRecord(
            nodeURLString: "https://home.test/api", meta: meta,
            memberSeed: member.seed, deviceSeed: device.seed, kind: .home))
        let homeId = try XCTUnwrap(families.activeFamilyId)
        _ = try families.addFamily(FamilyRecord(
            nodeURLString: "https://home.test/api/d/hood", meta: meta, kind: .clan),
            makeActive: false)
        persisting.failureArmed = true
        let manager = EnrollmentManager(
            store: families.store(for: homeId), client: client, now: { 1_700_000_000 })
        let model = AppModel(
            enrollmentManager: manager,
            groupSessions: GroupSessionManager(
                identityProvider: { try manager.identity() },
                stateFileURL: FileManager.default.temporaryDirectory
                    .appendingPathComponent("tw-hoodtile-migration-\(UUID().uuidString).json")),
            configuration: client.configuration,
            familyStore: families)
        await model.bootstrap()
        XCTAssertTrue(model.errorMessage?.contains("could not be moved") == true)
        XCTAssertTrue(model.families.contains(where: \.isClan))
    }

    @MainActor
    func testRoomsOpenedInNeighborhoodStayInNeighborhood() async throws {
        let member = try SodiumKit.generateSignKeyPair()
        let device = try SodiumKit.generateSignKeyPair()
        let myHex = member.publicKey.twHex
        let hoodBase = "https://home.test/api/d/hood"
        let client = TinyWebClient(
            configuration: TinyWebClientConfiguration(
                baseURL: URL(string: "https://home.test/api")!, apiKey: "k"),
            transport: { request in
                let path = request.url?.path ?? ""
                if path.hasSuffix("/family/roles") {
                    return (Data("{\"members\":[{\"member_pubkey\":\"\(myHex)\",\"username\":\"Me\",\"role\":\"founder\"}]}".utf8),
                            HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!)
                }
                return (Data(#"{"users":[]}"#.utf8),
                        HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!)
            },
            now: { Date(timeIntervalSince1970: 1_700_000_000) })
        let families = FamilyStore.inMemory(legacyStore: nil)
        let meta = EnrollmentMeta(
            displayName: "Me", deviceLabel: "Phone",
            memberPubkey: myHex, devicePubkey: device.publicKey.twHex,
            phase: .enrolled)
        let record = FamilyRecord(
            nodeURLString: "https://home.test/api", meta: meta,
            memberSeed: member.seed, deviceSeed: device.seed, kind: .home,
            neighborhoodMemberships: [NeighborhoodMembership(hoodBaseURLString: hoodBase)])
        _ = try families.addFamily(record)
        let manager = EnrollmentManager(
            store: families.store(for: record.id), client: client, now: { 1_700_000_000 })
        let model = AppModel(
            enrollmentManager: manager,
            groupSessions: GroupSessionManager(
                identityProvider: { try manager.identity() },
                stateFileURL: FileManager.default.temporaryDirectory
                    .appendingPathComponent("tw-hoodtile-path-\(UUID().uuidString).json")),
            configuration: client.configuration,
            familyStore: families)
        await model.bootstrap()
        model.go(to: [.neighborhood(hoodBase)], in: .more)
        let hood = try XCTUnwrap(model.neighborhoodModel(hoodBaseURLString: hoodBase))
        await hood.refreshAll()
        XCTAssertEqual(model.path(in: .more), [.neighborhood(hoodBase)])
        XCTAssertEqual(hood.destination(.photoWall), .inNeighborhood(hoodBase, .photoWall))
        XCTAssertEqual(model.destination(.photoWall), .photoWall)
    }
}

/// Persistence that saves until armed, then fails every save:
/// lets a test set up legacy clan state, then fail the
/// bootstrap migration's writes.
private final class HoodTileFailingPersisting: FamilyPersisting {
    enum StubError: Error { case saveFailed }
    private var saved: FamilyPersistedState?
    private let lock = NSLock()
    var failureArmed = false

    func loadState() throws -> FamilyPersistedState? {
        lock.lock(); defer { lock.unlock() }
        return saved
    }

    func saveState(_ state: FamilyPersistedState) throws {
        lock.lock(); defer { lock.unlock() }
        if failureArmed { throw StubError.saveFailed }
        saved = state
    }

    func eraseState() throws {
        lock.lock(); defer { lock.unlock() }
        saved = nil
    }
}
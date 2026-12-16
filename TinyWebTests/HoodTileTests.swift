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
                if path.hasSuffix("/neighborhood/found") {
                    return (Data(#"{"clan_config":{"neighborhood_name":"Oak","neighborhood_founder_pubkey":"\#(myHex)","household_id":"\#(myHex)","founding_household_name":"Smiths","founded_at":1,"signature":"sig"}}"#.utf8),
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
        await model.foundNeighborhood(named: "Oak")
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
        await model.bootstrap()
        seen.paths.removeAll()
        await model.enterNeighborhood(try XCTUnwrap(record.neighborhoodMemberships.first))
        await model.refreshAll()
        XCTAssertFalse(seen.paths.contains { $0.hasSuffix("/household/config") })
        XCTAssertFalse(seen.paths.contains { $0.hasSuffix("/household/devices") })
        XCTAssertFalse(seen.paths.contains { $0.hasSuffix("/chores") })
        XCTAssertFalse(seen.paths.contains { $0.hasSuffix("/locations") })
    }

    @MainActor
    func testLeaveNeighborhoodReloadsHomeState() async throws {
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
                    .appendingPathComponent("tw-hoodtile-leave-\(UUID().uuidString).json")),
            configuration: client.configuration,
            familyStore: families)
        await model.bootstrap()
        let homeClient = try XCTUnwrap(model.signedClient)
        await model.enterNeighborhood(try XCTUnwrap(record.neighborhoodMemberships.first))
        XCTAssertTrue(model.isInNeighborhoodView)
        XCTAssertFalse(model.signedClient === homeClient)
        seen.paths.removeAll()
        await model.leaveNeighborhoodViewAndReloadHome()
        XCTAssertFalse(model.isInNeighborhoodView)
        XCTAssertTrue(model.signedClient === homeClient)
        XCTAssertTrue(seen.paths.contains { $0.hasSuffix("/household/config") })
        XCTAssertTrue(seen.paths.contains { $0.hasSuffix("/household/devices") })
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
    func testEnterAndLeavePreserveNavigationPath() async throws {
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
        // The tile push puts the neighborhood destination on the
        // live path before the appear-task enters: entering must
        // not mutate the path that presented it, and leaving must
        // not touch the path either (the pop already happened).
        model.housePath = [.neighborhood(hoodBase)]
        await model.enterNeighborhood(try XCTUnwrap(record.neighborhoodMemberships.first))
        XCTAssertTrue(model.isInNeighborhoodView)
        XCTAssertEqual(model.housePath, [.neighborhood(hoodBase)])
        await model.leaveNeighborhoodViewAndReloadHome()
        XCTAssertFalse(model.isInNeighborhoodView)
        XCTAssertEqual(model.housePath, [.neighborhood(hoodBase)])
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
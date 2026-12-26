import XCTest
@testable import TinyWeb

/// One manifest owns switch + forget (brief
/// `briefs/BRIEF-shim-switchforget-ios`; mirror of Android
/// `FamilyStateManifestTest`). Pure-manifest tests run against a
/// throwaway `UserDefaults` suite; the switch test drives a real
/// `PhoneModel` over the MultiFamilyTests stub pattern.
final class FamilyStateManifestTests: XCTestCase {

    private var suites: [String] = []

    override func setUp() {
        super.setUp()
        SodiumKit.initialize()
    }

    override func tearDown() {
        for suite in suites {
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        suites = []
        super.tearDown()
    }

    private func freshDefaults() -> UserDefaults {
        let suite = "tw-manifest-\(UUID().uuidString)"
        suites.append(suite)
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    // MARK: Legacy adoption (one-way copy + delete)

    func testCrazySaltAdoptionCopiesAndDeletesLegacy() {
        let defaults = freshDefaults()
        let familyId = "FAM-A"
        defaults.set("aabb", forKey: FamilyStateManifest.legacyCrazySaltKey(gameIdHex: "AB12"))

        let adopted = FamilyStateManifest.namespacedOrAdoptLegacy(
            defaults: defaults,
            namespacedKey: FamilyStateManifest.crazySaltKey(familyId: familyId, gameIdHex: "ab12"),
            legacyKey: FamilyStateManifest.legacyCrazySaltKey(gameIdHex: "ab12"))

        XCTAssertEqual(adopted, "aabb")
        XCTAssertEqual(
            defaults.string(forKey: FamilyStateManifest.crazySaltKey(
                familyId: familyId, gameIdHex: "ab12")), "aabb")
        XCTAssertNil(defaults.string(forKey: FamilyStateManifest.legacyCrazySaltKey(gameIdHex: "ab12")))
    }

    func testBattleshipNamespacedWinsAndDeletesSupersededLegacy() {
        let defaults = freshDefaults()
        let familyId = "FAM-A"
        let gameId = "cd34"
        defaults.set("1111", forKey: FamilyStateManifest.legacyBattleshipSaltKey(gameIdHex: gameId))
        defaults.set("2222", forKey: FamilyStateManifest.legacyBattleshipFleetKey(gameIdHex: gameId))
        defaults.set("3333", forKey: FamilyStateManifest.battleshipSaltKey(
            familyId: familyId, gameIdHex: gameId))

        let salt = FamilyStateManifest.namespacedOrAdoptLegacy(
            defaults: defaults,
            namespacedKey: FamilyStateManifest.battleshipSaltKey(familyId: familyId, gameIdHex: gameId),
            legacyKey: FamilyStateManifest.legacyBattleshipSaltKey(gameIdHex: gameId))
        let fleet = FamilyStateManifest.namespacedOrAdoptLegacy(
            defaults: defaults,
            namespacedKey: FamilyStateManifest.battleshipFleetKey(familyId: familyId, gameIdHex: gameId),
            legacyKey: FamilyStateManifest.legacyBattleshipFleetKey(gameIdHex: gameId))

        // Owner-keyed wins; the superseded legacy salt is deleted,
        // the fleet is adopted (copied + legacy deleted).
        XCTAssertEqual(salt, "3333")
        XCTAssertNil(defaults.string(forKey: FamilyStateManifest.legacyBattleshipSaltKey(gameIdHex: gameId)))
        XCTAssertEqual(fleet, "2222")
        XCTAssertEqual(
            defaults.string(forKey: FamilyStateManifest.battleshipFleetKey(
                familyId: familyId, gameIdHex: gameId)), "2222")
        XCTAssertNil(defaults.string(forKey: FamilyStateManifest.legacyBattleshipFleetKey(gameIdHex: gameId)))
    }

    func testMissingSecretStaysMissing() {
        let defaults = freshDefaults()
        let namespaced = FamilyStateManifest.crazySaltKey(familyId: "FAM-A", gameIdHex: "ef56")
        let result = FamilyStateManifest.namespacedOrAdoptLegacy(
            defaults: defaults,
            namespacedKey: namespaced,
            legacyKey: FamilyStateManifest.legacyCrazySaltKey(gameIdHex: "ef56"))
        XCTAssertNil(result)
        XCTAssertNil(defaults.string(forKey: namespaced))
    }

    // MARK: Per-family erase

    func testEraseFamilyDurableStateLeavesOtherFamilyIntact() {
        let defaults = freshDefaults()
        let famA = "FAM-A"
        let famB = "FAM-B"
        let when = Date(timeIntervalSince1970: 1_700_000_000)

        for familyId in [famA, famB] {
            defaults.set("aa", forKey: FamilyStateManifest.crazySaltKey(
                familyId: familyId, gameIdHex: "1111"))
            defaults.set("bb", forKey: FamilyStateManifest.battleshipSaltKey(
                familyId: familyId, gameIdHex: "2222"))
            defaults.set("cc", forKey: FamilyStateManifest.battleshipFleetKey(
                familyId: familyId, gameIdHex: "2222"))
            PhotoWallSeenStore(defaults: defaults).markSeen(familyId: familyId, marker: "42:abab")
            HouseBadgeStore(defaults: defaults).markEntered(
                familyId: familyId, room: .livingRoom, at: when)
            MissedCallStore(defaults: defaults).markMissed(
                familyId: familyId, memberHex: "deadbeef", at: when)
            AnnouncementDismissStore(defaults: defaults).dismiss(
                familyId: familyId, announcementId: "ann-1")
            defaults.set("inv", forKey: FamilyStateManifest.parentInviteKey(
                familyKey: familyId, suffix: "id"))
            defaults.set(1_700_000_000.0, forKey: FamilyStateManifest.parentInviteKey(
                familyKey: familyId, suffix: "createdAt"))
        }
        let locationStore = LocationSharingStore(defaults: defaults)
        let sharing = LocationSharingPreferences(mode: .always, precise: false)
        for familyId in [famA, famB] {
            locationStore.save(sharing, familyId: familyId)
            defaults.set(true, forKey: FamilyStateManifest.joinedLobbyKey(familyId: familyId))
        }

        FamilyStateManifest.eraseFamilyDurableState(defaults: defaults, familyId: famA)

        // Family A: every durable key gone.
        XCTAssertNil(defaults.string(forKey: FamilyStateManifest.crazySaltKey(
            familyId: famA, gameIdHex: "1111")))
        XCTAssertNil(defaults.string(forKey: FamilyStateManifest.battleshipSaltKey(
            familyId: famA, gameIdHex: "2222")))
        XCTAssertNil(defaults.string(forKey: FamilyStateManifest.battleshipFleetKey(
            familyId: famA, gameIdHex: "2222")))
        XCTAssertNil(PhotoWallSeenStore(defaults: defaults).marker(familyId: famA))
        XCTAssertNil(HouseBadgeStore(defaults: defaults).lastEntered(
            familyId: famA, room: .livingRoom))
        XCTAssertFalse(MissedCallStore(defaults: defaults).hasMissed(
            familyId: famA, memberHex: "deadbeef"))
        XCTAssertNil(AnnouncementDismissStore(defaults: defaults).dismissedAnnouncementId(
            familyId: famA))
        XCTAssertNil(defaults.string(forKey: FamilyStateManifest.parentInviteKey(
            familyKey: famA, suffix: "id")))
        XCTAssertNil(defaults.object(forKey: FamilyStateManifest.parentInviteKey(
            familyKey: famA, suffix: "createdAt")))

        // Family B: untouched.
        XCTAssertEqual(defaults.string(forKey: FamilyStateManifest.crazySaltKey(
            familyId: famB, gameIdHex: "1111")), "aa")
        XCTAssertEqual(PhotoWallSeenStore(defaults: defaults).marker(familyId: famB), "42:abab")
        XCTAssertEqual(
            HouseBadgeStore(defaults: defaults).lastEntered(familyId: famB, room: .livingRoom), when)
        XCTAssertTrue(MissedCallStore(defaults: defaults).hasMissed(
            familyId: famB, memberHex: "deadbeef"))
        XCTAssertEqual(
            AnnouncementDismissStore(defaults: defaults).dismissedAnnouncementId(
                familyId: famB), "ann-1")
        XCTAssertEqual(defaults.string(forKey: FamilyStateManifest.parentInviteKey(
            familyKey: famB, suffix: "id")), "inv")

        // Sharing is each family's own: A's is gone, B's stands.
        XCTAssertEqual(locationStore.load(familyId: famA), .defaults)
        XCTAssertEqual(locationStore.load(familyId: famB), sharing)
        XCTAssertFalse(defaults.bool(forKey: FamilyStateManifest.joinedLobbyKey(familyId: famA)))
        XCTAssertTrue(defaults.bool(forKey: FamilyStateManifest.joinedLobbyKey(familyId: famB)))
    }

    // MARK: TURN caches + blob cache keying

    func testTurnCachesAreIsolatedPerFamilyAndEraseCleanly() {
        let caches = FamilyStateManifest.TurnCaches()
        // Stored now: these caches run on the real clock.
        caches.cacheFor(familyId: "FAM-A").store(
            [IceServerConfig(urls: ["turn:a.test"])])
        caches.cacheFor(familyId: "FAM-B").store(
            [IceServerConfig(urls: ["turn:b.test"])])

        XCTAssertEqual(
            caches.cacheFor(familyId: "FAM-A").cachedServersIfFresh()?.first?.urls,
            ["turn:a.test"])
        XCTAssertEqual(
            caches.cacheFor(familyId: "FAM-B").cachedServersIfFresh()?.first?.urls,
            ["turn:b.test"])

        caches.eraseFamily("FAM-A")
        XCTAssertFalse(caches.cacheFor(familyId: "FAM-A").hasFreshCache)
        XCTAssertTrue(caches.cacheFor(familyId: "FAM-B").hasFreshCache)
    }

    func testBlobCacheKeyingAndErase() {
        var cache: [String: Data] = [
            FamilyStateManifest.blobCacheKey(familyId: "FAM-A", blobId: "AA11"): Data([1]),
            FamilyStateManifest.blobCacheKey(familyId: "FAM-B", blobId: "aa11"): Data([2]),
            "legacyblob": Data([3]),
        ]
        XCTAssertEqual(
            FamilyStateManifest.blobCacheKey(familyId: "FAM-A", blobId: "AA11"), "FAM-A:aa11")
        XCTAssertEqual(
            FamilyStateManifest.familyIdOfBlobCacheKey("FAM-A:aa11"), "FAM-A")
        XCTAssertEqual(FamilyStateManifest.blobIdOfBlobCacheKey("FAM-A:aa11"), "aa11")
        XCTAssertNil(FamilyStateManifest.familyIdOfBlobCacheKey("legacyblob"))

        FamilyStateManifest.eraseBlobCacheEntries(cache: &cache, familyId: "FAM-A")

        XCTAssertNil(cache[FamilyStateManifest.blobCacheKey(familyId: "FAM-A", blobId: "aa11")])
        XCTAssertEqual(
            cache[FamilyStateManifest.blobCacheKey(familyId: "FAM-B", blobId: "aa11")], Data([2]))
        // Legacy unkeyed entries have no owner and are left in
        // place (unreachable: reads only resolve owner-keyed names).
        XCTAssertEqual(cache["legacyblob"], Data([3]))
    }

    // MARK: Switch projection (AppModel over stub transport)

    private func stubClient(
        handler: @escaping (URLRequest) -> (status: Int, body: Data)
    ) -> TinyWebClient {
        TinyWebClient(
            configuration: TinyWebClientConfiguration(
                baseURL: URL(string: "https://node-a.test/api")!,
                apiKey: "unit-test-key"
            ),
            transport: { request in
                let reply = stubTurn.withLock { handler(request) }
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

    /// Minimal two-box stub (MultiFamilyTests pattern): each box
    /// lists only its own person; everything else 404s, which the
    /// loaders tolerate as warnings.
    private func twoBoxClient() -> TinyWebClient {
        stubClient { request in
            let path = request.url?.path ?? ""
            let host = request.url?.host ?? ""
            if path.hasSuffix("/users") {
                let personName = host == "node-b.test" ? "Bee Person" : "Ay Person"
                return (200, Data("{\"users\":[{\"pubkey\":\"pk-\(host)\",\"username\":\"\(personName)\"}]}".utf8))
            }
            if path.hasSuffix("/messages/conversations") {
                return (200, Data())
            }
            if path.hasSuffix("/groups") {
                return (200, Data(#"{"groups":[]}"#.utf8))
            }
            if path.hasSuffix("/events") {
                return (200, Data(#"[]"#.utf8))
            }
            if path.hasSuffix("/household/config") {
                return (404, Data(#"{"error":"no config"}"#.utf8))
            }
            return (404, Data(#"{"error":"unexpected"}"#.utf8))
        }
    }

    @MainActor
    private func makeModel(
        familyStore: FamilyStore,
        manager: EnrollmentManager,
        client: TinyWebClient
    ) -> AppModel {
        let sessions = GroupSessionManager(
            identityProvider: { try manager.identity() },
            stateFileURL: FileManager.default.temporaryDirectory
                .appendingPathComponent("tw-manifest-\(UUID().uuidString).json")
        )
        return AppModel(
            enrollmentManager: manager,
            groupSessions: sessions,
            configuration: client.configuration,
            familyStore: familyStore
        )
    }

    private func enrolledRecord(
        nodeURL: String, displayName: String
    ) throws -> FamilyRecord {
        let member = try SodiumKit.generateSignKeyPair()
        let device = try SodiumKit.generateSignKeyPair()
        let meta = EnrollmentMeta(
            displayName: displayName,
            deviceLabel: "iPhone",
            memberPubkey: member.publicKey.twHex,
            devicePubkey: device.publicKey.twHex,
            phase: .enrolled)
        return FamilyRecord(
            nodeURLString: nodeURL, meta: meta,
            memberSeed: member.seed, deviceSeed: device.seed)
    }

    /// Nothing one family was showing appears on another, and the
    /// family left keeps what it had loaded.
    @MainActor
    func testSwitchShowsTheOtherFamilysOwnModel() async throws {
        let families = FamilyStore.inMemory(legacyStore: InMemoryEnrollmentStore())
        let recordA = try enrolledRecord(
            nodeURL: "https://node-a.test/api", displayName: "Ay Name")
        let recordB = try enrolledRecord(
            nodeURL: "https://node-b.test/api", displayName: "Bee Name")
        _ = try families.addFamily(recordA)
        _ = try families.addFamily(recordB, makeActive: false)

        let client = twoBoxClient()
        let managerA = EnrollmentManager(
            store: families.store(for: recordA.id), client: client,
            now: { 1_700_000_000 })
        let phone = PhoneModel(first: makeModel(familyStore: families, manager: managerA, client: client))
        await phone.model.bootstrap()
        XCTAssertEqual(phone.model.users.map(\.username), ["Ay Person"])

        let modelA = phone.model
        phone.model.errorMessage = "junk-A"
        phone.model.warningMessage = "junk-A"
        phone.model.tv.tvNotice = "junk-A"
        phone.model.intercom.intercomNotice = "junk-A"
        phone.model.choreChart.choreNotice = "junk-A"
        phone.model.missedCalls.voiceNoteOffer = VoiceNoteOffer(callIdHex: "aa", partnerHex: "bb")
        phone.model.remoteInvites.remoteInviteWords = ["w1"]
        phone.model.joining.displayNameDraft = "Draft Name"

        await phone.model.switchFamily(id: recordB.id)

        // Re-derived from B's record; B's data loaded.
        XCTAssertEqual(phone.model.meta?.displayName, "Bee Name")
        XCTAssertEqual(phone.model.users.map(\.username), ["Bee Person"])
        XCTAssertNil(phone.model.tv.tvNotice)
        XCTAssertNil(phone.model.intercom.intercomNotice)
        XCTAssertNil(phone.model.choreChart.choreNotice)
        XCTAssertNil(phone.model.missedCalls.voiceNoteOffer)
        XCTAssertNil(phone.model.remoteInvites.remoteInviteWords)
        XCTAssertFalse(phone.model.calls.callPhase.isActive)
        XCTAssertTrue(phone.model.people.monitoringFlagCounts.isEmpty)
        XCTAssertFalse(phone.model.people.isChangingFamilyMonitoring)
        XCTAssertFalse(phone.model.isLoading)
        // Banner junk never carries across (sentinel: cleared or
        // replaced by B-side loader output, never "junk-A").
        XCTAssertNotEqual(phone.model.errorMessage, "junk-A")
        XCTAssertNotEqual(phone.model.warningMessage, "junk-A")
        XCTAssertEqual(phone.model.joining.displayNameDraft, "")
        // A still has its own people and its own drafts.
        XCTAssertEqual(modelA.users.map(\.username), ["Ay Person"])
        XCTAssertEqual(modelA.joining.displayNameDraft, "Draft Name")
        // ... except the words that may never outlive their screen.
        XCTAssertNil(modelA.remoteInvites.remoteInviteWords)
    }
}

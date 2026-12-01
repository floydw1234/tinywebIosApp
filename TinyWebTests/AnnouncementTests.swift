import XCTest
@testable import TinyWeb

/// House intercom (type 179): JSON payload contract, envelope
/// round-trip, server-shaped decode, merge/dismiss helpers, and
/// client fetch shape.
final class AnnouncementTests: XCTestCase {

    override func setUp() {
        super.setUp()
        SodiumKit.initialize()
    }

    private func identity() throws -> TinyWebIdentity {
        let member = try SodiumKit.signKeyPair(seed: twFill(0x81, 32))
        let device = try SodiumKit.signKeyPair(seed: twFill(0x82, 32))
        return TinyWebIdentity(member: member, device: device)
    }

    func testPayloadBytesAreExactBoxJSON() throws {
        let payload = try Announcements.encodePayload(text: "Dinner at 5:30")
        XCTAssertEqual(String(decoding: payload, as: UTF8.self), #"{"text":"Dinner at 5:30"}"#)
        XCTAssertEqual(payload, Data(#"{"text":"Dinner at 5:30"}"#.utf8))
    }

    func testEnvelopeRoundTripsThroughDecode() throws {
        let identity = try identity()
        let bytes = try Announcements.buildEnvelope(
            text: "Homework at seven.",
            identity: identity, now: 1_700_000_100
        )
        let envelope = try Envelope(decoding: bytes)
        XCTAssertEqual(envelope.header.contentType, TinyWebContentType.announcement)
        XCTAssertEqual(envelope.header.timestamp, 1_700_000_100)
        XCTAssertEqual(envelope.header.senderPubkey, identity.device.publicKey)
        XCTAssertEqual(
            String(decoding: envelope.payloadCiphertext, as: UTF8.self),
            #"{"text":"Homework at seven."}"#)
        XCTAssertTrue(Announcements.verifyEnvelope(envelope))
        let payload = try Announcements.payload(inEnvelopeBytes: bytes)
        XCTAssertEqual(payload.text, "Homework at seven.")
        let node = try XCTUnwrap(Announcements.nodeAnnouncement(inEnvelopeBytes: bytes))
        XCTAssertEqual(node.text, "Homework at seven.")
        XCTAssertEqual(node.created_at, 1_700_000_100)
        XCTAssertEqual(node.device_pubkey, identity.device.publicKey.twHex)
        // The envelope carries no member pubkey; AppModel resolves
        // it from the household roster by device pubkey.
        XCTAssertEqual(node.member_pubkey, "")
        XCTAssertEqual(node.announcement_id, "")
    }

    /// Server-shaped fixture: JSON payload, envelope signature
    /// only (no record-internal signature), exactly as the box's
    /// `build_house_announcement_envelope_with_keys` emits it.
    func testServerShapedEnvelopeDecodesToNodeAnnouncement() throws {
        let identity = try identity()
        let payload = try Announcements.encodePayload(text: "Dinner at 5:30")
        let header = EnvelopeHeader(
            version: 1,
            contentType: TinyWebContentType.announcement,
            schemaVersion: 1,
            timestamp: 1_700_000_200,
            senderPubkey: identity.device.publicKey,
            recipientsPubkey: [],
            groupId: nil
        )
        let digest = try Digests.envelopeDigest(header: header, ciphertext: payload)
        let signature = try SodiumKit.signDetached(
            message: digest, secretKey: identity.device.secretKey)
        let fixture = Envelope(
            header: header,
            payloadNonce: Data(repeating: 0, count: 24),
            ephemeralPubkey: identity.device.publicKey,
            payloadCiphertext: payload,
            keywraps: [],
            signature: signature
        ).encoded()
        let node = try XCTUnwrap(Announcements.nodeAnnouncement(inEnvelopeBytes: fixture))
        XCTAssertEqual(node.text, "Dinner at 5:30")
        XCTAssertEqual(node.created_at, 1_700_000_200)
        XCTAssertEqual(node.device_pubkey, identity.device.publicKey.twHex)
    }

    func testEndpointAndRecentPathsDedupeToOne() throws {
        let identity = try identity()
        let bytes = try Announcements.buildEnvelope(
            text: "dinner", identity: identity, now: 100)
        var recent = try XCTUnwrap(Announcements.nodeAnnouncement(inEnvelopeBytes: bytes))
        // AppModel resolves the member from the roster by device.
        recent.member_pubkey = identity.member.publicKey.twHex
        let endpoint = NodeAnnouncement(
            text: "dinner",
            member_pubkey: identity.member.publicKey.twHex,
            device_pubkey: identity.device.publicKey.twHex,
            created_at: 100)
        XCTAssertEqual(recent.id, endpoint.id)
        XCTAssertEqual(Announcements.merge([endpoint], with: [recent]).count, 1)
    }

    func testParentDetectionFromFlatRoles() {
        // Flat roles decide parenthood; parent links are ignored,
        // so a founder with a recorded parent is still a parent and
        // a plain user with no parents is not.
        let roles = [
            FamilyMemberRole(member: "aa", name: "Mom", role: .founder),
            FamilyMemberRole(member: "bb", name: "Kid", role: .user),
            FamilyMemberRole(member: "cc", name: "Gran", role: .superUser),
        ]
        XCTAssertTrue(HouseholdMembers.isParent(memberHex: "aa", in: roles))
        XCTAssertFalse(HouseholdMembers.isParent(memberHex: "bb", in: roles))
        XCTAssertTrue(HouseholdMembers.isParent(memberHex: "cc", in: roles))
        XCTAssertFalse(HouseholdMembers.isParent(memberHex: "dd", in: roles))
    }

    func testBannerDismissesOnlyMatchingNewest() {
        let a = NodeAnnouncement(
            announcement_id: "01", text: "old", member_pubkey: "aa", created_at: 1)
        let b = NodeAnnouncement(
            announcement_id: "02", text: "new", member_pubkey: "aa", created_at: 2)
        let list = [b, a]
        XCTAssertEqual(
            HouseAnnouncements.bannerCandidate(announcements: list, dismissedId: nil)?.announcement_id,
            "02")
        XCTAssertNil(
            HouseAnnouncements.bannerCandidate(announcements: list, dismissedId: "02"))
        XCTAssertEqual(
            HouseAnnouncements.bannerCandidate(announcements: list, dismissedId: "01")?.announcement_id,
            "02")
    }

    func testDismissStorePerFamily() {
        let suite = "announce-dismiss-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = AnnouncementDismissStore(defaults: defaults)
        store.dismiss(familyId: "fam-a", announcementId: "deadbeef")
        XCTAssertEqual(store.dismissedAnnouncementId(familyId: "fam-a"), "deadbeef")
        XCTAssertNil(store.dismissedAnnouncementId(familyId: "fam-b"))
        store.clearDismissed(familyId: "fam-a")
        XCTAssertNil(store.dismissedAnnouncementId(familyId: "fam-a"))
    }

    private func stubClient(handler: @escaping (URLRequest) -> (Int, Data)) -> TinyWebClient {
        TinyWebClient(
            configuration: TinyWebClientConfiguration(
                baseURL: URL(string: "https://node.test/api")!, apiKey: "k"),
            transport: { request in
                let (status, body) = handler(request)
                return (
                    body,
                    HTTPURLResponse(
                        url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                        headerFields: ["Content-Type": "application/json"])!
                )
            },
            now: { Date(timeIntervalSince1970: 1_700_000_000) }
        )
    }

    /// Box contract: `handle_announcements` sends
    /// `{"announcements":[{"text","created_at","member_pubkey","device_pubkey"}],"count":n}`
    /// — no `announcement_id` anywhere.
    func testGetAnnouncementsDecodesBoxShapeWithoutAnnouncementId() async throws {
        let identity = try identity()
        var path = ""
        let client = stubClient { req in
            path = req.url?.path ?? ""
            if path.hasSuffix("/announcements") {
                return (200, Data(
                    #"{"announcements":[{"text":"hi","created_at":99,"member_pubkey":"aa11","device_pubkey":"bb22"}],"count":1}"#.utf8))
            }
            return (404, Data(#"{"error":"no"}"#.utf8))
        }.withIdentity(identity)
        let list = try await client.getAnnouncements()
        XCTAssertEqual(list.count, 1)
        XCTAssertEqual(list[0].text, "hi")
        XCTAssertEqual(list[0].member_pubkey, "aa11")
        XCTAssertEqual(list[0].device_pubkey, "bb22")
        XCTAssertEqual(list[0].created_at, 99)
        XCTAssertEqual(list[0].announcement_id, "")
        XCTAssertEqual(list[0].id, "aa11|99|hi")
        XCTAssertTrue(path.hasSuffix("/announcements"))
    }

    func testNodeAnnouncementDecodesBoxEntryDirectly() throws {
        let data = Data(#"{"text":"dinner","created_at":1700000000,"member_pubkey":"aa","device_pubkey":"bb"}"#.utf8)
        let decoded = try JSONDecoder().decode(NodeAnnouncement.self, from: data)
        XCTAssertEqual(decoded.id, "aa|1700000000|dinner")
    }

    private final class AnnouncementListStub {
        var json: String
        init(_ json: String) { self.json = json }
    }

    private func seedEnrolledLegacy(_ store: InMemoryEnrollmentStore) throws {
        let member = try SodiumKit.signKeyPair(seed: twFill(0x81, 32))
        let device = try SodiumKit.signKeyPair(seed: twFill(0x82, 32))
        try store.saveMemberSeed(member.seed)
        try store.saveDeviceSeed(device.seed)
        try store.saveMeta(EnrollmentMeta(
            displayName: "Parent", deviceLabel: "Phone",
            memberPubkey: member.publicKey.twHex,
            devicePubkey: device.publicKey.twHex,
            phase: .enrolled, enrolledAt: 1_699_000_000))
    }

    private func houseClient(
        announcementStub: AnnouncementListStub
    ) -> TinyWebClient {
        let nodeURL = URL(string: "https://node.test/api")!
        return TinyWebClient(
            configuration: TinyWebClientConfiguration(baseURL: nodeURL, apiKey: "k"),
            transport: { request in
                let path = request.url?.path ?? ""
                let status: Int
                let body: Data
                if path.hasSuffix("/announcements") {
                    status = 200
                    body = Data(announcementStub.json.utf8)
                } else if path.hasSuffix("/content/recent") {
                    status = 200
                    body = Data(#"{"envelopes":[]}"#.utf8)
                } else if path.hasSuffix("/users") {
                    status = 200
                    body = Data(#"{"users":[]}"#.utf8)
                } else if path.hasSuffix("/groups") {
                    status = 200
                    body = Data(#"{"groups":[]}"#.utf8)
                } else if path.hasSuffix("/events") {
                    status = 200
                    body = Data(#"{"events":[]}"#.utf8)
                } else if path.hasSuffix("/messages/conversations") {
                    status = 200
                    body = Data()
                } else if path.hasSuffix("/household/config")
                    || path.hasSuffix("/household/members")
                    || path.hasSuffix("/family/roles")
                    || path.hasSuffix("/family/visibility") {
                    status = 404
                    body = Data(#"{"error":"no"}"#.utf8)
                } else if path.hasSuffix("/locations") {
                    status = 200
                    body = Data(#"{"locations":[]}"#.utf8)
                } else if path.hasSuffix("/photo-wall") {
                    status = 200
                    body = Data(#"{"photos":[]}"#.utf8)
                } else {
                    status = 404
                    body = Data(#"{"error":"no"}"#.utf8)
                }
                return (
                    body,
                    HTTPURLResponse(
                        url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                        headerFields: ["Content-Type": "application/json"])!
                )
            },
            now: { Date(timeIntervalSince1970: 1_700_000_000) }
        )
    }

    @MainActor
    private func makeHouseModel(
        familyStore: FamilyStore,
        manager: EnrollmentManager,
        client: TinyWebClient,
        dismissStore: AnnouncementDismissStore
    ) -> AppModel {
        let sessions = GroupSessionManager(
            identityProvider: { try manager.identity() },
            stateFileURL: FileManager.default.temporaryDirectory
                .appendingPathComponent("tw-ann-house-\(UUID().uuidString).json")
        )
        return AppModel(
            enrollmentManager: manager,
            groupSessions: sessions,
            configuration: client.configuration,
            familyStore: familyStore,
            announcementDismissStore: dismissStore
        )
    }

    /// Box rows omit `announcement_id`; dismiss must store the
    /// synthesized `NodeAnnouncement.id` or the banner never hides.
    @MainActor
    func testDismissHouseAnnouncementHidesBoxShapedIntercomBanner() async throws {
        let suite = "announce-box-dismiss-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let dismissStore = AnnouncementDismissStore(defaults: defaults)

        let legacyStore = InMemoryEnrollmentStore()
        try seedEnrolledLegacy(legacyStore)
        let families = FamilyStore.inMemory(legacyStore: legacyStore)
        let nodeURL = URL(string: "https://node.test/api")!
        let record = try XCTUnwrap(families.migrateIfNeeded(defaultNodeURL: nodeURL))

        let stub = AnnouncementListStub(
            #"{"announcements":[{"text":"dinner","created_at":100,"member_pubkey":"aa","device_pubkey":"bb"}],"count":1}"#
        )
        let client = houseClient(announcementStub: stub)
        let manager = EnrollmentManager(
            store: families.store(for: record.id), client: client, now: { 1_700_000_000 })
        let model = makeHouseModel(
            familyStore: families, manager: manager, client: client, dismissStore: dismissStore)

        await model.bootstrap()
        await model.loadAnnouncements()

        let showing = try XCTUnwrap(model.houseAnnouncementBanner)
        XCTAssertEqual(showing.announcement_id, "")
        XCTAssertEqual(showing.id, "aa|100|dinner")

        model.dismissHouseAnnouncement(showing)
        XCTAssertNil(model.houseAnnouncementBanner)
        XCTAssertEqual(
            dismissStore.dismissedAnnouncementId(familyId: record.id), "aa|100|dinner")
        XCTAssertNil(
            HouseAnnouncements.bannerCandidate(
                announcements: model.announcements,
                dismissedId: dismissStore.dismissedAnnouncementId(familyId: record.id)))

        stub.json =
            #"{"announcements":[{"text":"movie","created_at":200,"member_pubkey":"aa","device_pubkey":"bb"},{"text":"dinner","created_at":100,"member_pubkey":"aa","device_pubkey":"bb"}],"count":2}"#
        await model.loadAnnouncements()
        let newer = try XCTUnwrap(model.houseAnnouncementBanner)
        XCTAssertEqual(newer.text, "movie")
        XCTAssertEqual(newer.id, "aa|200|movie")
    }
}
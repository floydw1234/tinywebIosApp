import Combine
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
        let payload = try Announcements.encodePayload(text: "Dinner at 5:30", showFor: .fourHours)
        XCTAssertEqual(String(decoding: payload, as: UTF8.self), #"{"show_for_seconds":14400,"text":"Dinner at 5:30"}"#)
        XCTAssertEqual(payload, Data(#"{"show_for_seconds":14400,"text":"Dinner at 5:30"}"#.utf8))
    }

    func testEnvelopeRoundTripsThroughDecode() throws {
        let identity = try identity()
        let bytes = try Announcements.buildEnvelope(
            text: "Homework at seven.", showFor: .oneWeek,
            identity: identity, now: 1_700_000_100
        )
        let envelope = try Envelope(decoding: bytes)
        XCTAssertEqual(envelope.header.contentType, TinyWebContentType.announcement)
        XCTAssertEqual(envelope.header.timestamp, 1_700_000_100)
        XCTAssertEqual(envelope.header.senderPubkey, identity.device.publicKey)
        XCTAssertEqual(
            String(decoding: envelope.payloadCiphertext, as: UTF8.self),
            #"{"show_for_seconds":604800,"text":"Homework at seven."}"#)
        XCTAssertTrue(Announcements.verifyEnvelope(envelope))
        let payload = try Announcements.payload(inEnvelopeBytes: bytes)
        XCTAssertEqual(payload.text, "Homework at seven.")
        let node = try XCTUnwrap(Announcements.nodeAnnouncement(inEnvelopeBytes: bytes))
        XCTAssertEqual(node.text, "Homework at seven.")
        XCTAssertEqual(node.created_at, 1_700_000_100)
        XCTAssertEqual(node.show_until, 1_700_604_900)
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
        let payload = try Announcements.encodePayload(text: "Dinner at 5:30", showFor: .fourHours)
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
        XCTAssertEqual(node.show_until, 1_700_014_600)
        XCTAssertEqual(node.device_pubkey, identity.device.publicKey.twHex)
    }

    func testEndpointAndRecentPathsDedupeToOne() throws {
        let identity = try identity()
        let bytes = try Announcements.buildEnvelope(
            text: "dinner", showFor: .oneDay, identity: identity, now: 100)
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

    /// Read from its envelope with the member unknown, it is still the
    /// same announcement as the box's own row.
    func testOneAnnouncementNeverListsTwice() {
        let listed = NodeAnnouncement(text: "dinner", member_pubkey: "aa", device_pubkey: "bb", created_at: 100)
        let read = NodeAnnouncement(text: "dinner", member_pubkey: "", device_pubkey: "bb", created_at: 100)
        XCTAssertEqual(Announcements.merge([listed], with: [read]).map(\.id), [listed.id])
    }

    func testAPayloadWithoutATimeMeansOneDayAndOtherTimesAreRefused() throws {
        XCTAssertNil(try Announcements.decodePayload(Data(#"{"text":"hi"}"#.utf8)).show_for_seconds)
        XCTAssertEqual(
            try Announcements.decodePayload(Data(#"{"text":"hi","show_for_seconds":14400}"#.utf8)).show_for_seconds,
            .fourHours)
        for bad in [#"{"text":"hi","show_for_seconds":60}"#, #"{"text":"hi","for":"ever"}"#,
                    #"{"text":"","show_for_seconds":14400}"#, #"{"show_for_seconds":14400}"#] {
            XCTAssertThrowsError(try Announcements.decodePayload(Data(bad.utf8)), bad)
        }
        let old = NodeAnnouncement(text: "hi", member_pubkey: "aa", created_at: 100)
        XCTAssertEqual(old.show_until, 86_500)
    }

    func testTheNewestStillShowingAndNotClosedIsAtTheTop() {
        let week = NodeAnnouncement(
            announcement_id: "week", text: "", member_pubkey: "aa", created_at: 100, show_until: 604_900)
        let hours = NodeAnnouncement(
            announcement_id: "hours", text: "", member_pubkey: "aa", created_at: 200, show_until: 14_600)
        func top(_ closed: [String], at now: TimeInterval) -> String? {
            HouseAnnouncements.bannerCandidate(
                announcements: [hours, week], dismissedIds: closed,
                now: Date(timeIntervalSince1970: now))?.announcement_id
        }
        XCTAssertEqual(top([], at: 300), "hours")
        XCTAssertEqual(top([], at: 14_599), "hours")
        XCTAssertEqual(top([], at: 14_600), "week")
        XCTAssertEqual(top(["hours"], at: 300), "week")
        XCTAssertNil(top(["week"], at: 14_600))
        XCTAssertNil(top(["week", "hours"], at: 300))
        XCTAssertNil(top([], at: 604_900))
    }

    func testEveryClosedAnnouncementIsKeptPerFamily() {
        let suite = "announce-dismiss-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = AnnouncementDismissStore(defaults: defaults)
        // What an app from before this one left behind.
        defaults.set("first", forKey: store.key(familyId: "fam-a"))
        XCTAssertEqual(store.dismissedIds(familyId: "fam-a"), ["first"])
        store.dismiss(familyId: "fam-a", announcementId: "second")
        store.dismiss(familyId: "fam-a", announcementId: "second")
        XCTAssertEqual(store.dismissedIds(familyId: "fam-a"), ["first", "second"])
        XCTAssertEqual(store.dismissedIds(familyId: "fam-b"), [])
        for i in 0..<300 { store.dismiss(familyId: "fam-a", announcementId: "\(i)") }
        XCTAssertEqual(store.dismissedIds(familyId: "fam-a").count, 200)
        XCTAssertEqual(store.dismissedIds(familyId: "fam-a").last, "299")
    }

    /// Time running out takes it off an open house, with nothing asked
    /// of the box, and an old one the box's other list still holds never
    /// comes up.
    @MainActor
    func testAnAnnouncementLeavesAnOpenHouseWhenItsTimeIsUp() async throws {
        let box = PretendBox()
        let model = try await box.phone().model
        let identity = try identity()
        let time = UInt64(Date().timeIntervalSince1970)
        func fetched(_ text: String, _ showFor: AnnouncementLifetime, at: UInt64) throws -> String {
            let bytes = try Announcements.buildEnvelope(text: text, showFor: showFor, identity: identity, now: at)
            return #"{"content_type":179,"timestamp":\#(at),"envelope":"\#(bytes.twHex)"}"#
        }
        box.answer("/announcements", #"{"announcements":[{"text":"short","created_at":\#(time),"member_pubkey":"aa","device_pubkey":"bb","show_until":\#(time + 2)}]}"#)
        box.answer("/content/recent", """
            {"envelopes":[\(try fetched("month old", .oneWeek, at: time - 2_600_000)),\(try fetched("this week", .oneWeek, at: time - 90_000)),\(try fetched("yesterday", .oneDay, at: time - 90_000))]}
            """)
        await model.intercom.loadAnnouncements()
        XCTAssertNil(model.intercom.featureHost?.warningMessage)
        XCTAssertEqual(model.intercom.houseAnnouncementBanner?.text, "short")
        // Only the intercom's own: the launch may still be reading the rest.
        func asked() -> Int { box.asked.filter { $0.hasPrefix("/announcements") }.count }
        let before = asked()
        let redrawn = expectation(description: "redrawn")
        redrawn.assertForOverFulfill = false
        let watching = model.intercom.objectWillChange.sink { redrawn.fulfill() }
        await fulfillment(of: [redrawn], timeout: 10)
        watching.cancel()
        XCTAssertEqual(model.intercom.houseAnnouncementBanner?.text, "this week")
        XCTAssertEqual(asked(), before)
    }

    private func stubClient(handler: @escaping (URLRequest) -> (Int, Data)) -> TinyWebClient {
        TinyWebClient(
            configuration: TinyWebClientConfiguration(
                baseURL: URL(string: "https://node.test/api")!, apiKey: "k"),
            transport: { request in
                let (status, body) = stubTurn.withLock { handler(request) }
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
        let list = try await client.getAnnouncements().rows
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
        model.intercom.now = { Date(timeIntervalSince1970: 300) }

        await model.bootstrap()
        await model.intercom.loadAnnouncements()

        let showing = try XCTUnwrap(model.intercom.houseAnnouncementBanner)
        XCTAssertEqual(showing.announcement_id, "")
        XCTAssertEqual(showing.id, "aa|100|dinner")

        model.intercom.dismissHouseAnnouncement(showing)
        XCTAssertNil(model.intercom.houseAnnouncementBanner)
        XCTAssertEqual(dismissStore.dismissedIds(familyId: record.id), ["aa|100|dinner"])

        stub.json =
            #"{"announcements":[{"text":"movie","created_at":200,"member_pubkey":"aa","device_pubkey":"bb"},{"text":"dinner","created_at":100,"member_pubkey":"aa","device_pubkey":"bb"}],"count":2}"#
        await model.intercom.loadAnnouncements()
        let newer = try XCTUnwrap(model.intercom.houseAnnouncementBanner)
        XCTAssertEqual(newer.text, "movie")
        XCTAssertEqual(newer.id, "aa|200|movie")
    }
}
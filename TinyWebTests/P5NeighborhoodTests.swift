import XCTest
@testable import TinyWeb

/// Neighborhood P5 iOS slice: clan records reached through the
/// clan family record, house screens re-aimed at the clan
/// dataset, household operations kept home, authorization
/// against the clan roster, and the verified contract shapes.
final class P5NeighborhoodTests: XCTestCase {

    override func setUp() {
        super.setUp()
        SodiumKit.initialize()
    }

    private func stubClient(
        handler: @escaping (URLRequest) -> (status: Int, body: Data)
    ) -> TinyWebClient {
        TinyWebClient(
            configuration: TinyWebClientConfiguration(
                baseURL: URL(string: "https://clan.test/api")!, apiKey: "unit-test-key"),
            transport: { request in
                let reply = handler(request)
                return (reply.body, HTTPURLResponse(
                    url: request.url!, statusCode: reply.status,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"])!)
            },
            now: { Date(timeIntervalSince1970: 1_700_000_000) })
    }

    // MARK: Reach — clan entry codes store clan records

    func testClanEntryCodesParseAndCarryKind() throws {
        let setup = EntryCode.clanSetupString(nodeBase: "https://box.test/d/hood")
        guard case .clanSetup(let setupURL) = try EntryCode.parse(setup) else {
            return XCTFail("expected clan setup route")
        }
        XCTAssertEqual(setupURL.absoluteString, "https://box.test/d/hood")
        let inviteId = String(repeating: "b", count: 32)
        let invite = EntryCode.clanInviteString(nodeBase: "https://box.test/d/hood", inviteId: inviteId)
        guard case .clanInvite(let inviteURL, let parsedId) = try EntryCode.parse(invite) else {
            return XCTFail("expected clan invite route")
        }
        XCTAssertEqual(inviteURL.absoluteString, "https://box.test/d/hood")
        XCTAssertEqual(parsedId, inviteId)
        XCTAssertTrue(EntryRoute.clanSetup(nodeURL: setupURL).isClan)
        XCTAssertEqual(EntryRoute.clanInvite(nodeURL: inviteURL, inviteId: inviteId).familyKind, .clan)
        XCTAssertFalse(EntryRoute.setup(nodeURL: setupURL).isClan)
    }

    func testClanRecordKindSurvivesEncodeDecode() throws {
        let member = try SodiumKit.generateSignKeyPair()
        let device = try SodiumKit.generateSignKeyPair()
        let meta = EnrollmentMeta(
            displayName: "Will", deviceLabel: "Phone",
            memberPubkey: member.publicKey.twHex,
            devicePubkey: device.publicKey.twHex, phase: .enrolled)
        let record = FamilyRecord(
            nodeURLString: "https://box.test/d/hood", meta: meta, kind: .clan)
        XCTAssertTrue(record.isClan)
        XCTAssertEqual(record.kindCaption, "Clan")
        let decoded = try JSONDecoder().decode(
            FamilyRecord.self, from: JSONEncoder().encode(record))
        XCTAssertEqual(decoded.kind, .clan)
        XCTAssertTrue(decoded.isClan)
    }

    // MARK: Policy matrix — what crosses, what stays home

    func testNeighborhoodPolicyCrossingsAndHouseholdOnly() {
        // Crossings show in both, and in the clan view.
        for isClan in [false, true] {
            XCTAssertTrue(NeighborhoodPolicy.showsBulletin(isClan: isClan))
            XCTAssertTrue(NeighborhoodPolicy.showsMessages(isClan: isClan))
            XCTAssertTrue(NeighborhoodPolicy.showsPhotoWall(isClan: isClan))
            XCTAssertTrue(NeighborhoodPolicy.showsEvents(isClan: isClan))
            XCTAssertTrue(NeighborhoodPolicy.showsAnnouncements(isClan: isClan))
        }
        // Household operations never appear in the clan view.
        XCTAssertFalse(NeighborhoodPolicy.showsBedrooms(isClan: true))
        XCTAssertFalse(NeighborhoodPolicy.showsChores(isClan: true))
        XCTAssertFalse(NeighborhoodPolicy.showsLists(isClan: true))
        XCTAssertFalse(NeighborhoodPolicy.showsUtilityRoom(isClan: true))
        XCTAssertFalse(NeighborhoodPolicy.showsMonitoring(isClan: true))
        XCTAssertFalse(NeighborhoodPolicy.showsWatchTV(isClan: true))
        XCTAssertFalse(NeighborhoodPolicy.showsGameRoom(isClan: true))
        // …and all still show at home.
        XCTAssertTrue(NeighborhoodPolicy.showsBedrooms(isClan: false))
        XCTAssertTrue(NeighborhoodPolicy.showsChores(isClan: false))
        XCTAssertTrue(NeighborhoodPolicy.showsLists(isClan: false))
        XCTAssertTrue(NeighborhoodPolicy.showsUtilityRoom(isClan: false))
        XCTAssertTrue(NeighborhoodPolicy.showsMonitoring(isClan: false))
        XCTAssertTrue(NeighborhoodPolicy.showsWatchTV(isClan: false))
        XCTAssertTrue(NeighborhoodPolicy.showsGameRoom(isClan: false))
    }

    func testAnnouncementAuthorizationReadsActiveRoster() {
        // In a neighborhood only a member family's founder may announce:
        // the box gives family founders the founder role there and every
        // other family member the plain member role. At home, parents
        // (founder or super user) may.
        XCTAssertTrue(NeighborhoodPolicy.canPostAnnouncement(isClan: true, role: .founder))
        XCTAssertFalse(NeighborhoodPolicy.canPostAnnouncement(isClan: true, role: .superUser))
        XCTAssertTrue(NeighborhoodPolicy.canPostAnnouncement(isClan: false, role: .superUser))
        XCTAssertFalse(NeighborhoodPolicy.canPostAnnouncement(isClan: true, role: .user))
        XCTAssertFalse(NeighborhoodPolicy.canPostAnnouncement(isClan: true, role: .fledgling))
        XCTAssertFalse(NeighborhoodPolicy.canPostAnnouncement(isClan: true, role: nil))
        XCTAssertTrue(NeighborhoodPolicy.canPostAnnouncement(isClan: false, role: .founder))
        XCTAssertFalse(NeighborhoodPolicy.canPostAnnouncement(isClan: false, role: .user))
    }

    func testDec9VisibilityCarryRule() {
        // Carries only when surveillance is enabled for that kid:
        // master on AND Monitored on. Every other case: none.
        XCTAssertEqual(
            NeighborhoodPolicy.carriedVisibilityLevel(
                homeLevel: .full, monitoringEnabled: true, monitored: true), .full)
        XCTAssertEqual(
            NeighborhoodPolicy.carriedVisibilityLevel(
                homeLevel: .recipientsTimes, monitoringEnabled: true, monitored: true),
            .recipientsTimes)
        XCTAssertEqual(
            NeighborhoodPolicy.carriedVisibilityLevel(
                homeLevel: .full, monitoringEnabled: false, monitored: true), .none)
        XCTAssertEqual(
            NeighborhoodPolicy.carriedVisibilityLevel(
                homeLevel: .full, monitoringEnabled: true, monitored: false), .none)
        XCTAssertEqual(
            NeighborhoodPolicy.carriedVisibilityLevel(
                homeLevel: .full, monitoringEnabled: false, monitored: false), .none)
    }

    // MARK: Contract shapes (box parser)

    func testContractEnvelopeTypesAndPayloadKeys() throws {
        let member = try SodiumKit.generateSignKeyPair()
        let device = try SodiumKit.generateSignKeyPair()
        let identity = TinyWebIdentity(member: member, device: device)

        // Photo post: type 184, JSON payload.
        let blobHex = String(repeating: "ab", count: 32)
        let photoBytes = try PhotoPosts.buildEnvelope(
            photoBlobIdHex: blobHex, caption: "hi", identity: identity, now: 1_700_000_000)
        let photoEnv = try Envelope(decoding: photoBytes)
        XCTAssertEqual(photoEnv.header.contentType, 184)
        let photoPayload = try PhotoPosts.payload(inEnvelopeBytes: photoBytes)
        XCTAssertEqual(photoPayload.blob_id, blobHex)
        XCTAssertEqual(photoPayload.caption, "hi")

        // Event: type 162.
        let eventBytes = try Messaging.buildEventEnvelope(
            fields: Messaging.EventFields(
                title: "Picnic", notes: "", location: "Park",
                startUnix: 1_700_003_600, endUnix: 1_700_007_200,
                timezone: "America/Denver", allDay: false, rrule: ""),
            identity: identity, now: 1_700_000_000)
        XCTAssertEqual(try Envelope(decoding: eventBytes).header.contentType, 162)

        // RSVP: type 180, exactly {event,status}.
        let rsvpBytes = try EventRsvps.buildEnvelope(
            eventIdHex: String(repeating: "cd", count: 16),
            status: "yes", identity: identity, now: 1_700_000_000)
        XCTAssertEqual(try Envelope(decoding: rsvpBytes).header.contentType, 180)
        let rsvpPayload = try EventRsvps.payload(inEnvelopeBytes: rsvpBytes)
        XCTAssertEqual(rsvpPayload.status, "yes")
        let rsvpJSON = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: EventRsvps.encodePayload(
                eventIdHex: rsvpPayload.event, status: "yes")) as? [String: Any])
        XCTAssertEqual(Set(rsvpJSON.keys), ["event", "status"])

        // Announcement: type 179, exactly {text}.
        let annBytes = try Announcements.buildEnvelope(
            text: "Block party Saturday", identity: identity, now: 1_700_000_000)
        XCTAssertEqual(try Envelope(decoding: annBytes).header.contentType, 179)
        XCTAssertEqual(
            try Announcements.payload(inEnvelopeBytes: annBytes).text, "Block party Saturday")
        let annJSON = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Announcements.encodePayload(
                text: "Block party Saturday")) as? [String: Any])
        XCTAssertEqual(Set(annJSON.keys), ["text"])

        // Game types exist for the home game room (not crossed here).
        XCTAssertEqual(TinyWebContentType.gameRecord, 174)
        XCTAssertEqual(TinyWebContentType.gameChat, 175)
    }

    // MARK: AppModel against a clan roster

    @MainActor
    func testClanModelHidesBedroomsAndAuthorizesFromClanRoster() async throws {
        final class Seen: @unchecked Sendable { var paths: [String] = [] }
        let seen = Seen()
        let member = try SodiumKit.generateSignKeyPair()
        let myHex = member.publicKey.twHex
        // My family's roster: I am a plain member of my family, so in
        // the neighborhood I am no admin either.
        let client = stubClient { request in
            seen.paths.append(request.url?.path ?? "")
            let path = request.url?.path ?? ""
            if path.hasSuffix("/d/hood/family/roles") {
                // As the box answers: a neighborhood has no users, so no roles.
                return (200, Data(#"{"members":[],"residents":[]}"#.utf8))
            }
            if path.hasSuffix("/family/roles") {
                return (200, Data("{\"members\":[{\"member_pubkey\":\"\(myHex)\",\"username\":\"Me\",\"role\":\"user\"},{\"member_pubkey\":\"bb22\",\"username\":\"Bee\",\"role\":\"founder\"}]}".utf8))
            }
            if path.hasSuffix("/d/hood/family/visibility") || path.hasSuffix("/d/hood/family/monitoring") {
                return (500, Data(#"{"error":"must not be fetched in clan"}"#.utf8))
            }
            if path.hasSuffix("/family/visibility") {
                return (200, Data(#"{"visibility":[],"monitoring_enabled":false}"#.utf8))
            }
            if path.hasSuffix("/family/monitoring") {
                return (200, Data(#"{"enabled":false}"#.utf8))
            }
            return (404, Data(#"{"error":"unexpected"}"#.utf8))
        }
        // Rebuild with the SAME member keys so myPubkeyHex matches.
        let families = FamilyStore.inMemory(legacyStore: nil)
        let device = try SodiumKit.generateSignKeyPair()
        let meta = EnrollmentMeta(
            displayName: "Me", deviceLabel: "Phone",
            memberPubkey: myHex,
            devicePubkey: device.publicKey.twHex, phase: .enrolled)
        let hoodBase = "https://clan.test/api/d/hood"
        let record = FamilyRecord(
            nodeURLString: "https://clan.test/api", meta: meta,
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
                    .appendingPathComponent("tw-p5-\(UUID().uuidString).json")),
            configuration: client.configuration,
            familyStore: families)
        await model.bootstrap()
        await model.loadFamilyPermissions()
        let hood = try XCTUnwrap(model.neighborhoodModel(hoodBaseURLString: hoodBase))
        await hood.refreshAll()

        XCTAssertTrue(hood.isClanFamily)
        XCTAssertEqual(hood.myFamilyRole, .user, "refused as a known member, not for want of a role")
        XCTAssertFalse(hood.isClanAdmin)
        XCTAssertFalse(hood.canPostAnnouncement)
        XCTAssertFalse(hood.showsBedroomRooms)
        XCTAssertTrue(hood.houseLayout.bedrooms.isEmpty)
        // Clan permissions load fetched roles only — no
        // visibility/monitoring endpoints were touched.
        XCTAssertFalse(seen.paths.contains { $0.hasSuffix("/d/hood/family/visibility") })
        XCTAssertFalse(seen.paths.contains { $0.hasSuffix("/d/hood/family/monitoring") })
        XCTAssertTrue(hood.familyVisibility.isEmpty)
        XCTAssertNil(hood.familyMonitoring)

        // A clan member cannot announce (clan-admins-only).
        await hood.postAnnouncement(text: "Hello neighborhood")
        XCTAssertEqual(hood.intercomNotice, "Only a family's founder can post announcements in the neighborhood.")
    }

    @MainActor
    func testClanAdminCanAnnounceAndHomeParentRuleUnchanged() async throws {
        final class Seen: @unchecked Sendable { var submitted = 0 }
        let seen = Seen()
        let member = try SodiumKit.generateSignKeyPair()
        let device = try SodiumKit.generateSignKeyPair()
        let myHex = member.publicKey.twHex
        let client = stubClient { request in
            let path = request.url?.path ?? ""
            if path.hasSuffix("/d/hood/family/roles") {
                // As the box answers: a neighborhood has no users, so no roles.
                return (200, Data(#"{"members":[],"residents":[]}"#.utf8))
            }
            if path.hasSuffix("/family/roles") {
                return (200, Data("{\"members\":[{\"member_pubkey\":\"\(myHex)\",\"username\":\"Me\",\"role\":\"founder\"}]}".utf8))
            }
            if path.hasSuffix("/family/visibility") {
                return (200, Data(#"{"visibility":[],"monitoring_enabled":false}"#.utf8))
            }
            if path.hasSuffix("/family/monitoring") {
                return (200, Data(#"{"enabled":false}"#.utf8))
            }
            if path.hasSuffix("/announcements") {
                return (200, Data(#"{"announcements":[]}"#.utf8))
            }
            if path.contains("/content/recent") || path.contains("/content/submit")
                || request.httpMethod == "POST" {
                seen.submitted += 1
                return (200, Data(#"{"ok":true}"#.utf8))
            }
            return (200, Data(#"{"announcements":[]}"#.utf8))
        }
        let families = FamilyStore.inMemory(legacyStore: nil)
        let meta = EnrollmentMeta(
            displayName: "Me", deviceLabel: "Phone",
            memberPubkey: myHex,
            devicePubkey: device.publicKey.twHex, phase: .enrolled)
        let hoodBase = "https://clan.test/api/d/hood"
        let record = FamilyRecord(
            nodeURLString: "https://clan.test/api", meta: meta,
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
                    .appendingPathComponent("tw-p5-\(UUID().uuidString).json")),
            configuration: client.configuration,
            familyStore: families)
        await model.bootstrap()
        await model.loadFamilyPermissions()
        let hood = try XCTUnwrap(model.neighborhoodModel(hoodBaseURLString: hoodBase))
        await hood.refreshAll()
        XCTAssertEqual(hood.myFamilyRole, .founder)
        XCTAssertTrue(hood.isClanAdmin)
        XCTAssertTrue(hood.canPostAnnouncement)
        await hood.postAnnouncement(text: "Block party Saturday")
        XCTAssertNil(hood.intercomNotice)
    }

    @MainActor
    func testHomeFamilyKeepsBedroomsAndParentIntercom() async throws {
        let member = try SodiumKit.generateSignKeyPair()
        let device = try SodiumKit.generateSignKeyPair()
        let myHex = member.publicKey.twHex
        let client = stubClient { request in
            let path = request.url?.path ?? ""
            if path.hasSuffix("/family/roles") {
                return (200, Data("{\"members\":[{\"member_pubkey\":\"\(myHex)\",\"username\":\"Me\",\"role\":\"founder\"},{\"member_pubkey\":\"bb22\",\"username\":\"Bee\",\"role\":\"user\"}]}".utf8))
            }
            if path.hasSuffix("/family/visibility") {
                return (200, Data(#"{"visibility":[],"monitoring_enabled":false}"#.utf8))
            }
            if path.hasSuffix("/family/monitoring") {
                return (200, Data(#"{"enabled":false}"#.utf8))
            }
            if path.hasSuffix("/users") {
                return (200, Data(#"{"users":[{"pubkey":"bb22","username":"Bee"}]}"#.utf8))
            }
            return (404, Data(#"{"error":"unexpected"}"#.utf8))
        }
        let families = FamilyStore.inMemory(legacyStore: nil)
        let meta = EnrollmentMeta(
            displayName: "Me", deviceLabel: "Phone",
            memberPubkey: myHex,
            devicePubkey: device.publicKey.twHex, phase: .enrolled)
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
                    .appendingPathComponent("tw-p5h-\(UUID().uuidString).json")),
            configuration: client.configuration,
            familyStore: families)
        await model.bootstrap()
        await model.loadFamilyPermissions()
        XCTAssertFalse(model.isClanFamily)
        XCTAssertTrue(model.showsBedroomRooms)
        XCTAssertTrue(model.canPostAnnouncement)
        XCTAssertTrue(model.iAmHouseholdParent)
    }

    @MainActor
    func testClanSetupFlowStoresClanRecord() async throws {
        let families = FamilyStore.inMemory(legacyStore: InMemoryEnrollmentStore())
        let client = stubClient { request in
            let path = request.url?.path ?? ""
            if path.hasSuffix("/setup/founder") {
                guard let body = request.httpBody,
                      let fields = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                      let member = fields["member_pubkey"] as? String,
                      let device = fields["device_pubkey"] as? String else {
                    return (400, Data(#"{"error":"bad founder body"}"#.utf8))
                }
                return (200, Data("{\"member_pubkey\":\"\(member)\",\"device_pubkey\":\"\(device)\"}".utf8))
            }
            if path.hasSuffix("/household/config") {
                return (200, Data(#"{"enabled_apps":["chat"],"household_name":"The Hood"}"#.utf8))
            }
            if path.hasSuffix("/family/roles") {
                return (200, Data(#"{"members":[]}"#.utf8))
            }
            if path.hasSuffix("/family/visibility") {
                return (200, Data(#"{"visibility":[],"monitoring_enabled":false}"#.utf8))
            }
            if path.hasSuffix("/family/monitoring") {
                return (200, Data(#"{"enabled":false}"#.utf8))
            }
            if path.hasSuffix("/users") { return (200, Data(#"{"users":[]}"#.utf8)) }
            if path.hasSuffix("/messages/conversations") { return (200, Data()) }
            if path.hasSuffix("/groups") { return (200, Data(#"{"groups":[]}"#.utf8)) }
            if path.hasSuffix("/events") { return (200, Data(#"{"events":[]}"#.utf8)) }
            return (404, Data(#"{"error":"unexpected"}"#.utf8))
        }
        let manager = EnrollmentManager(
            store: InMemoryEnrollmentStore(), client: client, now: { 1_700_000_000 })
        let phone = PhoneModel(first: AppModel(
            enrollmentManager: manager,
            groupSessions: GroupSessionManager(
                identityProvider: { try manager.identity() },
                stateFileURL: FileManager.default.temporaryDirectory
                    .appendingPathComponent("tw-p5s-\(UUID().uuidString).json")),
            configuration: client.configuration,
            familyStore: families))
        await phone.model.bootstrap()
        phone.model.displayNameDraft = "Founder"
        phone.model.handleScannedEntryCode(
            EntryCode.clanSetupString(nodeBase: "https://box.test/d/hood"))
        await phone.model.submitScannedEntry()
        XCTAssertEqual(phone.model.families.count, 1)
        let record = try XCTUnwrap(phone.model.families.first)
        XCTAssertEqual(record.kind, .home)
        XCTAssertFalse(record.isClan)
        XCTAssertTrue(phone.model.hasNeighborhoodMembership)
        XCTAssertEqual(
            record.neighborhoodMemberships.first?.hoodBaseURLString,
            "https://box.test/d/hood")
        XCTAssertEqual(phone.model.shellRoute, .house)
    }
}

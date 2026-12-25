import XCTest
@testable import TinyWeb

/// The id the fake family boxes below keep for their family.
let testFamilyIdHex = String(repeating: "55", count: 32)

final class FoundingDigestTests: XCTestCase {
    override func setUp() { super.setUp(); SodiumKit.initialize() }

    /// The box pins these values too (`identity.rs`), and so does the
    /// Android app.
    func testApprovalDigestsAreTheBoxesOwn() throws {
        let nf = Data(repeating: 0x11, count: 32)
        let hf = Data(repeating: 0x22, count: 32)
        let node = Data(repeating: 0x33, count: 32)
        let id = Data(repeating: 0x44, count: 32)
        let family = Data(repeating: 0x55, count: 32)
        let at: UInt64 = 1_800_000_000
        XCTAssertEqual(
            try Digests.familyIdDigest(
                householdFounderPubkey: hf, familyId: family, createdAt: at).twHex,
            "e00d8936e5788a97d7d549fcf27cb52c4ac50bec4abadc8fcad05f79e308c6fc")
        XCTAssertEqual(
            try Digests.clanFoundingDigest(
                neighborhoodFounderPubkey: nf, neighborhoodId: id, foundedAt: at).twHex,
            "ee7803254ae72280126dc33d67f311623f263b61376c639e7db2df997a562af5")
        XCTAssertEqual(
            try Digests.neighborhoodAdmitDigest(
                neighborhoodFounderPubkey: nf, neighborhoodId: id,
                householdFounderPubkey: hf, familyId: family, admittedAt: at).twHex,
            "952add2b44d739762d753c2151fe0022f4d1e87ce9ee2a760fdd3ca1a236c4a2")
        XCTAssertEqual(
            try Digests.neighborhoodAcceptDigest(
                neighborhoodFounderPubkey: nf, neighborhoodId: id,
                householdFounderPubkey: hf, familyId: family, boxNodePubkey: node, acceptedAt: at).twHex,
            "ba60a4cf508d5f24b0e5a9cd1a40bc9f2aa564137d7115b6a5926b101d10ea3a")
        XCTAssertEqual(
            try Digests.neighborhoodRemoveDigest(
                neighborhoodFounderPubkey: nf, neighborhoodId: id,
                householdFounderPubkey: hf, removedAt: at).twHex,
            "68df8271c8a47753a43d5447e75fcff0340f69e7a4ad9bf8dd56d8364231cab4")
        XCTAssertEqual(
            try Digests.neighborhoodWithdrawDigest(
                neighborhoodFounderPubkey: nf, neighborhoodId: id,
                householdFounderPubkey: hf, removedAt: at).twHex,
            "e6bedaff6d5bb4897bc6f7069e0a14f9f5c2674d40469f5ab5fb0be2f99d1854")
        XCTAssertThrowsError(try Digests.neighborhoodAdmitDigest(
            neighborhoodFounderPubkey: nf, neighborhoodId: Data(),
            householdFounderPubkey: hf, familyId: family, admittedAt: at))
        XCTAssertThrowsError(try Digests.neighborhoodAdmitDigest(
            neighborhoodFounderPubkey: nf, neighborhoodId: id,
            householdFounderPubkey: hf, familyId: Data(), admittedAt: at))
    }

    // Vectors below were computed independently with python3 /
    // hashlib from the identity.rs layouts (domain bytes, raw
    // 0xAA/0xBB keys, SHA256 of string fields, little-endian u64
    // timestamps), then hard-coded here as literals.
    func testRemainingFoundingDigestVectors() throws {
        let nf = Data(repeating: 0xAA, count: 32)
        let hf = Data(repeating: 0xBB, count: 32)
        let decline = try Digests.neighborhoodDeclineDigest(
            neighborhoodFounderPubkey: nf,
            householdFounderPubkey: hf,
            inviteId: "0123456789abcdef0123456789abcdef",
            declinedAt: 1_700_086_405)
        XCTAssertEqual(
            decline.twHex,
            "fd4bd80bc03bf1f1bc279181a41064f88535e8dca3a0f65a559652e2c7d188ee")
        // TWREMOTEINVITE2 founding-invite digest: role user (0),
        // kind resident (0), sponsor = neighborhood founder.
        let remote = try RemoteInviteCrypto.founderDigest(
            inviteId: Data(repeating: 0x11, count: 16),
            role: .user,
            sponsorPubkey: nf,
            kind: .resident,
            householdId: "household-test",
            expiresAt: 1_700_086_406,
            verifierHash: Data(repeating: 0xCC, count: 32))
        XCTAssertEqual(
            remote.twHex,
            "2e8f0dc91f8ce6421c8b6b3391d5e701b9d07625db0fe5b6d98c2bf527a5e15f")
    }
}

final class FoundingRequestShapeTests: XCTestCase {
    private static let hoodId = String(repeating: "4", count: 64)

    override func setUp() { super.setUp(); SodiumKit.initialize() }

    private static let foundingKeys: Set<String> = [
        "invite_id", "neighborhood_name", "neighborhood_dataset",
        "neighborhood_founder_pubkey", "neighborhood_id",
        "founding_box_url", "target_box_url",
        "invited_household_founder_pubkey", "invited_household_name",
        "member_families", "expires_at", "verifier_hash",
        "sealed_payload", "signature",
    ]

    /// Box-URL only (Williams decision, Dec 15, 2026): the invite
    /// builder takes a target box URL and no name or founder key,
    /// so the issued body carries the box URLs and no invited
    /// household name or founder.
    func testInviteBuilderEmitsURLOnlyPayloadKeys() throws {
        let member = try SodiumKit.generateSignKeyPair()
        let identity = TinyWebIdentity(member: member, device: member)
        let built = try NeighborhoodInviteBuilder.build(
            identity: identity,
            neighborhoodName: "Maple Clan",
            neighborhoodIdHex: Self.hoodId,
            neighborhoodDataset: "hood",
            foundingBoxURL: "https://founding.test/api",
            targetBoxURL: "https://target.test/api",
            memberFamilies: [NeighborhoodMemberFamily(
                household_founder_pubkey: member.publicKey.twHex,
                household_name: "Founding Household")],
            now: 1_700_000_000)
        let urlOnlyKeys = Self.foundingKeys.subtracting(
            ["invited_household_founder_pubkey", "invited_household_name"])
        XCTAssertEqual(Set(built.body.keys), urlOnlyKeys)
        XCTAssertEqual(built.body["target_box_url"] as? String, "https://target.test/api")
        XCTAssertEqual(built.body["founding_box_url"] as? String, "https://founding.test/api")
        XCTAssertNil(built.body["invited_household_name"])
        XCTAssertNil(built.body["invited_household_founder_pubkey"])
        // The received link rebuilds the same URL-only payload.
        let link = try XCTUnwrap(built.link)
        let parsed = try RemoteInviteLinkCodec.parse(link)
        let words = try XCTUnwrap(built.words)
        let derived = try FoundingInvitePayload.fromReceivedLink(parsed, words: words)
        XCTAssertEqual(derived.payload.neighborhood_name, "Maple Clan")
        XCTAssertEqual(derived.payload.neighborhood_id, Self.hoodId)
        XCTAssertEqual(derived.payload.target_box_url, "https://target.test/api")
        XCTAssertNil(derived.payload.invited_household_name)
        XCTAssertNil(derived.payload.invited_household_founder_pubkey)
        XCTAssertEqual(Set(derived.payload.body().keys), urlOnlyKeys)
        XCTAssertEqual(
            derived.payload.redeemBody(wordKeyHex: derived.wordKeyHex)["verifier_hash"] as? String,
            built.body["verifier_hash"] as? String)
    }

    func testRedeemBodyIsFullPayloadPlusWordKey() async throws {
        var captured: URLRequest?
        let client = TinyWebClient(
            configuration: TinyWebClientConfiguration(
                baseURL: URL(string: "https://home.test/api")!, apiKey: "k"),
            transport: { request in
                captured = request
                return (Data(#"{"status":"pending"}"#.utf8), HTTPURLResponse(
                    url: request.url!, statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"])!)
            },
            now: { Date(timeIntervalSince1970: 1_700_000_000) })
        let identity = TinyWebIdentity(
            member: try SodiumKit.generateSignKeyPair(),
            device: try SodiumKit.generateSignKeyPair())
        let payload = FoundingInvitePayload(
            invite_id: String(repeating: "a", count: 32),
            neighborhood_name: "Maple Clan",
            neighborhood_dataset: "hood",
            neighborhood_founder_pubkey: String(repeating: "b", count: 64),
            neighborhood_id: Self.hoodId,
            founding_box_url: "https://founding.test/api",
            target_box_url: "https://home.test/api",
            invited_household_founder_pubkey: identity.memberPubkeyHex,
            invited_household_name: "Household B",
            member_families: [],
            expires_at: 1_700_086_400,
            verifier_hash: String(repeating: "c", count: 64),
            sealed_payload: "sealed",
            signature: String(repeating: "d", count: 128))
        _ = try await client.withIdentity(identity).redeemFrontDoorInbox(
            payload: payload, wordKeyHex: String(repeating: "e", count: 64))
        XCTAssertEqual(captured?.url?.path, "/api/frontdoor/inbox/redeem")
        let body = try XCTUnwrap(captured?.httpBody)
        let json = try XCTUnwrap(
            JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(Set(json.keys), Self.foundingKeys.union(["word_key"]))
        XCTAssertEqual(json["word_key"] as? String, String(repeating: "e", count: 64))
        XCTAssertEqual(json["neighborhood_name"] as? String, "Maple Clan")
    }

    func testStoredInviteRebuildsRedeemPayload() throws {
        let wordKeyHex = String(repeating: "e", count: 64)
        let invite = FrontDoorInvite(
            invite_id: String(repeating: "a", count: 32),
            neighborhood_name: "Maple Clan",
            neighborhood_founder_pubkey: String(repeating: "b", count: 64),
            neighborhood_id: Self.hoodId,
            neighborhood_dataset: "hood",
            founding_box_url: "https://founding.test/api",
            target_box_url: "https://home.test/api",
            invited_household_name: "Household B",
            expires_at: 1_700_086_400,
            sealed_payload: "sealed",
            signature: String(repeating: "d", count: 128))
        let payload = try XCTUnwrap(
            FoundingInvitePayload.fromStoredInvite(invite, wordKeyHex: wordKeyHex))
        let body = payload.redeemBody(wordKeyHex: wordKeyHex)
        XCTAssertEqual(Set(body.keys), Self.foundingKeys
            .subtracting(["invited_household_founder_pubkey"]).union(["word_key"]))
        // Verifier is recomputed from the word key.
        let keyData = try TinyWebHex.decode(wordKeyHex)
        XCTAssertEqual(
            body["verifier_hash"] as? String,
            RemoteInviteCrypto.verifierHash(wordKey: keyData).twHex)
    }
}

final class FrontDoorInboxViewModelTests: XCTestCase {
    func testInboxHiddenForNonFounder() {
        let vm = FrontDoorInboxViewModel.make(
            representsFamily: false,
            inbox: FrontDoorInboxResponse(
                incoming: [FrontDoorInvite(
                    invite_id: "aa", neighborhood_name: "X",
                    neighborhood_founder_pubkey: "bb", neighborhood_id: "44")],
                outgoing: []))
        XCTAssertFalse(vm.showsInbox)
        XCTAssertTrue(vm.incoming.isEmpty)
    }

    func testInboxShowsForFounder() {
        let invite = FrontDoorInvite(
            invite_id: "aa", neighborhood_name: "Maple",
            neighborhood_founder_pubkey: "bb", neighborhood_id: "44")
        let vm = FrontDoorInboxViewModel.make(
            representsFamily: true,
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
                if path.hasSuffix("/node/info") {
                    reply = (200, Data("{\"node_pubkey\":\"\(String(repeating: "33", count: 32))\"}".utf8))
                } else if path.hasSuffix("/family/id") {
                    reply = (200, Data(#"{"family_id":"\#(testFamilyIdHex)"}"#.utf8))
                } else if path.hasSuffix("/family/neighborhoods") {
                    reply = (200, Data((sawFound
                        ? #"{"neighborhoods":[{"dataset":"hood-1","name":"Maple","status":"active"}]}"#
                        : #"{"neighborhoods":[]}"#).utf8))
                } else if path.hasSuffix("/neighborhoods/create") {
                    sawFound = true
                    reply = (200, Data(#"{"neighborhood_dataset":"hood-1","clan_config":{"neighborhood_name":"Maple","neighborhood_founder_pubkey":"\#(myHex)","neighborhood_id":"4444444444444444444444444444444444444444444444444444444444444444","founded_at":1,"signature":"sig"},"member":{"household_founder_pubkey":"\#(myHex)","household_name":"Smiths","neighborhood_founder_pubkey":"\#(myHex)","status":"active","admitted_at":1,"admit_signature":"a"}}"#.utf8))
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
                    reply = (200, Data(#"{"clan_config":{"neighborhood_name":"Maple","neighborhood_founder_pubkey":"\#(myHex)","neighborhood_id":"4444444444444444444444444444444444444444444444444444444444444444","founded_at":1,"signature":"sig"}}"#.utf8))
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
        await model.people.loadFamilyPermissions()
        let activeBefore = model.activeFamilyId
        await model.frontDoor.foundNeighborhood(named: "Maple")
        XCTAssertTrue(sawFound)
        XCTAssertEqual(model.families.count, 1)
        XCTAssertFalse(model.families.contains(where: { $0.isClan }))
        XCTAssertEqual(model.activeFamilyId, activeBefore)
        XCTAssertTrue(model.hasNeighborhoodMembership)
        XCTAssertEqual(model.frontDoor.foundingNotice, "“Maple” is ready.")
        XCTAssertEqual(
            model.activeFamilyNeighborhoodMemberships.first?.hoodBaseURLString,
            "https://home.test/api/d/hood-1", "the box says where it is")
        XCTAssertNil(model.frontDoor.foundingError)
    }

    @MainActor
    func testAcceptInboxCreatesClanRecord() async throws {
        var answer = #"{"status":"accepted"}"#
        var listed = ""
        var readNeighborhood = false
        var sent: [String: Any]?
        let member = try SodiumKit.generateSignKeyPair()
        let device = try SodiumKit.generateSignKeyPair()
        let myHex = member.publicKey.twHex
        let nfHex = String(repeating: "cc", count: 32)
        let client = TinyWebClient(
            configuration: TinyWebClientConfiguration(
                baseURL: URL(string: "https://home.test/api")!, apiKey: "k"),
            transport: { request in
                let path = request.url?.path ?? ""
                if path.contains("/d/hood-1/") { readNeighborhood = true }
                let reply: (status: Int, body: Data)
                if path.hasSuffix("/node/info") {
                    reply = (200, Data("{\"node_pubkey\":\"\(String(repeating: "33", count: 32))\"}".utf8))
                } else if path.hasSuffix("/family/id") {
                    reply = (200, Data(#"{"family_id":"\#(testFamilyIdHex)"}"#.utf8))
                } else if path.hasSuffix("/family/neighborhoods") {
                    reply = (200, Data("{\"neighborhoods\":[\(listed)]}".utf8))
                } else if path.hasSuffix("/frontdoor/inbox/accept") {
                    sent = request.httpBody.flatMap {
                        (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any]
                    }
                    reply = (200, Data(answer.utf8))
                } else if path.hasSuffix("/frontdoor/inbox/decline") {
                    reply = (200, Data(answer.utf8))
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
        await model.people.loadFamilyPermissions()
        let invite = FrontDoorInvite(
            invite_id: String(repeating: "d", count: 32),
            neighborhood_name: "Maple",
            neighborhood_founder_pubkey: nfHex,
            neighborhood_id: String(repeating: "4", count: 64),
            neighborhood_dataset: "hood",
            invited_household_name: "House B")
        let activeBefore = model.activeFamilyId
        await model.frontDoor.acceptFrontDoorInvite(invite)
        let accepted = try XCTUnwrap(sent)
        XCTAssertEqual(
            Set(accepted.keys), ["invite_id", "accepted_at", "accept_signature"],
            "who is in the family is not sent")
        XCTAssertEqual(model.frontDoor.foundingError, "The box did not confirm where the neighborhood is.")
        XCTAssertTrue(model.activeFamilyNeighborhoodMemberships.isEmpty, "never guessed")

        let first = #"{"dataset":"hood-1","name":"Maple","status":"active"}"#
        listed = first
        answer = #"{"status":"accepted","neighborhood_dataset":"hood-1","synced":false}"#
        await model.frontDoor.acceptFrontDoorInvite(invite)
        XCTAssertEqual(
            model.frontDoor.foundingNotice,
            "You joined “Maple”. It is still arriving from the other family's box.")
        XCTAssertFalse(readNeighborhood, "nothing to read yet")

        answer = #"{"status":"accepted","neighborhood_dataset":"hood-1","synced":true}"#
        await model.frontDoor.acceptFrontDoorInvite(invite)
        XCTAssertEqual(model.frontDoor.foundingNotice, "You joined “Maple”.")
        XCTAssertTrue(readNeighborhood)
        XCTAssertEqual(model.activeFamilyNeighborhoodMemberships.count, 1)
        XCTAssertFalse(model.families.contains(where: { $0.isClan }))
        XCTAssertEqual(model.activeFamilyId, activeBefore)
        XCTAssertEqual(
            model.activeFamilyNeighborhoodMemberships.first?.hoodBaseURLString,
            "https://home.test/api/d/hood-1")
        XCTAssertNil(model.frontDoor.foundingError)

        // Accepted before the neighborhood's founder approved the family.
        listed = first + #",{"dataset":"hood-2","name":"Maple","status":"waiting"}"#
        answer = #"{"status":"awaiting_founder","member":null,"neighborhood_dataset":"hood-2","synced":false}"#
        await model.frontDoor.acceptFrontDoorInvite(invite)
        XCTAssertEqual(
            model.frontDoor.foundingNotice,
            "You accepted “Maple”. It opens once its founder approves your family.")
        XCTAssertEqual(model.activeFamilyNeighborhoodMemberships.count, 2)

        // Taken back: only the one the box no longer lists goes.
        listed = first
        answer = #"{"status":"declined","neighborhood_dataset":"hood-2","cleanup":{"hood_pending_deleted":true,"founder_inbox_marked":null}}"#
        await model.frontDoor.declineFrontDoorInvite(invite)
        XCTAssertNil(model.frontDoor.foundingError)
        XCTAssertEqual(
            model.activeFamilyNeighborhoodMemberships.map(\.hoodBaseURLString),
            ["https://home.test/api/d/hood-1"])
    }

    func testReceivedInviteOffersWhatCanStillBeDone() {
        func invite(_ status: String?) -> FrontDoorInvite {
            FrontDoorInvite(
                invite_id: "aa", neighborhood_name: "Maple",
                neighborhood_founder_pubkey: "bb", neighborhood_id: "44",
                invited_household_name: "Joneses",
                status: status)
        }
        XCTAssertEqual(
            InviteAnswers.of(invite("pending")),
            InviteAnswers(accept: "Accept", decline: "Decline"))
        XCTAssertEqual(
            InviteAnswers.of(invite("awaiting_founder")),
            InviteAnswers(accept: nil, decline: "Take back"))
        for status in ["accepted", "declined", "expired"] {
            XCTAssertEqual(
                InviteAnswers.of(invite(status)),
                InviteAnswers(accept: nil, decline: nil), status)
        }
        XCTAssertEqual(
            invite("awaiting_founder").statusText(received: false),
            "Joneses accepted. Approve them to let them in.")
    }

    /// Box-URL only (Williams decision, Dec 15, 2026): the invite
    /// flow takes the family's box URL and nothing else. It issues
    /// the invite to that URL, makes no hood admit call, and the
    /// sent body names no invited household or founder.
    @MainActor
    func testInviteFromHomeUsesBoxURLOnlyNoNamePath() async throws {
        let member = try SodiumKit.generateSignKeyPair()
        let device = try SodiumKit.generateSignKeyPair()
        let myHex = member.publicKey.twHex
        var calls: [String] = []
        var inviteBody: [String: Any]?
        let client = TinyWebClient(
            configuration: TinyWebClientConfiguration(
                baseURL: URL(string: "https://home.test/api")!, apiKey: "k"),
            transport: { request in
                let path = request.url?.path ?? ""
                calls.append(path)
                let reply: (status: Int, body: Data)
                if path.hasSuffix("/d/hood/neighborhood/admit") {
                    reply = (200, Data(#"{"status":"pending"}"#.utf8))
                } else if path.hasSuffix("/d/hood/neighborhood/clan") {
                    reply = (200, Data(#"{"capabilities":{"can_approve_families":true},"clan_config":{"neighborhood_name":"Maple","neighborhood_founder_pubkey":"\#(myHex)","neighborhood_id":"4444444444444444444444444444444444444444444444444444444444444444","founded_at":1,"signature":"sig"},"members":[{"household_founder_pubkey":"\#(myHex)","household_name":"Smiths","neighborhood_founder_pubkey":"\#(myHex)","status":"active","admitted_at":1,"admit_signature":"a"}]}"#.utf8))
                } else if path.hasSuffix("/neighborhood/invite") {
                    if let httpBody = request.httpBody {
                        inviteBody = (try? JSONSerialization.jsonObject(with: httpBody)) as? [String: Any]
                    }
                    reply = (200, Data(#"{"transport":"direct","delivered":true,"invite_id":"aa"}"#.utf8))
                } else if path.hasSuffix("/frontdoor/inbox") {
                    reply = (200, Data(#"{"incoming":[],"outgoing":[]}"#.utf8))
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
            memberSeed: member.seed, deviceSeed: device.seed, kind: .home,
            neighborhoodMemberships: [
                NeighborhoodMembership(
                    hoodBaseURLString: "https://home.test/api/d/other",
                    neighborhoodName: "Other", datasetName: "other"),
                NeighborhoodMembership(
                    hoodBaseURLString: "https://home.test/api/d/hood",
                    neighborhoodName: "Hood", datasetName: "hood")])
        _ = try families.addFamily(record)
        let manager = EnrollmentManager(
            store: families.store(for: record.id), client: client, now: { 1_700_000_000 })
        let model = AppModel(
            enrollmentManager: manager,
            groupSessions: GroupSessionManager(
                identityProvider: { try manager.identity() },
                stateFileURL: FileManager.default.temporaryDirectory
                    .appendingPathComponent("tw-invite-urlonly-\(UUID().uuidString).json")),
            configuration: client.configuration,
            familyStore: families)
        await model.bootstrap()
        await model.people.loadFamilyPermissions()
        defer { withExtendedLifetime(model) {} }
        let hood = try XCTUnwrap(
            model.neighborhoodModel(hoodBaseURLString: "https://home.test/api/d/hood")?.hood)
        calls = []
        await hood.inviteFamilyToNeighborhood(
            targetBoxURL: "https://target.test/api")
        XCTAssertNil(hood.foundingError)
        // Sent as the chosen neighborhood, not the family's first.
        XCTAssertTrue(calls.contains("/api/d/hood/neighborhood/clan"))
        XCTAssertFalse(calls.contains(where: { $0.contains("/d/other/") }))
        // URL path: the invite is issued to the primary box with
        // the target box URL in the body.
        let inviteIndex = try XCTUnwrap(
            calls.firstIndex(where: { $0.hasSuffix("/neighborhood/invite") }))
        XCTAssertEqual(calls[inviteIndex], "/api/neighborhood/invite")
        let sent = try XCTUnwrap(inviteBody)
        XCTAssertEqual(sent["target_box_url"] as? String, "https://target.test/api")
        // No name path: no hood admit call, and the sent body
        // names no invited household or founder.
        XCTAssertFalse(calls.contains(where: { $0.hasSuffix("/neighborhood/admit") }),
                       "URL-only invite must not admit by name")
        XCTAssertNil(sent["invited_household_name"])
        XCTAssertNil(sent["invited_household_founder_pubkey"])
    }

    /// Hood founder admission (brief hood-founder-admission):
    /// when the invite reply names the invited household, the
    /// founder's app completes the approval in the same action —
    /// exactly one admit POST to the hood dataset, with the admit
    /// body fields. A reply naming no household makes no admit
    /// call (see testInviteFromHomeUsesBoxURLOnlyNoNamePath).
    @MainActor
    func testInviteNamingHouseholdAdmitsInSameAction() async throws {
        let member = try SodiumKit.generateSignKeyPair()
        let device = try SodiumKit.generateSignKeyPair()
        let myHex = member.publicKey.twHex
        let invitedHex = String(repeating: "b", count: 64)
        var calls: [String] = []
        var admitBodies: [[String: Any]] = []
        let client = TinyWebClient(
            configuration: TinyWebClientConfiguration(
                baseURL: URL(string: "https://home.test/api")!, apiKey: "k"),
            transport: { request in
                let path = request.url?.path ?? ""
                calls.append(path)
                let reply: (status: Int, body: Data)
                if path.hasSuffix("/d/hood/neighborhood/admit") {
                    if let httpBody = request.httpBody,
                       let body = (try? JSONSerialization.jsonObject(with: httpBody)) as? [String: Any] {
                        admitBodies.append(body)
                    }
                    reply = (200, Data(#"{"status":"pending"}"#.utf8))
                } else if path.hasSuffix("/d/hood/neighborhood/clan") {
                    reply = (200, Data(#"{"capabilities":{"can_approve_families":true},"clan_config":{"neighborhood_name":"Maple","neighborhood_founder_pubkey":"\#(myHex)","neighborhood_id":"4444444444444444444444444444444444444444444444444444444444444444","founded_at":1,"signature":"sig"},"members":[{"household_founder_pubkey":"\#(myHex)","household_name":"Smiths","neighborhood_founder_pubkey":"\#(myHex)","status":"active","admitted_at":1,"admit_signature":"a"}]}"#.utf8))
                } else if path.hasSuffix("/d/hood/neighborhood/members") {
                    reply = (200, Data(#"{"capabilities":{"can_approve_families":true},"members":[{"household_founder_pubkey":"\#(myHex)","household_name":"Smiths","neighborhood_founder_pubkey":"\#(myHex)","status":"active","admitted_at":1,"admit_signature":"a"}]}"#.utf8))
                } else if path.hasSuffix("/neighborhood/invite") {
                    reply = (200, Data(#"{"transport":"direct","delivered":true,"invite_id":"aa","invited_household_founder_pubkey":"\#(invitedHex)","invited_family_id":"\#(testFamilyIdHex)","invited_household_name":"Joneses"}"#.utf8))
                } else if path.hasSuffix("/frontdoor/inbox") {
                    reply = (200, Data(#"{"incoming":[],"outgoing":[]}"#.utf8))
                } else if path.hasSuffix("/neighborhood/visits") {
                    reply = (200, Data(#"{"visits":[]}"#.utf8))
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
            memberSeed: member.seed, deviceSeed: device.seed, kind: .home,
            neighborhoodMemberships: [NeighborhoodMembership(
                hoodBaseURLString: "https://home.test/api/d/hood",
                neighborhoodName: "Hood", datasetName: "hood")])
        _ = try families.addFamily(record)
        let manager = EnrollmentManager(
            store: families.store(for: record.id), client: client, now: { 1_700_000_000 })
        let model = AppModel(
            enrollmentManager: manager,
            groupSessions: GroupSessionManager(
                identityProvider: { try manager.identity() },
                stateFileURL: FileManager.default.temporaryDirectory
                    .appendingPathComponent("tw-invite-admit-\(UUID().uuidString).json")),
            configuration: client.configuration,
            familyStore: families)
        await model.bootstrap()
        await model.people.loadFamilyPermissions()
        defer { withExtendedLifetime(model) {} }
        let hood = try XCTUnwrap(
            model.neighborhoodModel(hoodBaseURLString: "https://home.test/api/d/hood")?.hood)
        calls = []
        await hood.inviteFamilyToNeighborhood(
            targetBoxURL: "https://target.test/api")
        XCTAssertNil(hood.foundingError)
        // Exactly one admission, to this hood's admit endpoint,
        // carrying the admit body fields.
        XCTAssertEqual(calls.filter { $0.hasSuffix("/neighborhood/admit") }.count, 1,
                       "calls: \(calls)")
        XCTAssertTrue(calls.contains("/api/d/hood/neighborhood/admit"), "calls: \(calls)")
        let admit = try XCTUnwrap(admitBodies.first)
        XCTAssertEqual(admitBodies.count, 1)
        XCTAssertEqual(admit["neighborhood_founder_pubkey"] as? String, myHex)
        XCTAssertEqual(admit["household_founder_pubkey"] as? String, invitedHex)
        XCTAssertEqual(admit["family_id"] as? String, testFamilyIdHex)
        XCTAssertNil(admit["household_name"])
        XCTAssertNotNil(admit["admitted_at"])
        XCTAssertEqual((admit["admit_signature"] as? String)?.count, 128)
    }

    /// Completion on load: a delivered outgoing invite naming a
    /// household with no member row yet gets its admission when
    /// the founder's app loads the hood — the retry for a
    /// half-finished invite action.
    @MainActor
    func testLoadCompletesAdmissionForNamedDeliveredInvite() async throws {
        let member = try SodiumKit.generateSignKeyPair()
        let device = try SodiumKit.generateSignKeyPair()
        let myHex = member.publicKey.twHex
        let invitedHex = String(repeating: "b", count: 64)
        let acceptedFirstHex = String(repeating: "c", count: 64)
        let byLinkHex = String(repeating: "d", count: 64)
        let elsewhereHex = String(repeating: "e", count: 64)
        func sent(_ id: String, _ dataset: String, _ family: String, _ status: String, _ transport: String) -> String {
            #"{"invite_id":"\#(id)","direction":"outgoing","neighborhood_name":"Maple","neighborhood_dataset":"\#(dataset)","neighborhood_founder_pubkey":"\#(myHex)","neighborhood_id":"4444444444444444444444444444444444444444444444444444444444444444","invited_household_founder_pubkey":"\#(family)","invited_family_id":"\#(testFamilyIdHex)","invited_household_name":"Joneses","status":"\#(status)","transport":"\#(transport)"}"#
        }
        let outgoing = [
            sent("aa", "hood", invitedHex, "delivered", "direct"),
            sent("ab", "hood", acceptedFirstHex, "awaiting_founder", "direct"),
            sent("ac", "hood", byLinkHex, "awaiting_founder", "words"),
            sent("ad", "elm", elsewhereHex, "delivered", "direct"),
        ].joined(separator: ",")
        var admitBodies: [[String: Any]] = []
        let client = TinyWebClient(
            configuration: TinyWebClientConfiguration(
                baseURL: URL(string: "https://home.test/api")!, apiKey: "k"),
            transport: { request in
                let path = request.url?.path ?? ""
                let reply: (status: Int, body: Data)
                if path.hasSuffix("/d/hood/neighborhood/admit") {
                    if let httpBody = request.httpBody,
                       let body = (try? JSONSerialization.jsonObject(with: httpBody)) as? [String: Any] {
                        admitBodies.append(body)
                    }
                    reply = (200, Data(#"{"status":"pending"}"#.utf8))
                } else if path.hasSuffix("/d/hood/neighborhood/clan") {
                    reply = (200, Data(#"{"capabilities":{"can_approve_families":true},"clan_config":{"neighborhood_name":"Maple","neighborhood_founder_pubkey":"\#(myHex)","neighborhood_id":"4444444444444444444444444444444444444444444444444444444444444444","founded_at":1,"signature":"sig"},"members":[{"household_founder_pubkey":"\#(myHex)","household_name":"Smiths","neighborhood_founder_pubkey":"\#(myHex)","status":"active","admitted_at":1,"admit_signature":"a"}]}"#.utf8))
                } else if path.hasSuffix("/d/hood/neighborhood/members") {
                    reply = (200, Data(#"{"capabilities":{"can_approve_families":true},"members":[{"household_founder_pubkey":"\#(myHex)","household_name":"Smiths","neighborhood_founder_pubkey":"\#(myHex)","status":"active","admitted_at":1,"admit_signature":"a"}]}"#.utf8))
                } else if path.hasSuffix("/frontdoor/inbox") {
                    reply = (200, Data(#"{"incoming":[],"outgoing":[\#(outgoing)]}"#.utf8))
                } else if path.hasSuffix("/neighborhood/visits") {
                    reply = (200, Data(#"{"visits":[]}"#.utf8))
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
            memberSeed: member.seed, deviceSeed: device.seed, kind: .home,
            neighborhoodMemberships: [NeighborhoodMembership(
                hoodBaseURLString: "https://home.test/api/d/hood",
                neighborhoodName: "Hood", datasetName: "hood")])
        _ = try families.addFamily(record)
        let manager = EnrollmentManager(
            store: families.store(for: record.id), client: client, now: { 1_700_000_000 })
        let model = AppModel(
            enrollmentManager: manager,
            groupSessions: GroupSessionManager(
                identityProvider: { try manager.identity() },
                stateFileURL: FileManager.default.temporaryDirectory
                    .appendingPathComponent("tw-load-admit-\(UUID().uuidString).json")),
            configuration: client.configuration,
            familyStore: families)
        await model.bootstrap()
        await model.people.loadFamilyPermissions()
        defer { withExtendedLifetime(model) {} }
        let hood = try XCTUnwrap(
            model.neighborhoodModel(hoodBaseURLString: "https://home.test/api/d/hood")?.hood)
        admitBodies = []
        await hood.loadNeighborhoodMembers()
        XCTAssertNil(hood.foundingError)
        XCTAssertEqual(
            admitBodies.map { $0["household_founder_pubkey"] as? String },
            [invitedHex, acceptedFirstHex],
            "one sent by link waits for the founder's tap, and one to another neighborhood is not let in here")
        let admit = try XCTUnwrap(admitBodies.first)
        XCTAssertEqual(admit["neighborhood_founder_pubkey"] as? String, myHex)
        XCTAssertEqual(admit["household_founder_pubkey"] as? String, invitedHex)
        XCTAssertEqual(admit["family_id"] as? String, testFamilyIdHex)
        XCTAssertNil(admit["household_name"])
        XCTAssertNotNil(admit["admitted_at"])
        XCTAssertEqual((admit["admit_signature"] as? String)?.count, 128)

        let asked = try XCTUnwrap(JSONDecoder().decode(
            [FrontDoorInvite].self, from: Data("[\(outgoing)]".utf8)).first { $0.invite_id == "ac" })
        admitBodies = []
        await model.frontDoor.approveFamily(asked)
        XCTAssertNil(model.frontDoor.foundingError)
        XCTAssertEqual(
            admitBodies.filter { $0["household_founder_pubkey"] as? String == byLinkHex }.count, 1)
    }
}

/// The neighborhood asks the family's box who is in the family; the
/// phone tells it nothing.
final class FamilyChangesStayHomeTests: XCTestCase {
    override func setUp() { super.setUp(); SodiumKit.initialize() }

    private final class Capture {
        var paths: [String] = []
    }

    @MainActor
    private func makeModel(
        capture: Capture,
        presenceExchangeHandler: LettingInModel.PresenceExchangeHandler? = nil
    ) async throws -> AppModel {
        let member = try SodiumKit.generateSignKeyPair()
        let device = try SodiumKit.generateSignKeyPair()
        let myHex = member.publicKey.twHex
        let otherHex = String(repeating: "bb", count: 32)
        let client = TinyWebClient(
            configuration: TinyWebClientConfiguration(
                baseURL: URL(string: "https://home.test/api")!, apiKey: "k"),
            transport: { request in
                let path = request.url?.path ?? ""
                capture.paths.append(path)
                let reply: (status: Int, body: Data)
                if path.hasSuffix("/enroll/presence-challenge") {
                    reply = (200, Data("{\"nonce\":\"\(String(repeating: "ab", count: 32))\",\"expires_at\":4102444800}".utf8))
                } else if path.hasSuffix("/enroll/approve") {
                    let joinerHex = String(repeating: "dd", count: 32)
                    let joinerDeviceHex = String(repeating: "ee", count: 32)
                    reply = (200, Data("{\"status\":\"approved\",\"member_pubkey\":\"\(joinerHex)\",\"device_pubkey\":\"\(joinerDeviceHex)\",\"approver\":\"founder\"}".utf8))
                } else if path.hasSuffix("/family/roles") {
                    if request.httpMethod == "POST" {
                        reply = (200, Data(#"{}"#.utf8))
                    } else {
                        reply = (200, Data("{\"members\":[{\"member_pubkey\":\"\(myHex)\",\"username\":\"Me\",\"role\":\"founder\",\"membership_kind\":\"resident\"},{\"member_pubkey\":\"\(otherHex)\",\"username\":\"Bee\",\"role\":\"user\",\"membership_kind\":\"resident\"}]}".utf8))
                    }
                } else if path.hasSuffix("/family/remove") {
                    reply = (200, Data(#"{}"#.utf8))
                } else if path.hasSuffix("/household/config") {
                    reply = (200, Data(#"{"household_name":"Smiths"}"#.utf8))
                } else if path.hasSuffix("/family/visibility") {
                    reply = (200, Data(#"{"settings":[],"monitoring_enabled":false}"#.utf8))
                } else if path.hasSuffix("/family/monitoring") {
                    reply = (200, Data(#"{"enabled":false,"set_by":"","updated_at":0}"#.utf8))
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
        let clan = FamilyRecord(
            nodeURLString: "https://home.test/api/d/hood", meta: meta,
            memberSeed: member.seed, deviceSeed: device.seed, kind: .clan)
        _ = try families.addFamily(clan, makeActive: false)
        try families.setActive(id: record.id)
        let manager = EnrollmentManager(
            store: families.store(for: record.id), client: client, now: { 1_700_000_000 })
        let model = AppModel(
            enrollmentManager: manager,
            groupSessions: GroupSessionManager(
                identityProvider: { try manager.identity() },
                stateFileURL: FileManager.default.temporaryDirectory
                    .appendingPathComponent("tw-stayhome-\(UUID().uuidString).json")),
            configuration: client.configuration,
            familyStore: families,
            presenceExchangeHandler: presenceExchangeHandler)
        await model.bootstrap()
        await model.people.loadFamilyPermissions()
        capture.paths = []
        return model
    }

    @MainActor
    func testChangingAndRemovingSomeoneTellsNoNeighborhood() async throws {
        let capture = Capture()
        let model = try await makeModel(capture: capture)
        XCTAssertEqual(model.activeFamilyNeighborhoodMemberships.count, 1)
        capture.paths = []
        let otherHex = String(repeating: "bb", count: 32)
        await model.people.setFamilyRole(member: otherHex, role: .superUser)
        let removed = await model.people.removeFamilyMember(member: otherHex)
        XCTAssertTrue(removed)
        XCTAssertNil(model.people.familyPermissionsError)
        XCTAssertTrue(capture.paths.contains { $0.hasSuffix("/family/remove") })
        XCTAssertFalse(capture.paths.contains { $0.contains("/d/") })
    }

    @MainActor
    func testLettingSomeoneInTellsNoNeighborhood() async throws {
        let capture = Capture()
        let model = try await makeModel(
            capture: capture,
            presenceExchangeHandler: { _, _, _ in
                PresenceExchangeResult(
                    joinerName: "Alex", signature: Data(repeating: 0xCD, count: 64))
            })
        let pending = PendingJoiner(
            code: "abc123",
            displayName: "Alex",
            deviceLabel: "Kid iPhone",
            memberPubkey: String(repeating: "dd", count: 32),
            devicePubkey: String(repeating: "ee", count: 32),
            certHash: String(repeating: "ff", count: 32),
            expiresAt: 4_102_444_800)
        let nearby = NearbyJoiner(
            pending: pending, peripheralId: UUID(), displayName: "Alex", rssi: -50)
        await model.lettingIn.approveNearbyJoin(nearby)
        XCTAssertNil(model.lettingIn.joinApprovalError(for: nearby))
        XCTAssertTrue(capture.paths.contains { $0.hasSuffix("/enroll/approve") })
        XCTAssertFalse(capture.paths.contains { $0.contains("/d/") })
    }
}

// MARK: - Founding next build: inline family naming

final class HouseholdNameRulesTests: XCTestCase {
    override func setUp() { super.setUp(); SodiumKit.initialize() }

    func testWhetherAFamilyHasAName() {
        XCTAssertEqual(HouseholdNameRules.typed("  The Smiths  "), "The Smiths")
        XCTAssertNil(HouseholdNameRules.typed(""))
        XCTAssertNil(HouseholdNameRules.typed("   "))
        XCTAssertTrue(HouseholdNameRules.needsName(currentName: nil))
        XCTAssertTrue(HouseholdNameRules.needsName(currentName: "  "))
        XCTAssertFalse(HouseholdNameRules.needsName(currentName: "The Smiths"))
    }

    func testFoundingPlanSaveThenFoundOnlyWhenUnnamed() {
        XCTAssertEqual(
            FoundingNamePlan.plan(currentHouseholdName: "The Smiths",
                                  inlineFamilyName: nil),
            .foundWithSavedName("The Smiths"))
        XCTAssertEqual(
            FoundingNamePlan.plan(currentHouseholdName: nil,
                                  inlineFamilyName: " The Smiths "),
            .saveThenFound("The Smiths"))
        XCTAssertEqual(
            FoundingNamePlan.plan(currentHouseholdName: "",
                                  inlineFamilyName: "  "),
            .refuseEmptyFamilyName)
    }

    func testSetHouseholdNameRequestShape() async throws {
        var captured: URLRequest?
        let client = TinyWebClient(
            configuration: TinyWebClientConfiguration(
                baseURL: URL(string: "https://home.test/api")!, apiKey: "k"),
            transport: { request in
                captured = request
                return (Data(#"{"enabled_apps":["chat"],"household_name":"The Smiths"}"#.utf8),
                        HTTPURLResponse(
                            url: request.url!, statusCode: 200,
                            httpVersion: "HTTP/1.1",
                            headerFields: ["Content-Type": "application/json"])!)
            },
            now: { Date(timeIntervalSince1970: 1_700_000_000) })
        let identity = TinyWebIdentity(
            member: try SodiumKit.generateSignKeyPair(),
            device: try SodiumKit.generateSignKeyPair())
        let saved = try await client.withIdentity(identity)
            .setHouseholdName("The Smiths")
        XCTAssertEqual(captured?.httpMethod, "POST")
        XCTAssertEqual(captured?.url?.path, "/api/household/config")
        let body = try XCTUnwrap(captured?.httpBody)
        let json = try XCTUnwrap(
            JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(Set(json.keys), ["household_name"])
        XCTAssertEqual(json["household_name"] as? String, "The Smiths")
        XCTAssertEqual(saved.trimmedHouseholdName, "The Smiths")
    }
}

final class FoundingNextBuildFlowTests: XCTestCase {
    override func setUp() { super.setUp(); SodiumKit.initialize() }

    /// Thread-safe recorder for the stub transport. `refreshAll`
    /// runs its loaders concurrently and the client hops off the
    /// main actor, so the transport is called from many tasks at
    /// once: appending to a plain array (the old
    /// `UnsafeMutablePointer` recorder) races `Array.append` and
    /// crashed with EXC_BAD_ACCESS. All recording goes through
    /// the lock; tests read the snapshots.
    final class Recorder {
        private let lock = NSLock()
        private var recordedCalls: [String] = []
        private var recordedFoundBodies: [[String: Any]] = []
        private var recordedSaveBodies: [[String: Any]] = []
        private var recordedInviteBodies: [[String: Any]] = []

        func recordCall(_ call: String) {
            lock.lock(); defer { lock.unlock() }; recordedCalls.append(call)
        }
        func recordFoundBody(_ body: [String: Any]) {
            lock.lock(); defer { lock.unlock() }; recordedFoundBodies.append(body)
        }
        func recordSaveBody(_ body: [String: Any]) {
            lock.lock(); defer { lock.unlock() }; recordedSaveBodies.append(body)
        }
        func recordInviteBody(_ body: [String: Any]) {
            lock.lock(); defer { lock.unlock() }; recordedInviteBodies.append(body)
        }
        var calls: [String] { lock.lock(); defer { lock.unlock() }; return recordedCalls }
        var foundBodies: [[String: Any]] {
            lock.lock(); defer { lock.unlock() }; return recordedFoundBodies
        }
        var saveBodies: [[String: Any]] {
            lock.lock(); defer { lock.unlock() }; return recordedSaveBodies
        }
        var inviteBodies: [[String: Any]] {
            lock.lock(); defer { lock.unlock() }; return recordedInviteBodies
        }
    }

    /// Whether the stub box has founded its neighborhood yet.
    private final class FoundedFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        func set() { lock.lock(); value = true; lock.unlock() }
        var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
    }

    /// One stub box. `recorder` records "METHOD path" in order;
    /// the household name the box holds starts as
    /// `initialHouseholdName`.
    @MainActor
    private func makeModel(
        initialHouseholdName: String,
        saveStatus: Int = 200,
        inviteReply: (status: Int, body: String)? = nil,
        recorder: Recorder? = nil
    ) async throws -> AppModel {
        let member = try SodiumKit.generateSignKeyPair()
        let device = try SodiumKit.generateSignKeyPair()
        let myHex = member.publicKey.twHex
        let founded = FoundedFlag()
        let client = TinyWebClient(
            configuration: TinyWebClientConfiguration(
                baseURL: URL(string: "https://home.test/api")!, apiKey: "k"),
            transport: { request in
                let path = request.url?.path ?? ""
                let method = request.httpMethod ?? "GET"
                recorder?.recordCall("\(method) \(path)")
                func jsonBody() -> [String: Any] {
                    guard let data = request.httpBody,
                          let obj = try? JSONSerialization.jsonObject(with: data),
                          let dict = obj as? [String: Any] else { return [:] }
                    return dict
                }
                let reply: (status: Int, body: Data)
                if path.hasSuffix("/household/config"), method == "POST" {
                    recorder?.recordSaveBody(jsonBody())
                    if saveStatus == 200 {
                        let name = jsonBody()["household_name"] as? String ?? ""
                        reply = (200, Data("{\"enabled_apps\":[\"chat\"],\"household_name\":\"\(name)\"}".utf8))
                    } else {
                        reply = (saveStatus, Data(#"{"error":"Only a household admin may update the household config"}"#.utf8))
                    }
                } else if path.hasSuffix("/node/info") {
                    reply = (200, Data("{\"node_pubkey\":\"\(String(repeating: "33", count: 32))\"}".utf8))
                } else if path.hasSuffix("/family/id") {
                    reply = (200, Data(#"{"family_id":"\#(testFamilyIdHex)"}"#.utf8))
                } else if path.hasSuffix("/neighborhoods/create") {
                    recorder?.recordFoundBody(jsonBody())
                    founded.set()
                    reply = (200, Data("{\"neighborhood_dataset\":\"hood\",\"clan_config\":{\"neighborhood_name\":\"Maple\",\"neighborhood_founder_pubkey\":\"\(myHex)\",\"neighborhood_id\":\"4444444444444444444444444444444444444444444444444444444444444444\",\"founded_at\":1,\"signature\":\"sig\"},\"member\":{\"household_founder_pubkey\":\"\(myHex)\",\"household_name\":\"The Smiths\",\"neighborhood_founder_pubkey\":\"\(myHex)\",\"status\":\"active\",\"admitted_at\":1,\"admit_signature\":\"a\"}}".utf8))
                } else if path.hasSuffix("/neighborhood/invite") {
                    recorder?.recordInviteBody(jsonBody())
                    if let inviteReply {
                        reply = (inviteReply.status, Data(inviteReply.body.utf8))
                    } else {
                        reply = (200, Data(#"{"transport":"words","delivered":false,"invite_id":"aa"}"#.utf8))
                    }
                } else if path.hasSuffix("/neighborhood/admit") {
                    reply = (200, Data(#"{"status":"pending"}"#.utf8))
                } else if path.hasSuffix("/neighborhood/clan") {
                    reply = (200, Data("{\"clan_config\":{\"neighborhood_name\":\"Maple\",\"neighborhood_founder_pubkey\":\"\(myHex)\",\"neighborhood_id\":\"4444444444444444444444444444444444444444444444444444444444444444\",\"founded_at\":1,\"signature\":\"sig\"},\"members\":[{\"household_founder_pubkey\":\"\(myHex)\",\"household_name\":\"The Smiths\",\"neighborhood_founder_pubkey\":\"\(myHex)\",\"status\":\"active\",\"admitted_at\":1,\"admit_signature\":\"a\"}]}".utf8))
                } else if path.hasSuffix("/neighborhood/members") {
                    reply = (200, Data(#"{"members":[]}"#.utf8))
                } else if path.hasSuffix("/family/neighborhoods") {
                    // The family's box lists what it founded.
                    reply = founded.isSet
                        ? (200, Data(#"{"neighborhoods":[{"dataset":"hood","name":"Maple","status":"active"}]}"#.utf8))
                        : (200, Data(#"{"neighborhoods":[]}"#.utf8))
                } else if path.hasSuffix("/frontdoor/inbox") {
                    reply = (200, Data(#"{"incoming":[],"outgoing":[]}"#.utf8))
                } else if path.hasSuffix("/family/roles") {
                    reply = (200, Data("{\"members\":[{\"member_pubkey\":\"\(myHex)\",\"username\":\"Me\",\"role\":\"founder\"}]}".utf8))
                } else if path.hasSuffix("/household/config") {
                    reply = (200, Data("{\"enabled_apps\":[\"chat\"],\"household_name\":\"\(initialHouseholdName)\"}".utf8))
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
            store: families.store(for: record.id), client: client,
            now: { 1_700_000_000 })
        let model = AppModel(
            enrollmentManager: manager,
            groupSessions: GroupSessionManager(
                identityProvider: { try manager.identity() },
                stateFileURL: FileManager.default.temporaryDirectory
                    .appendingPathComponent("tw-fnb-\(UUID().uuidString).json")),
            configuration: client.configuration,
            familyStore: families)
        await model.bootstrap()
        await model.people.loadFamilyPermissions()
        return model
    }

    @MainActor
    func testUnnamedFamilySavesNameThenFounds() async throws {
        let recorder = Recorder()
        let model = try await makeModel(
            initialHouseholdName: "", recorder: recorder)
        await model.frontDoor.foundNeighborhood(named: "Maple", familyName: " The Smiths ")
        XCTAssertNil(model.frontDoor.foundingError)
        XCTAssertEqual(recorder.saveBodies.count, 1)
        XCTAssertEqual(recorder.saveBodies.first?["household_name"] as? String, "The Smiths")
        XCTAssertEqual(recorder.foundBodies.count, 1)
        XCTAssertNil(
            recorder.foundBodies.first?["founding_household_name"],
            "the box asks the family its name")
        let saveIndex = try XCTUnwrap(recorder.calls.firstIndex {
            $0.hasPrefix("POST") && $0.hasSuffix("/household/config") })
        let foundIndex = try XCTUnwrap(recorder.calls.firstIndex {
            $0.hasSuffix("/neighborhoods/create") })
        XCTAssertLessThan(saveIndex, foundIndex,
                          "the name must be saved to the box before founding")
        XCTAssertEqual(model.familyConfig.trimmedHouseholdName, "The Smiths")
    }

    @MainActor
    func testNameSaveFailureStopsFounding() async throws {
        let recorder = Recorder()
        let model = try await makeModel(
            initialHouseholdName: "", saveStatus: 403, recorder: recorder)
        await model.frontDoor.foundNeighborhood(named: "Maple", familyName: "The Smiths")
        XCTAssertFalse(recorder.calls.contains { $0.hasSuffix("/neighborhoods/create") },
                       "founding must not proceed when the name save fails")
        let error = try XCTUnwrap(model.frontDoor.foundingError)
        XCTAssertTrue(error.contains("Could not save your family name"))
        XCTAssertTrue(error.contains("household admin"))
    }

    @MainActor
    func testAlreadyNamedFamilyFoundsWithoutSave() async throws {
        let recorder = Recorder()
        let model = try await makeModel(
            initialHouseholdName: "The Smiths", recorder: recorder)
        await model.frontDoor.foundNeighborhood(named: "Maple")
        XCTAssertNil(model.frontDoor.foundingError)
        XCTAssertFalse(recorder.calls.contains {
            $0.hasPrefix("POST") && $0.hasSuffix("/household/config") })
        XCTAssertTrue(recorder.calls.contains { $0.hasSuffix("/neighborhoods/create") })
    }
}

/// Williams ruling (Dec 15): neighborhood invites check
/// NEIGHBORHOOD founder status only; family founder status must
/// not matter.
final class NeighborhoodInviteGateTests: XCTestCase {
    override func setUp() { super.setUp(); SodiumKit.initialize() }

    @MainActor
    func testNeighborhoodFounderWhoIsNotFamilyFounderCanInvite() async throws {
        // Build a model where we know myHex first, then wire the
        // transport's clan config founder to it, with family role
        // "user" (not family founder). Invite must succeed.
        let member = try SodiumKit.generateSignKeyPair()
        let device = try SodiumKit.generateSignKeyPair()
        let myHex = member.publicKey.twHex
        var calls: [String] = []
        let client = TinyWebClient(
            configuration: TinyWebClientConfiguration(
                baseURL: URL(string: "https://home.test/api")!, apiKey: "k"),
            transport: { request in
                let path = request.url?.path ?? ""
                calls.append(path)
                let reply: (status: Int, body: Data)
                if path.hasSuffix("/d/hood/neighborhood/admit") {
                    reply = (200, Data(#"{"status":"pending"}"#.utf8))
                } else if path.hasSuffix("/d/hood/neighborhood/clan") {
                    reply = (200, Data(#"{"capabilities":{"can_approve_families":true},"clan_config":{"neighborhood_name":"Maple","neighborhood_founder_pubkey":"\#(myHex)","neighborhood_id":"4444444444444444444444444444444444444444444444444444444444444444","founded_at":1,"signature":"sig"},"members":[{"household_founder_pubkey":"\#(myHex)","household_name":"Smiths","neighborhood_founder_pubkey":"\#(myHex)","status":"active","admitted_at":1,"admit_signature":"a"}]}"#.utf8))
                } else if path.hasSuffix("/neighborhood/invite") {
                    reply = (200, Data(#"{"transport":"direct","delivered":true,"invite_id":"aa"}"#.utf8))
                } else if path.hasSuffix("/frontdoor/inbox") {
                    reply = (200, Data(#"{"incoming":[],"outgoing":[]}"#.utf8))
                } else if path.hasSuffix("/family/roles") {
                    reply = (200, Data("{\"members\":[{\"member_pubkey\":\"\(myHex)\",\"username\":\"Me\",\"role\":\"user\"}]}".utf8))
                } else if path.hasSuffix("/household/config") {
                    reply = (200, Data(#"{"household_name":"Smiths"}"#.utf8))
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
            memberSeed: member.seed, deviceSeed: device.seed, kind: .home,
            neighborhoodMemberships: [NeighborhoodMembership(
                hoodBaseURLString: "https://home.test/api/d/hood",
                neighborhoodName: "Hood", datasetName: "hood")])
        _ = try families.addFamily(record)
        let manager = EnrollmentManager(
            store: families.store(for: record.id), client: client, now: { 1_700_000_000 })
        let model = AppModel(
            enrollmentManager: manager,
            groupSessions: GroupSessionManager(
                identityProvider: { try manager.identity() },
                stateFileURL: FileManager.default.temporaryDirectory
                    .appendingPathComponent("tw-invite-gate-\(UUID().uuidString).json")),
            configuration: client.configuration,
            familyStore: families)
        await model.bootstrap()
        await model.people.loadFamilyPermissions()
        XCTAssertNotEqual(model.myFamilyRole, .founder, "scenario requires NOT a family founder")
        defer { withExtendedLifetime(model) {} }
        let hood = try XCTUnwrap(
            model.neighborhoodModel(hoodBaseURLString: "https://home.test/api/d/hood")?.hood)
        await hood.inviteFamilyToNeighborhood(
            targetBoxURL: "https://target.test/api")
        XCTAssertNil(hood.foundingError)
        XCTAssertTrue(calls.contains(where: { $0.hasSuffix("/neighborhood/invite") }),
                      "neighborhood founder who is not a family founder can invite")
    }

    @MainActor
    func testNonNeighborhoodFounderCannotInvite() async throws {
        let member = try SodiumKit.generateSignKeyPair()
        let device = try SodiumKit.generateSignKeyPair()
        let myHex = member.publicKey.twHex
        let otherFounder = String(repeating: "c", count: 64)
        var calls: [String] = []
        let client = TinyWebClient(
            configuration: TinyWebClientConfiguration(
                baseURL: URL(string: "https://home.test/api")!, apiKey: "k"),
            transport: { request in
                let path = request.url?.path ?? ""
                calls.append(path)
                let reply: (status: Int, body: Data)
                if path.hasSuffix("/d/hood/neighborhood/admit") {
                    reply = (200, Data(#"{"status":"pending"}"#.utf8))
                } else if path.hasSuffix("/d/hood/neighborhood/clan") {
                    reply = (200, Data(#"{"capabilities":{"can_approve_families":false},"clan_config":{"neighborhood_name":"Maple","neighborhood_founder_pubkey":"\#(otherFounder)","neighborhood_id":"4444444444444444444444444444444444444444444444444444444444444444","founded_at":1,"signature":"sig"},"members":[]}"#.utf8))
                } else if path.hasSuffix("/neighborhood/invite") {
                    reply = (200, Data(#"{"transport":"direct","delivered":true,"invite_id":"aa"}"#.utf8))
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
            memberSeed: member.seed, deviceSeed: device.seed, kind: .home,
            neighborhoodMemberships: [NeighborhoodMembership(
                hoodBaseURLString: "https://home.test/api/d/hood",
                neighborhoodName: "Hood", datasetName: "hood")])
        _ = try families.addFamily(record)
        let manager = EnrollmentManager(
            store: families.store(for: record.id), client: client, now: { 1_700_000_000 })
        let model = AppModel(
            enrollmentManager: manager,
            groupSessions: GroupSessionManager(
                identityProvider: { try manager.identity() },
                stateFileURL: FileManager.default.temporaryDirectory
                    .appendingPathComponent("tw-invite-gate-\(UUID().uuidString).json")),
            configuration: client.configuration,
            familyStore: families)
        await model.bootstrap()
        await model.people.loadFamilyPermissions()
        XCTAssertEqual(model.myFamilyRole, .founder, "scenario: family founder but NOT neighborhood founder")
        defer { withExtendedLifetime(model) {} }
        let hood = try XCTUnwrap(
            model.neighborhoodModel(hoodBaseURLString: "https://home.test/api/d/hood")?.hood)
        await hood.inviteFamilyToNeighborhood(
            targetBoxURL: "https://target.test/api")
        XCTAssertEqual(hood.foundingError, "Only the neighborhood founder can send invites.")
        XCTAssertFalse(calls.contains(where: { $0.hasSuffix("/neighborhood/invite") }))
        XCTAssertFalse(calls.contains(where: { $0.hasSuffix("/neighborhood/admit") }))
    }
}

/// Front Door placement and bulletin label (Williams live test,
/// Dec 15): membership lives at the Front Door, never the home
/// screen; the neighborhood bulletin reads as a board.
final class FrontDoorAndBulletinTests: XCTestCase {
    func testMembershipLivesAtFrontDoorNotHome() {
        XCTAssertTrue(NeighborhoodPolicy.showsMembershipAtFrontDoor(isClan: true))
        XCTAssertFalse(NeighborhoodPolicy.showsMembershipAtFrontDoor(isClan: false))
        // No home counterpart: the home exposes no management via
        // `NeighborhoodMembersViewState` for `.neighborhoodHome`
        // (see testMemberManagementStateOnlyAtFrontDoor below).
    }

    func testNeighborhoodBulletinReadsAsBulletinBoard() {
        XCTAssertEqual(NeighborhoodPolicy.bulletinTitle(isClan: true), "Bulletin Board")
        XCTAssertEqual(NeighborhoodPolicy.bulletinTitle(isClan: false), "Living Room")
    }

    /// Home state never carries management, even when the box
    /// grants every capability; Front Door state carries exactly
    /// the gated actions (no remove for your own or a removed
    /// family, invite only for the neighborhood founder's gate).
    func testMemberManagementStateOnlyAtFrontDoor() {
        let me = String(repeating: "a", count: 64)
        let other = String(repeating: "b", count: 64)
        func row(_ founder: String, _ name: String, _ status: String,
                 _ can: Capabilities?) -> NeighborhoodMemberRow {
            NeighborhoodMemberRow(
                household_founder_pubkey: founder, household_name: name,
                neighborhood_founder_pubkey: other, status: status,
                admitted_at: 1, admit_signature: "aa",
                accepted_at: nil, accept_signature: nil,
                removed_at: nil, removed_signature: nil,
                capabilities: can)
        }
        let members = [
            row(me, "Mine", "active", Capabilities([.remove, .withdraw])),
            row(other, "Others", "active", Capabilities([.remove])),
            row(String(repeating: "c", count: 64), "Gone", "removed",
                Capabilities([.remove])),
        ]
        let home = NeighborhoodMembersViewState.make(
            members: members, neighborhoodCan: Capabilities([.approveFamilies]),
            myPubkeyHex: me, canWithdraw: true,
            surface: .neighborhoodHome)
        XCTAssertEqual(home.members.map(\.household_name), ["Mine", "Others"])
        XCTAssertFalse(home.showsManagement)
        XCTAssertTrue(home.removableMembers.isEmpty)
        XCTAssertFalse(home.canInvite)
        XCTAssertFalse(home.canWithdraw)

        let door = NeighborhoodMembersViewState.make(
            members: members, neighborhoodCan: Capabilities([.approveFamilies]),
            myPubkeyHex: me, canWithdraw: true,
            surface: .frontDoor)
        XCTAssertEqual(door.members.map(\.household_name), ["Mine", "Others"])
        XCTAssertTrue(door.showsManagement)
        XCTAssertEqual(door.removableMembers.map(\.household_name), ["Others"])
        XCTAssertTrue(door.canInvite)
        XCTAssertTrue(door.canWithdraw)

        let noInvite = NeighborhoodMembersViewState.make(
            members: members, neighborhoodCan: .nothing,
            myPubkeyHex: me, canWithdraw: false,
            surface: .frontDoor)
        XCTAssertFalse(noInvite.canInvite)
        XCTAssertFalse(noInvite.canWithdraw)
    }

    /// Removed families are hidden on both surfaces: an active and
    /// a pending family show, a removed family does not.
    func testRemovedFamiliesHiddenOnBothSurfaces() {
        let founder = String(repeating: "f", count: 64)
        func row(_ founder: String, _ name: String, _ status: String) -> NeighborhoodMemberRow {
            NeighborhoodMemberRow(
                household_founder_pubkey: founder, household_name: name,
                neighborhood_founder_pubkey: founder, status: status,
                admitted_at: 1, admit_signature: "aa",
                accepted_at: nil, accept_signature: nil,
                removed_at: status == "removed" ? 2 : nil,
                removed_signature: status == "removed" ? "bb" : nil,
                capabilities: nil)
        }
        let roster = [
            row(String(repeating: "a", count: 64), "Active", "active"),
            row(String(repeating: "b", count: 64), "Pending", "pending"),
            row(String(repeating: "c", count: 64), "Removed", "removed"),
        ]
        for surface in [NeighborhoodMembersSurface.neighborhoodHome, .frontDoor] {
            let state = NeighborhoodMembersViewState.make(
                members: roster, neighborhoodCan: .nothing,
                myPubkeyHex: founder, canWithdraw: false,
                surface: surface)
            XCTAssertEqual(
                state.members.map(\.household_name), ["Active", "Pending"],
                "surface \(surface) must show active and pending, not removed")
            XCTAssertFalse(state.members.contains { $0.status == "removed" })
        }
    }
}
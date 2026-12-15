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

    // Vectors below were computed independently with python3 /
    // hashlib from the identity.rs layouts (domain bytes, raw
    // 0xAA/0xBB keys, SHA256 of string fields, little-endian u64
    // timestamps), then hard-coded here as literals.
    func testRemainingFoundingDigestVectors() throws {
        let nf = Data(repeating: 0xAA, count: 32)
        let hf = Data(repeating: 0xBB, count: 32)
        let admit = try Digests.neighborhoodAdmitDigest(
            neighborhoodFounderPubkey: nf,
            householdFounderPubkey: hf,
            householdName: "Household B",
            admittedAt: 1_700_086_402)
        XCTAssertEqual(
            admit.twHex,
            "56066f3c9ad29c57defe8eb8a56afefe6603d78e9902089a80e13c3a0b3cfdf5")
        let remove = try Digests.neighborhoodRemoveDigest(
            neighborhoodFounderPubkey: nf,
            householdFounderPubkey: hf,
            removedAt: 1_700_086_403)
        XCTAssertEqual(
            remove.twHex,
            "6f76114d8583b0112f568c0c3936c4f1d46f29e5e7db57de229c87e01dd1e972")
        let withdraw = try Digests.neighborhoodWithdrawDigest(
            neighborhoodFounderPubkey: nf,
            householdFounderPubkey: hf,
            removedAt: 1_700_086_404)
        XCTAssertEqual(
            withdraw.twHex,
            "fd2549017c5de3406c32cc7187d81e35612a44b5b930240f0888e9b7a0904db5")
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
    override func setUp() { super.setUp(); SodiumKit.initialize() }

    private static let foundingKeys: Set<String> = [
        "invite_id", "neighborhood_name", "neighborhood_dataset",
        "neighborhood_founder_pubkey", "neighborhood_household_id",
        "founding_box_url", "target_box_url",
        "invited_household_founder_pubkey", "invited_household_name",
        "member_families", "expires_at", "verifier_hash",
        "sealed_payload", "signature",
    ]

    func testInviteBuilderEmitsExactlyFoundingPayloadKeys() throws {
        let member = try SodiumKit.generateSignKeyPair()
        let identity = TinyWebIdentity(member: member, device: member)
        let invitedHex = String(repeating: "b", count: 64)
        let built = try NeighborhoodInviteBuilder.build(
            identity: identity,
            neighborhoodName: "Maple Clan",
            neighborhoodDataset: "hood",
            foundingBoxURL: "https://founding.test/api",
            targetBoxURL: "https://target.test/api",
            invitedFounderHex: invitedHex,
            invitedHouseholdName: "Household B",
            memberFamilies: [NeighborhoodMemberFamily(
                household_founder_pubkey: member.publicKey.twHex,
                household_name: "Founding Household")],
            now: 1_700_000_000)
        XCTAssertEqual(Set(built.body.keys), Self.foundingKeys)
        XCTAssertEqual(built.body["invited_household_founder_pubkey"] as? String, invitedHex)
        // The received link rebuilds the same full payload for redeem.
        let link = try XCTUnwrap(built.link)
        let parsed = try RemoteInviteLinkCodec.parse(link)
        let words = try XCTUnwrap(built.words)
        let derived = try FoundingInvitePayload.fromReceivedLink(parsed, words: words)
        XCTAssertEqual(derived.payload.neighborhood_name, "Maple Clan")
        XCTAssertEqual(derived.payload.invited_household_founder_pubkey, invitedHex)
        XCTAssertEqual(Set(derived.payload.body().keys), Self.foundingKeys)
        XCTAssertEqual(
            derived.payload.redeemBody(wordKeyHex: derived.wordKeyHex)["verifier_hash"] as? String,
            built.body["verifier_hash"] as? String)
    }

    func testInviteBuilderOmitsInvitedFounderWhenBlank() throws {
        let member = try SodiumKit.generateSignKeyPair()
        let identity = TinyWebIdentity(member: member, device: member)
        let built = try NeighborhoodInviteBuilder.build(
            identity: identity,
            neighborhoodName: "Maple Clan",
            neighborhoodDataset: "hood",
            foundingBoxURL: "https://founding.test/api",
            targetBoxURL: "https://target.test/api",
            invitedFounderHex: nil,
            invitedHouseholdName: nil,
            memberFamilies: [],
            now: 1_700_000_000)
        XCTAssertNil(built.body["invited_household_founder_pubkey"])
        XCTAssertNil(built.body["invited_household_name"])
        XCTAssertEqual(
            Set(built.body.keys),
            Self.foundingKeys.subtracting(
                ["invited_household_founder_pubkey", "invited_household_name"]))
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
            neighborhood_household_id: String(repeating: "b", count: 64),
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
            neighborhood_dataset: "hood",
            neighborhood_household_id: String(repeating: "b", count: 64),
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

    @MainActor
    func testInviteFromHomeAdmitsOnHoodBeforeIssuingInvite() async throws {
        let member = try SodiumKit.generateSignKeyPair()
        let device = try SodiumKit.generateSignKeyPair()
        let myHex = member.publicKey.twHex
        let invitedHex = String(repeating: "b", count: 64)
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
                    reply = (200, Data(#"{"clan_config":{"neighborhood_name":"Maple","neighborhood_founder_pubkey":"\#(myHex)","household_id":"\#(myHex)","founding_household_name":"Smiths","founded_at":1,"signature":"sig"},"members":[{"household_founder_pubkey":"\#(myHex)","household_name":"Smiths","neighborhood_founder_pubkey":"\#(myHex)","status":"active","admitted_at":1,"admit_signature":"a"}]}"#.utf8))
                } else if path.hasSuffix("/neighborhood/invite") {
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
            memberSeed: member.seed, deviceSeed: device.seed, kind: .home)
        _ = try families.addFamily(record)
        let manager = EnrollmentManager(
            store: families.store(for: record.id), client: client, now: { 1_700_000_000 })
        let model = AppModel(
            enrollmentManager: manager,
            groupSessions: GroupSessionManager(
                identityProvider: { try manager.identity() },
                stateFileURL: FileManager.default.temporaryDirectory
                    .appendingPathComponent("tw-invite-order-\(UUID().uuidString).json")),
            configuration: client.configuration,
            familyStore: families)
        await model.bootstrap()
        await model.loadFamilyPermissions()
        await model.inviteFamilyToNeighborhood(
            targetBoxURL: "https://target.test/api",
            invitedFounderHex: invitedHex,
            invitedHouseholdName: "Household B")
        XCTAssertNil(model.foundingError)
        let admitIndex = try XCTUnwrap(
            calls.firstIndex(where: { $0.hasSuffix("/neighborhood/admit") }))
        let inviteIndex = try XCTUnwrap(
            calls.firstIndex(where: { $0.hasSuffix("/neighborhood/invite") }))
        XCTAssertLessThan(admitIndex, inviteIndex, "hood admit must precede invite issue")
        // From the home Front Door the admit must go to the hood
        // dataset base, not the primary base (Blocker B2).
        XCTAssertTrue(calls[admitIndex].hasSuffix("/d/hood/neighborhood/admit"))
        XCTAssertEqual(calls[inviteIndex], "/api/neighborhood/invite")
    }
}

// MARK: - Founding next build: inline naming + invite by family name

final class HouseholdNameRulesTests: XCTestCase {
    override func setUp() { super.setUp(); SodiumKit.initialize() }

    func testNameValidationMatchesBoxRules() {
        XCTAssertEqual(HouseholdNameRules.validated("  The Smiths  "),
                       .success("The Smiths"))
        XCTAssertEqual(HouseholdNameRules.validated(""), .failure(.empty))
        XCTAssertEqual(HouseholdNameRules.validated("   "), .failure(.empty))
        XCTAssertEqual(
            HouseholdNameRules.validated(String(repeating: "a", count: 80)),
            .success(String(repeating: "a", count: 80)))
        XCTAssertEqual(
            HouseholdNameRules.validated(String(repeating: "a", count: 81)),
            .failure(.tooLong))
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
        XCTAssertEqual(
            FoundingNamePlan.plan(
                currentHouseholdName: nil,
                inlineFamilyName: String(repeating: "a", count: 81)),
            .refuseFamilyNameTooLong)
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

    /// One stub box. `calls` records "METHOD path" in order; the
    /// household name the box holds starts as `initialHouseholdName`.
    @MainActor
    private func makeModel(
        initialHouseholdName: String,
        saveStatus: Int = 200,
        inviteReply: (status: Int, body: String)? = nil,
        calls: UnsafeMutablePointer<[String]>? = nil,
        foundBodies: UnsafeMutablePointer<[[String: Any]]>? = nil,
        saveBodies: UnsafeMutablePointer<[[String: Any]]>? = nil,
        inviteBodies: UnsafeMutablePointer<[[String: Any]]>? = nil
    ) async throws -> AppModel {
        let member = try SodiumKit.generateSignKeyPair()
        let device = try SodiumKit.generateSignKeyPair()
        let myHex = member.publicKey.twHex
        let client = TinyWebClient(
            configuration: TinyWebClientConfiguration(
                baseURL: URL(string: "https://home.test/api")!, apiKey: "k"),
            transport: { request in
                let path = request.url?.path ?? ""
                let method = request.httpMethod ?? "GET"
                calls?.pointee.append("\(method) \(path)")
                func jsonBody() -> [String: Any] {
                    guard let data = request.httpBody,
                          let obj = try? JSONSerialization.jsonObject(with: data),
                          let dict = obj as? [String: Any] else { return [:] }
                    return dict
                }
                let reply: (status: Int, body: Data)
                if path.hasSuffix("/household/config"), method == "POST" {
                    saveBodies?.pointee.append(jsonBody())
                    if saveStatus == 200 {
                        let name = jsonBody()["household_name"] as? String ?? ""
                        reply = (200, Data("{\"enabled_apps\":[\"chat\"],\"household_name\":\"\(name)\"}".utf8))
                    } else {
                        reply = (saveStatus, Data(#"{"error":"Only a household admin may update the household config"}"#.utf8))
                    }
                } else if path.hasSuffix("/neighborhood/found") {
                    foundBodies?.pointee.append(jsonBody())
                    reply = (200, Data("{\"clan_config\":{\"neighborhood_name\":\"Maple\",\"neighborhood_founder_pubkey\":\"\(myHex)\",\"household_id\":\"\(myHex)\",\"founding_household_name\":\"The Smiths\",\"founded_at\":1,\"signature\":\"sig\"},\"member\":{\"household_founder_pubkey\":\"\(myHex)\",\"household_name\":\"The Smiths\",\"neighborhood_founder_pubkey\":\"\(myHex)\",\"status\":\"active\",\"admitted_at\":1,\"admit_signature\":\"a\"}}".utf8))
                } else if path.hasSuffix("/neighborhood/invite") {
                    inviteBodies?.pointee.append(jsonBody())
                    if let inviteReply {
                        reply = (inviteReply.status, Data(inviteReply.body.utf8))
                    } else {
                        reply = (200, Data(#"{"transport":"words","delivered":false,"invite_id":"aa"}"#.utf8))
                    }
                } else if path.hasSuffix("/neighborhood/admit") {
                    reply = (200, Data(#"{"status":"pending"}"#.utf8))
                } else if path.hasSuffix("/neighborhood/clan") {
                    reply = (200, Data("{\"clan_config\":{\"neighborhood_name\":\"Maple\",\"neighborhood_founder_pubkey\":\"\(myHex)\",\"household_id\":\"\(myHex)\",\"founding_household_name\":\"The Smiths\",\"founded_at\":1,\"signature\":\"sig\"},\"members\":[{\"household_founder_pubkey\":\"\(myHex)\",\"household_name\":\"The Smiths\",\"neighborhood_founder_pubkey\":\"\(myHex)\",\"status\":\"active\",\"admitted_at\":1,\"admit_signature\":\"a\"}]}".utf8))
                } else if path.hasSuffix("/neighborhood/members") {
                    reply = (200, Data(#"{"members":[]}"#.utf8))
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
        await model.loadFamilyPermissions()
        return model
    }

    @MainActor
    func testUnnamedFamilySavesNameThenFounds() async throws {
        var calls: [String] = []
        var foundBodies: [[String: Any]] = []
        var saveBodies: [[String: Any]] = []
        let model = try await withUnsafeMutablePointers(
            &calls, &foundBodies, &saveBodies
        ) { c, f, s in
            try await makeModel(initialHouseholdName: "", calls: c,
                                foundBodies: f, saveBodies: s)
        }
        await model.foundNeighborhood(named: "Maple", familyName: " The Smiths ")
        XCTAssertNil(model.foundingError)
        XCTAssertEqual(saveBodies.count, 1)
        XCTAssertEqual(saveBodies.first?["household_name"] as? String, "The Smiths")
        XCTAssertEqual(foundBodies.count, 1)
        XCTAssertEqual(
            foundBodies.first?["founding_household_name"] as? String, "The Smiths")
        let saveIndex = try XCTUnwrap(calls.firstIndex {
            $0.hasPrefix("POST") && $0.hasSuffix("/household/config") })
        let foundIndex = try XCTUnwrap(calls.firstIndex {
            $0.hasSuffix("/neighborhood/found") })
        XCTAssertLessThan(saveIndex, foundIndex,
                          "the name must be saved to the box before founding")
        XCTAssertEqual(model.familyConfig.trimmedHouseholdName, "The Smiths")
    }

    @MainActor
    func testNameSaveFailureStopsFounding() async throws {
        var calls: [String] = []
        let model = try await withUnsafeMutablePointer(&calls) { c in
            try await makeModel(initialHouseholdName: "", saveStatus: 403, calls: c)
        }
        await model.foundNeighborhood(named: "Maple", familyName: "The Smiths")
        XCTAssertFalse(calls.contains { $0.hasSuffix("/neighborhood/found") },
                       "founding must not proceed when the name save fails")
        let error = try XCTUnwrap(model.foundingError)
        XCTAssertTrue(error.contains("Could not save your family name"))
        XCTAssertTrue(error.contains("household admin"))
    }

    @MainActor
    func testAlreadyNamedFamilyFoundsWithoutSave() async throws {
        var calls: [String] = []
        let model = try await withUnsafeMutablePointer(&calls) { c in
            try await makeModel(initialHouseholdName: "The Smiths", calls: c)
        }
        await model.foundNeighborhood(named: "Maple")
        XCTAssertNil(model.foundingError)
        XCTAssertFalse(calls.contains {
            $0.hasPrefix("POST") && $0.hasSuffix("/household/config") })
        XCTAssertTrue(calls.contains { $0.hasSuffix("/neighborhood/found") })
    }

    @MainActor
    func testInviteByNameValidationRefusesBeforeAnyRequest() async throws {
        var calls: [String] = []
        let model = try await withUnsafeMutablePointer(&calls) { c in
            try await makeModel(initialHouseholdName: "The Smiths", calls: c)
        }
        calls.removeAll()
        await model.inviteFamilyByName(rawFamilyName: "   ")
        XCTAssertEqual(model.foundingError, "Enter the other family’s name.")
        await model.inviteFamilyByName(
            rawFamilyName: String(repeating: "a", count: 81))
        XCTAssertTrue(try XCTUnwrap(model.foundingError).contains("too long"))
        XCTAssertFalse(calls.contains { $0.hasSuffix("/neighborhood/invite") },
                       "an invalid name must refuse before any invite request")
        XCTAssertEqual(InviteByFamilyName.validated("  The Joneses "),
                       .success("The Joneses"))
    }

    @MainActor
    func testInviteByNameUnknownNameFailsLoudly() async throws {
        var invites: [[String: Any]] = []
        let model = try await withUnsafeMutablePointer(&invites) { inv in
            try await makeModel(
                initialHouseholdName: "The Smiths",
                inviteReply: (400, #"{"error":"No family with that name was found"}"#),
                inviteBodies: inv)
        }
        await model.inviteFamilyByName(rawFamilyName: "The Nobodies")
        XCTAssertEqual(invites.count, 1)
        XCTAssertEqual(invites.first?["target_family_name"] as? String, "The Nobodies")
        XCTAssertEqual(invites.first?["invited_household_name"] as? String, "The Nobodies")
        XCTAssertEqual(invites.first?["target_box_url"] as? String, "")
        let error = try XCTUnwrap(model.foundingError,
                                  "an unknown name must fail loudly, never silently")
        XCTAssertTrue(error.contains("Could not invite"))
        XCTAssertTrue(error.contains("No family with that name was found"))
        XCTAssertNil(model.foundingInviteWords)
        XCTAssertNil(model.foundingInviteLink)
    }

    @MainActor
    func testInviteByNameWordsFallbackStillSharesLinkAndWords() async throws {
        let model = try await makeModel(initialHouseholdName: "The Smiths")
        await model.inviteFamilyByName(rawFamilyName: "The Joneses")
        XCTAssertNil(model.foundingError)
        XCTAssertNotNil(model.foundingInviteWords)
        XCTAssertNotNil(model.foundingInviteLink)
    }
}

/// Small helper so flow tests can hand pointers to their recorders
/// into the model factory without copying the harness.
@MainActor
private func withUnsafeMutablePointer<T, R>(
    _ value: UnsafeMutablePointer<T>,
    _ body: (UnsafeMutablePointer<T>) async throws -> R
) async throws -> R { try await body(value) }

@MainActor
private func withUnsafeMutablePointers<A, B, C, R>(
    _ a: UnsafeMutablePointer<A>, _ b: UnsafeMutablePointer<B>,
    _ c: UnsafeMutablePointer<C>,
    _ body: (UnsafeMutablePointer<A>, UnsafeMutablePointer<B>,
             UnsafeMutablePointer<C>) async throws -> R
) async throws -> R { try await body(a, b, c) }
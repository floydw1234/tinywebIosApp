import XCTest
@testable import TinyWeb

/// A family's front door to neighborhoods, and one neighborhood on its
/// own model: what each sends to its box and shows, whichever class
/// holds the code. Founding, accepting, inviting, leaving and
/// knocking are covered in `FoundingTests` and
/// `HoodRemovalPurgeTests`.
final class NeighborhoodModelTests: XCTestCase {
    private let hoodURL = "https://home.test/api/d/hood"
    private let other = String(repeating: "b", count: 64)

    /// The phone holds its family; a neighborhood only looks at it.
    private var kept: AppModel?
    override func tearDown() { kept = nil }

    private func row(_ founder: String, _ name: String, _ can: String = "{}") -> String {
        #"{"household_founder_pubkey":"\#(founder)","household_name":"\#(name)","neighborhood_founder_pubkey":"\#(other)","status":"active","admitted_at":1,"admit_signature":"aa","capabilities":\#(can)}"#
    }

    /// Real-length keys: answering a knock signs over them.
    private let visit = #"{"visit_id":"v1","visitor_member_pubkey":"\#(String(repeating: "aa", count: 32))","visitor_household_founder_pubkey":"\#(String(repeating: "bb", count: 32))","host_household_founder_pubkey":"\#(String(repeating: "cc", count: 32))","status":"pending","knocked_at":1,"knock_signature":"ss","capabilities":{"can_decide":true}}"#

    private func body(_ box: PretendBox, _ what: String) throws -> [String: Any] {
        let sent = try XCTUnwrap(box.sent.last { $0.what == what }, "\(what) was never sent")
        return try XCTUnwrap(JSONSerialization.jsonObject(with: sent.body) as? [String: Any])
    }

    /// The founder's phone in a family that belongs to one neighborhood
    /// of two families.
    @MainActor
    private func inANeighborhood(
        _ box: PretendBox
    ) async throws -> (family: AppModel, hood: NeighborhoodModel, me: String) {
        let (family, me) = try await box.phone()
        box.answer("/family/roles", #"{"members":[{"member_pubkey":"\#(me)","username":"Me","role":"founder","membership_kind":"resident"}]}"#)
        box.answer("/family/visibility", #"{"visibility":[],"monitoring_enabled":false}"#)
        box.answer("/family/monitoring", #"{"enabled":false}"#)
        box.answer("/d/hood/neighborhood/members", "{\"members\":[\(row(me, "Mine", #"{"can_withdraw":true}"#)),\(row(other, "Others"))]}")
        box.answer("/d/hood/neighborhood/clan", #"{"clan_config":{"neighborhood_name":"Maple Street","neighborhood_founder_pubkey":"\#(other)","neighborhood_id":"4444444444444444444444444444444444444444444444444444444444444444","founded_at":1,"signature":"sig"},"members":[]}"#)
        box.answer("/d/hood/neighborhood/visits", "{\"visits\":[\(visit)]}")
        await family.people.loadFamilyPermissions()
        box.answer("/family/neighborhoods", listed(("hood", "Maple Street")))
        try await family.frontDoor.loadNeighborhoods()
        let hood = try XCTUnwrap(family.neighborhoodModel(hoodBaseURLString: hoodURL)?.hood)
        kept = family
        return (family, hood, me)
    }

    /// The first screen shows the family's neighborhoods before the app
    /// has read who this phone is. The neighborhood must learn it too:
    /// it did not, and its board never loaded (Dec 25, 2026).
    @MainActor
    func testANeighborhoodDrawnBeforeLaunchKnowsWhoThisPhoneIs() async throws {
        let box = PretendBox()
        box.answer("/family/neighborhoods", listed(("hood", "Maple Street")))
        box.answer("/d/hood/groups/g/share-recipients", #"{"group_id":"g","devices":[],"metadata_parents":[],"full_parents":[]}"#)
        box.answer("/d/hood/content/recent", #"{"envelopes":[]}"#)
        box.answer("/d/hood/reactions", #"{"context":"g","reactions":[]}"#)
        box.answer("/d/hood/messages/recent", MessageList(messages: []).encoded())
        var early: AppModel?
        let (family, me) = try await box.phone(
            neighborhoods: [NeighborhoodMembership(
                hoodBaseURLString: hoodURL, neighborhoodName: "Maple Street", datasetName: "hood")]
        ) { early = $0.neighborhoodModel(hoodBaseURLString: self.hoodURL) }
        kept = family
        let hood = try XCTUnwrap(family.neighborhoodModel(hoodBaseURLString: hoodURL))
        XCTAssertTrue(hood === early, "the one the first screen drew")
        XCTAssertEqual(hood.myPubkeyHex, me)

        let board = try JSONDecoder().decode(NodeGroup.self, from: Data(
            #"{"group_id":"g","name":"Bulletin","creator":"\#(me)","created_at":1,"members":["\#(me)"]}"#.utf8))
        await hood.messages.loadGroupThread(group: board)
        XCTAssertEqual(hood.messages.groupThreadLoad(for: "g"), .loaded)
    }

    // MARK: The family's front door

    private func invite() -> FrontDoorInvite {
        FrontDoorInvite(
            invite_id: String(repeating: "d", count: 32), neighborhood_name: "Maple Street",
            neighborhood_founder_pubkey: other,
            neighborhood_id: String(repeating: "4", count: 64), invited_household_name: "Mine")
    }

    @MainActor
    func testDecliningAnInvite() async throws {
        let box = PretendBox()
        let (model, me) = try await box.phone()
        box.answer("/family/neighborhoods", listed())
        await model.frontDoor.declineFrontDoorInvite(invite())
        let sent = try body(box, "POST /frontdoor/inbox/decline")
        XCTAssertEqual(sent["invite_id"] as? String, invite().invite_id)
        XCTAssertEqual(sent["household_founder_pubkey"] as? String, me)
        XCTAssertEqual(model.frontDoor.foundingNotice, "Declined the invitation to “Maple Street”.")
        XCTAssertNil(model.frontDoor.foundingError)
        XCTAssertFalse(model.frontDoor.isFoundingBusy)

        box.reply(to: "POST /frontdoor/inbox/decline", 200, #"{"error":"too late"}"#)
        await model.frontDoor.declineFrontDoorInvite(invite())
        XCTAssertEqual(model.frontDoor.foundingError, "too late")
    }

    @MainActor
    func testTheInboxIsForWhoeverMayActForTheFamily() async throws {
        let box = PretendBox()
        let (family, hood, _) = try await inANeighborhood(box)
        box.answer("/frontdoor/inbox", #"{"incoming":[{"invite_id":"i1","neighborhood_name":"Oak","neighborhood_founder_pubkey":"\#(other)","neighborhood_id":"4444444444444444444444444444444444444444444444444444444444444444"}],"outgoing":[]}"#)
        box.answer("/household/config", #"{"household_name":"Mine"}"#)
        await family.refreshFamilyConfig()
        await family.frontDoor.loadFrontDoor()
        XCTAssertNil(family.frontDoor.frontDoorInbox)
        XCTAssertFalse(family.frontDoor.frontDoorInboxViewModel.showsInbox)
        XCTAssertFalse(box.asked.contains("/frontdoor/inbox"))
        // Each neighborhood is asked who may invite families to it.
        XCTAssertEqual(hood.neighborhoodMembers.map(\.household_name), ["Mine", "Others"])

        box.answer("/household/config", #"{"household_name":"Mine","capabilities":{"can_represent_family":true}}"#)
        await family.refreshFamilyConfig()
        await family.frontDoor.loadFrontDoor()
        XCTAssertTrue(family.frontDoor.frontDoorInboxViewModel.showsInbox)
        XCTAssertEqual(family.frontDoor.frontDoorInboxViewModel.incoming.map(\.neighborhood_name), ["Oak"])

        box.broken = ["/frontdoor/inbox"]
        await family.frontDoor.loadFrontDoorInbox()
        XCTAssertNil(family.frontDoor.frontDoorInbox)
        XCTAssertNotNil(family.frontDoor.frontDoorInboxError)
        XCTAssertNil(family.frontDoor.foundingError)
    }

    /// A family made before families had ids gets one from its
    /// founder's phone when it next connects; a phone that does not
    /// speak for the family leaves it alone.
    @MainActor
    func testTheFoundersPhoneGivesAFamilyWithNoIdItsId() async throws {
        let box = PretendBox()
        let (family, me) = try await box.phone()
        box.answer("/family/id", #"{"family_id":null}"#)
        box.answer("/household/config", #"{"household_name":"Mine"}"#)
        await family.refreshAll()
        XCTAssertFalse(box.sent.contains { $0.what == "POST /family/id" })

        box.answer("/household/config", #"{"household_name":"Mine","capabilities":{"can_represent_family":true}}"#)
        box.reply(to: "POST /family/id", 200, #"{"family_id":"\#(String(repeating: "55", count: 32))"}"#)
        await family.refreshAll()
        let sent = try body(box, "POST /family/id")
        let id = try TinyWebHex.decode(try XCTUnwrap(sent["family_id"] as? String))
        XCTAssertEqual(id.count, 32)
        let createdAt = try XCTUnwrap(sent["created_at"] as? NSNumber).uint64Value
        let signature = try TinyWebHex.decode(try XCTUnwrap(sent["signature"] as? String))
        let pubkey = try TinyWebHex.decode(me)
        XCTAssertTrue(SodiumKit.verifyDetached(
            signature: signature,
            message: try Digests.familyIdDigest(householdFounderPubkey: pubkey, familyId: id, createdAt: createdAt),
            publicKey: pubkey))
    }

    // MARK: Events in a neighborhood

    private func neighborhoodEvent(by creator: String) -> NodeEvent {
        let now = Int64(Date().timeIntervalSince1970)
        return NodeEvent(
            event_id: String(repeating: "cd", count: 16), title: "Block party", notes: "", location: "",
            start_unix: now + 3600, end_unix: now + 7200, timezone: "America/Denver", all_day: false,
            rrule: "", recurring: false, created_by: creator, created_at: 100, updated_at: 100,
            deleted: false)
    }

    @MainActor
    func testANeighborhoodEventGoesToTheNeighborhood() async throws {
        let box = PretendBox()
        let (family, hood, me) = try await inANeighborhood(box)
        let model = try XCTUnwrap(family.neighborhoodModel(hoodBaseURLString: hoodURL))
        XCTAssertTrue(model.hood === hood)
        let fields = Messaging.EventFields(title: "Block party", startUnix: 1_800_000_000, endUnix: 1_800_003_600)
        try box.answer("/d/hood/events", "events", [neighborhoodEvent(by: me)])
        var closed = 0
        await model.calendar.createEvent(fields: fields, saved: { closed += 1 })
        XCTAssertEqual(box.sent.map(\.what).filter { $0.contains("/events") }, ["POST /d/hood/events"])
        XCTAssertEqual(closed, 1)
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.calendar.events.map(\.title), ["Block party"])
        XCTAssertTrue(family.calendar.events.isEmpty)
    }

    /// The box took the event but could not list events a moment
    /// later: the form closes, so nobody sends the event twice. A box
    /// that says no keeps the form open and says why.
    @MainActor
    func testOnlyARefusedEventKeepsTheFormOpen() async throws {
        let box = PretendBox()
        let (family, _, _) = try await inANeighborhood(box)
        let model = try XCTUnwrap(family.neighborhoodModel(hoodBaseURLString: hoodURL))
        let fields = Messaging.EventFields(title: "Block party", startUnix: 1_800_000_000, endUnix: 1_800_003_600)
        var closed = 0
        // Nothing answers GET /d/hood/events.
        await model.calendar.createEvent(fields: fields, saved: { closed += 1 })
        XCTAssertEqual(closed, 1)
        XCTAssertNotNil(model.errorMessage)

        model.dismissError()
        box.reply(
            to: "POST /d/hood/events", 503,
            #"{"error":"A family's box in this neighborhood cannot be reached. Try again soon."}"#)
        await model.calendar.createEvent(fields: fields, saved: { closed += 1 })
        XCTAssertEqual(closed, 1)
        XCTAssertNotNil(model.errorMessage)
    }

    // MARK: Dots

    @MainActor
    func testANeighborhoodEventWaitsForAnAnswer() async throws {
        let box = PretendBox()
        let (family, _, me) = try await inANeighborhood(box)
        let model = try XCTUnwrap(family.neighborhoodModel(hoodBaseURLString: hoodURL))
        try box.answer("/d/hood/events", "events", [neighborhoodEvent(by: other)])
        await family.loadDoorAndNeighborhoodActions()
        XCTAssertFalse(model.needsAction(in: .kitchen), "who answered is not known yet")
        XCTAssertNil(model.errorMessage)

        box.answer("/d/hood/events/rsvps", #"{"rsvps":[]}"#)
        await family.loadDoorAndNeighborhoodActions()
        XCTAssertTrue(model.needsAction(in: .kitchen))
        XCTAssertFalse(family.needsAction(in: .kitchen))
        XCTAssertEqual(family.badge(in: .more), 1, "the way to the neighborhood")
        XCTAssertFalse(model.needsAction(in: .kitchen, now: Date().addingTimeInterval(8000)), "over")

        try box.answer("/d/hood/events/rsvps", "rsvps", [NodeEventRsvp(
            event: String(repeating: "cd", count: 16), status: "no", member_pubkey: me,
            device_pubkey: "dd", updated_at: 5)])
        await family.loadDoorAndNeighborhoodActions()
        XCTAssertFalse(model.needsAction(in: .kitchen))

        // Your own event does not ask you.
        box.answer("/d/hood/events/rsvps", #"{"rsvps":[]}"#)
        try box.answer("/d/hood/events", "events", [neighborhoodEvent(by: me)])
        await family.loadDoorAndNeighborhoodActions()
        XCTAssertFalse(model.needsAction(in: .kitchen))
    }

    @MainActor
    func testTheFrontDoorWaitsForAnInviteToBeAnswered() async throws {
        let box = PretendBox()
        let (family, _) = try await box.phone()
        func inbox(_ incoming: String, _ outgoing: String) -> String {
            func rows(_ status: String) -> String {
                status.isEmpty ? "" : #"{"invite_id":"i1","neighborhood_name":"Oak","neighborhood_founder_pubkey":"\#(other)","neighborhood_id":"\#(String(repeating: "4", count: 64))","status":"\#(status)"}"#
            }
            return "{\"incoming\":[\(rows(incoming))],\"outgoing\":[\(rows(outgoing))]}"
        }
        box.answer("/frontdoor/inbox", inbox("delivered", ""))
        await family.loadDoorAndNeighborhoodActions()
        XCTAssertFalse(family.needsAction(in: .frontDoor), "not for someone who cannot answer")

        box.answer("/household/config", #"{"household_name":"Mine","capabilities":{"can_represent_family":true}}"#)
        await family.refreshFamilyConfig()
        await family.loadDoorAndNeighborhoodActions()
        XCTAssertTrue(family.needsAction(in: .frontDoor))

        let waiting = FrontDoorInboxActionResponse.awaitingFounder
        box.answer("/frontdoor/inbox", inbox(waiting, "delivered"))
        await family.loadDoorAndNeighborhoodActions()
        XCTAssertFalse(family.needsAction(in: .frontDoor), "the other side's turn")

        box.answer("/frontdoor/inbox", inbox("", waiting))
        await family.loadDoorAndNeighborhoodActions()
        XCTAssertTrue(family.needsAction(in: .frontDoor))

        // A failed read keeps the dot and shows no error.
        box.broken = ["/frontdoor/inbox"]
        await family.loadDoorAndNeighborhoodActions()
        XCTAssertTrue(family.needsAction(in: .frontDoor))
        XCTAssertNil(family.errorMessage)
        XCTAssertNil(family.frontDoor.frontDoorInboxError)
    }

    // MARK: One neighborhood

    @MainActor
    func testTakingAFamilyOut() async throws {
        let box = PretendBox()
        let (_, hood, me) = try await inANeighborhood(box)
        await hood.loadNeighborhoodMembers()
        let others = try XCTUnwrap(hood.neighborhoodMembers.last)
        await hood.removeNeighborhoodFamily(others)
        var sent = try body(box, "POST /d/hood/neighborhood/remove")
        XCTAssertEqual(sent["neighborhood_founder_pubkey"] as? String, me)
        XCTAssertEqual(sent["household_founder_pubkey"] as? String, other)
        XCTAssertNil(sent["peer_node_pubkey"])
        XCTAssertTrue(try XCTUnwrap(hood.neighborhoodMembersNotice).hasPrefix("Removed Others."))

        // Their box's address is known from the invite this family sent.
        box.answer("/frontdoor/inbox", #"{"incoming":[],"outgoing":[{"invite_id":"i1","neighborhood_name":"Maple Street","neighborhood_founder_pubkey":"\#(me)","neighborhood_id":"4444444444444444444444444444444444444444444444444444444444444444","invited_household_founder_pubkey":"\#(other)","target_box_url":"https://theirs.test/api"}]}"#)
        box.answer("/node/info", #"{"node_pubkey":"feed"}"#)
        await hood.removeNeighborhoodFamily(others)
        sent = try body(box, "POST /d/hood/neighborhood/remove")
        XCTAssertEqual(sent["peer_node_pubkey"] as? String, "feed")
        XCTAssertNil(hood.neighborhoodMembersNotice)

        box.reply(to: "POST /d/hood/neighborhood/remove", 200, #"{"error":"not yours"}"#)
        await hood.removeNeighborhoodFamily(others)
        XCTAssertEqual(hood.neighborhoodMembersError, "not yours")
    }

    @MainActor
    func testWithdrawingNamesTheNeighborhoodsFounder() async throws {
        let box = PretendBox()
        let (family, hood, me) = try await inANeighborhood(box)
        await hood.withdrawFromNeighborhood()
        XCTAssertEqual(
            hood.neighborhoodMembersError,
            "The neighborhood's details are still loading. Try again in a moment.")
        XCTAssertTrue(box.sent.isEmpty)

        await hood.loadNeighborhoodMembers()
        XCTAssertTrue(hood.canWithdrawFromNeighborhood)
        await hood.withdrawFromNeighborhood()
        let sent = try body(box, "POST /d/hood/neighborhood/withdraw")
        XCTAssertEqual(sent["neighborhood_founder_pubkey"] as? String, other)
        XCTAssertEqual(sent["household_founder_pubkey"] as? String, me)
        XCTAssertEqual(
            sent["signature"] as? String,
            try NeighborhoodFoundingCrypto.withdrawSignature(
                neighborhoodFounderHex: other,
                neighborhoodIdHex: String(repeating: "4", count: 64),
                householdFounderHex: me,
                removedAt: UInt64(try XCTUnwrap(sent["removed_at"] as? Int)),
                signer: try family.currentEnrollmentManager().identity()),
            "signed for this neighborhood")
        XCTAssertEqual(hood.foundingNotice, "Your family withdrew from the neighborhood.")
        XCTAssertNil(family.frontDoor.foundingNotice)
        XCTAssertNil(hood.neighborhoodMembersError)
    }

    /// The neighborhood home shows the member families but
    /// exposes no management; the Front Door exposes exactly the
    /// gated management actions, through the same model state.
    @MainActor
    func testHomeShowsMembersWithoutManagementFrontDoorHasIt() async throws {
        let box = PretendBox()
        let (_, hood, me) = try await inANeighborhood(box)
        box.answer(
            "/d/hood/neighborhood/members",
            "{\"capabilities\":{\"can_approve_families\":true},\"members\":[\(row(me, "Mine", #"{"can_remove":true,"can_withdraw":true}"#)),\(row(other, "Others", #"{"can_remove":true}"#))]}")
        box.answer("/d/hood/neighborhood/visits", #"{"visits":[]}"#)
        await hood.loadNeighborhoodMembers()

        let home = hood.membersViewState(for: .neighborhoodHome)
        XCTAssertEqual(home.members.map(\.household_name), ["Mine", "Others"])
        XCTAssertFalse(home.showsManagement)
        XCTAssertTrue(home.removableMembers.isEmpty)
        XCTAssertFalse(home.canInvite)
        XCTAssertFalse(home.canWithdraw)
        for row in home.members { XCTAssertFalse(home.canRemove(row)) }

        let door = hood.membersViewState(for: .frontDoor)
        XCTAssertEqual(door.members.map(\.household_name), ["Mine", "Others"])
        XCTAssertTrue(door.showsManagement)
        XCTAssertEqual(door.removableMembers.map(\.household_name), ["Others"],
                       "remove is for other families, never your own")
        XCTAssertTrue(door.canRemove(try XCTUnwrap(door.members.last)))
        XCTAssertFalse(door.canRemove(try XCTUnwrap(door.members.first)))
        XCTAssertTrue(door.canInvite)
        XCTAssertTrue(door.canWithdraw)
    }

    @MainActor
    func testAnsweringAKnock() async throws {
        let box = PretendBox()
        let (_, hood, _) = try await inANeighborhood(box)
        await hood.loadNeighborhoodMembers()
        let knock = try XCTUnwrap(hood.hostPendingVisits.first)
        box.reply(to: "POST /d/hood/neighborhood/visit/admit", 200, visit)
        box.reply(to: "POST /d/hood/neighborhood/visit/deny", 200, visit)
        box.answer("/d/hood/neighborhood/visits", #"{"visits":[]}"#)
        await hood.admitHostVisit(knock)
        XCTAssertEqual(try body(box, "POST /d/hood/neighborhood/visit/admit")["visit_id"] as? String, "v1")
        XCTAssertEqual(hood.streetVisitNotice, "Guest admitted for the day.")
        XCTAssertTrue(hood.hostPendingVisits.isEmpty)
        XCTAssertFalse(hood.streetVisitBusy)

        await hood.denyHostVisit(knock)
        XCTAssertEqual(try body(box, "POST /d/hood/neighborhood/visit/deny")["visit_id"] as? String, "v1")
        XCTAssertEqual(hood.streetVisitNotice, "Knock declined.")

        box.broken = ["/d/hood/neighborhood/visit/deny"]
        await hood.denyHostVisit(knock)
        XCTAssertNotNil(hood.streetVisitNotice)
        XCTAssertNotEqual(hood.streetVisitNotice, "Knock declined.")
    }

    // MARK: The family's box says which neighborhoods it is in

    private func listed(_ rows: (String, String)...) -> String {
        let all = rows.map { #"{"dataset":"\#($0.0)","name":"\#($0.1)","status":"active"}"# }
        return "{\"neighborhoods\":[\(all.joined(separator: ","))]}"
    }

    /// Two people in one family, on two phones: this one founded nothing.
    @MainActor
    func testEveryPhoneInTheFamilyShowsTheNeighborhoodsTheBoxLists() async throws {
        let box = PretendBox()
        let (family, _) = try await box.phone()
        family.refreshStepSleep = { _ in }
        XCTAssertTrue(family.activeFamilyNeighborhoodMemberships.isEmpty)

        box.answer("/family/neighborhoods", listed(("hood", "Maple Street")))
        await family.refreshAll()
        XCTAssertEqual(family.activeFamilyNeighborhoodMemberships, [NeighborhoodMembership(
            hoodBaseURLString: hoodURL, neighborhoodName: "Maple Street", datasetName: "hood")])
        let maple = try XCTUnwrap(family.neighborhoodModel(hoodBaseURLString: hoodURL))

        // Another is joined: the first keeps its own model.
        box.answer("/family/neighborhoods", listed(("elm", "Elm Road"), ("hood", "Maple Street")))
        await family.refreshAll()
        XCTAssertEqual(family.activeFamilyNeighborhoodMemberships.map(\.displayLabel), ["Elm Road", "Maple Street"])
        XCTAssertTrue(family.neighborhoodModel(hoodBaseURLString: hoodURL) === maple)

        // The family left one; coming back to the app is enough to see it.
        box.answer("/family/neighborhoods", listed(("elm", "Elm Road")))
        family.refreshPermissions()
        for _ in 0..<200 where family.activeFamilyNeighborhoodMemberships.count > 1 {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(family.activeFamilyNeighborhoodMemberships.map(\.displayLabel), ["Elm Road"])
        XCTAssertNil(family.neighborhoodModel(hoodBaseURLString: hoodURL))
    }

    @MainActor
    func testABoxThatCannotListNeighborhoodsTakesNoneAway() async throws {
        let box = PretendBox()
        let (family, _, _) = try await inANeighborhood(box)
        family.refreshStepSleep = { _ in }
        let saved = family.activeFamilyNeighborhoodMemberships
        for bad in ["{}", #"{"neighborhoods":[{"name":"No address"}]}"#, #"{"neighborhoods":[{"dataset":"","name":"Elm"}]}"#] {
            box.answer("/family/neighborhoods", bad)
            await family.refreshAll()
            XCTAssertEqual(family.activeFamilyNeighborhoodMemberships, saved, bad)
            XCTAssertNotNil(family.loaderErrors["Neighborhoods"], bad)
        }
        box.broken = ["/family/neighborhoods"]
        await family.refreshAll()
        XCTAssertEqual(family.activeFamilyNeighborhoodMemberships, saved)
        XCTAssertNotNil(family.loaderErrors["Neighborhoods"])
    }

    /// Asked while there was none, answered after Maple Street was founded
    /// and listed.
    @MainActor
    func testAListFromBeforeANeighborhoodWasFoundedDoesNotRemoveIt() async throws {
        let box = PretendBox()
        let (family, _) = try await box.phone()
        box.answer("/family/neighborhoods", listed())
        let hold = box.hold("/family/neighborhoods")
        async let early: Void = family.frontDoor.loadNeighborhoods()
        await hold.reached()

        box.answer("/family/neighborhoods", listed(("hood", "Maple Street")))
        try await family.frontDoor.loadNeighborhoods()
        hold.letGo()
        try await early
        XCTAssertEqual(family.activeFamilyNeighborhoodMemberships.map(\.displayLabel), ["Maple Street"])

        box.answer("/family/neighborhoods", listed())
        try await family.frontDoor.loadNeighborhoods()
        XCTAssertTrue(family.activeFamilyNeighborhoodMemberships.isEmpty)
    }

    /// The neighborhood goes when the family's box stops listing it, and
    /// not before.
    @MainActor
    func testWithdrawingTakesTheNeighborhoodOffOnlyOnceTheBoxAgrees() async throws {
        let box = PretendBox()
        let (family, hood, me) = try await inANeighborhood(box)
        await hood.loadNeighborhoodMembers()
        box.reply(to: "POST /d/hood/neighborhood/withdraw", 500, #"{"error":"broken"}"#)
        await hood.withdrawFromNeighborhood()
        XCTAssertNotNil(hood.neighborhoodMembersError)
        XCTAssertTrue(family.hasNeighborhoodMembership)

        // Taken by the neighborhood, but the family's box cannot say so yet.
        box.reply(to: "POST /d/hood/neighborhood/withdraw", 200, #"{"status":"removed"}"#)
        box.broken = ["/family/neighborhoods"]
        await hood.withdrawFromNeighborhood()
        XCTAssertEqual(
            try body(box, "POST /d/hood/neighborhood/withdraw")["household_founder_pubkey"] as? String, me)
        XCTAssertNotNil(hood.neighborhoodMembersError)
        XCTAssertTrue(family.hasNeighborhoodMembership)

        box.broken = []
        box.answer("/family/neighborhoods", listed())
        await hood.withdrawFromNeighborhood()
        XCTAssertNil(hood.neighborhoodMembersError)
        XCTAssertFalse(family.hasNeighborhoodMembership)
        XCTAssertNil(family.neighborhoodModel(hoodBaseURLString: hoodURL))
        XCTAssertEqual(family.frontDoor.foundingNotice, "Your family withdrew from the neighborhood.")
    }

    @MainActor
    func testComingBackAsksTheNeighborhoodAgain() async throws {
        let box = PretendBox()
        let (family, hood, me) = try await inANeighborhood(box)
        await hood.loadNeighborhoodMembers()
        XCTAssertFalse(hood.neighborhoodCan.may(.approveFamilies))
        box.answer("/d/hood/neighborhood/members", "{\"capabilities\":{\"can_approve_families\":true},\"members\":[\(row(me, "Mine"))]}")
        box.answer("/d/hood/neighborhood/visits", #"{"visits":[]}"#)
        family.refreshPermissions()
        for _ in 0..<200 where !hood.hostPendingVisits.isEmpty {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(hood.neighborhoodCan.may(.approveFamilies))
        XCTAssertEqual(hood.neighborhoodMembers.map(\.household_name), ["Mine"])
        XCTAssertTrue(hood.hostPendingVisits.isEmpty)
    }
}

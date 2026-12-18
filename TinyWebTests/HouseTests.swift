import XCTest
@testable import TinyWeb

/// House v1: badge counting (per-family last-entered bookkeeping,
/// first-run initialization, clearing on entry) and the house
/// view-model mapping (members to bedroom doors, bulletin
/// selection). Pure logic only — no node, no Keychain.
final class HouseTests: XCTestCase {

    // MARK: Fixtures

    private func makeStore() -> (store: HouseBadgeStore, defaults: UserDefaults, suite: String) {
        let suite = "house-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return (HouseBadgeStore(defaults: defaults), defaults, suite)
    }

    private func user(_ pubkey: String, _ name: String) -> NodeUser {
        NodeUser(pubkey: pubkey, username: name)
    }

    private func group(_ id: String, _ name: String, _ members: [String]) -> NodeGroup {
        NodeGroup(group_id: id, name: name, creator: members.first ?? "", created_at: 0, members: members)
    }

    private func boxBulletin(_ id: String, _ members: [String]) -> NodeGroup {
        NodeGroup(
            group_id: id, name: "Living Room", creator: members.first ?? "", created_at: 0,
            members: members, bulletin: true)
    }

    private func event(created: UInt64, updated: UInt64) -> NodeEvent {
        NodeEvent(
            event_id: "e1", title: "Dinner", notes: "", location: "",
            start_unix: 0, end_unix: 0, timezone: "America/Denver",
            all_day: false, rrule: "", recurring: false,
            created_by: "aa", created_at: created, updated_at: updated,
            deleted: false
        )
    }

    private func message(
        timestamp: UInt64, sender: UInt8, groupId: UInt8?
    ) -> Message {
        Message(
            header: MessageHeader(
                timestamp: timestamp,
                senderPubkey: Data([sender]),
                recipientsPubkey: [],
                groupId: groupId.map { Data([$0]) }
            )
        )
    }

    // MARK: Badge counting

    func testBadgeCountsOnlyStrictlyNewerTimestamps() {
        let since = Date(timeIntervalSince1970: 1_000)
        XCTAssertEqual(HouseBadges.countNew(timestamps: [900, 1_000, 1_001, 1_500], since: since), 2)
        XCTAssertEqual(HouseBadges.countNew(timestamps: [], since: since), 0)
        XCTAssertEqual(HouseBadges.countNew(timestamps: [2_000], since: nil), 0)
    }

    func testFirstRunInitializationStampsNowAndPreventsAvalanche() {
        let (store, defaults, suite) = makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let rooms: [HouseRoomID] = [.livingRoom, .kitchen, .bedroom("aa")]
        let now = Date(timeIntervalSince1970: 5_000)

        XCTAssertNil(store.lastEntered(familyId: "fam-1", room: .kitchen))
        XCTAssertTrue(store.ensureInitialized(familyId: "fam-1", rooms: rooms, now: now))
        // Old history is not new: everything at or before the
        // first-run stamp counts as seen.
        let since = store.lastEntered(familyId: "fam-1", room: .kitchen)
        XCTAssertEqual(since, now)
        XCTAssertEqual(HouseBadges.countNew(timestamps: [100, 4_999, 5_000], since: since), 0)
        XCTAssertEqual(HouseBadges.countNew(timestamps: [5_001], since: since), 1)
        // A second initialization does not move the stamp.
        XCTAssertFalse(store.ensureInitialized(
            familyId: "fam-1", rooms: rooms, now: Date(timeIntervalSince1970: 9_000)))
        XCTAssertEqual(store.lastEntered(familyId: "fam-1", room: .kitchen), now)
    }

    func testLastEnteredOrInitializeStampsOnlyOnce() {
        let (store, defaults, suite) = makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = store.lastEnteredOrInitialize(
            familyId: "fam-1", room: .livingRoom, now: Date(timeIntervalSince1970: 100))
        let second = store.lastEnteredOrInitialize(
            familyId: "fam-1", room: .livingRoom, now: Date(timeIntervalSince1970: 200))
        XCTAssertEqual(first, Date(timeIntervalSince1970: 100))
        XCTAssertEqual(second, first)
    }

    func testEnteringARoomClearsItsBadge() {
        let (store, defaults, suite) = makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let room = HouseRoomID.bedroom("aa")
        store.markEntered(familyId: "fam-1", room: room, at: Date(timeIntervalSince1970: 1_000))
        let timestamps: [UInt64] = [900, 1_100, 1_200]
        XCTAssertEqual(
            HouseBadges.countNew(timestamps: timestamps, since: store.lastEntered(familyId: "fam-1", room: room)), 2)
        store.markEntered(familyId: "fam-1", room: room, at: Date(timeIntervalSince1970: 1_300))
        XCTAssertEqual(
            HouseBadges.countNew(timestamps: timestamps, since: store.lastEntered(familyId: "fam-1", room: room)), 0)
        XCTAssertEqual(
            HouseBadges.countNew(timestamps: [1_400], since: store.lastEntered(familyId: "fam-1", room: room)), 1)
    }

    func testBedroomBadgeStaysUntilConversationIsEntered() {
        // New entry point: the bedroom shows a Chat button carrying
        // the badge, so merely opening the room must not clear it;
        // only viewing the conversation (the full-screen chat,
        // which stamps the bedroom room) clears it.
        let (store, defaults, suite) = makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let room = HouseRoomID.bedroom("aa")
        store.ensureInitialized(
            familyId: "fam-1", rooms: [room], now: Date(timeIntervalSince1970: 1_000))
        let timestamps: [UInt64] = [1_100, 1_200]
        // In the room, before the chat is opened: badge still shows.
        XCTAssertEqual(
            HouseBadges.countNew(timestamps: timestamps, since: store.lastEntered(familyId: "fam-1", room: room)), 2)
        // Opening another room does not clear this bedroom's badge.
        store.markEntered(familyId: "fam-1", room: .livingRoom, at: Date(timeIntervalSince1970: 1_300))
        XCTAssertEqual(
            HouseBadges.countNew(timestamps: timestamps, since: store.lastEntered(familyId: "fam-1", room: room)), 2)
        // Viewing the conversation clears it, as entering the
        // room's chat did when it was embedded.
        store.markEntered(familyId: "fam-1", room: room, at: Date(timeIntervalSince1970: 1_300))
        XCTAssertEqual(
            HouseBadges.countNew(timestamps: timestamps, since: store.lastEntered(familyId: "fam-1", room: room)), 0)
    }

    func testBadgeBookkeepingIsPerFamilyAndPerRoom() {
        let (store, defaults, suite) = makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        store.markEntered(familyId: "fam-a", room: .kitchen, at: Date(timeIntervalSince1970: 1_000))
        // Another family and another room are untouched.
        XCTAssertNil(store.lastEntered(familyId: "fam-b", room: .kitchen))
        XCTAssertNil(store.lastEntered(familyId: "fam-a", room: .livingRoom))
        XCTAssertNil(store.lastEntered(familyId: "fam-a", room: .bedroom("aa")))
        XCTAssertEqual(
            store.lastEntered(familyId: "fam-a", room: .kitchen),
            Date(timeIntervalSince1970: 1_000))

        store.ensureInitialized(familyId: "fam-b", rooms: [.kitchen], now: Date(timeIntervalSince1970: 2_000))
        XCTAssertEqual(
            HouseBadges.countNew(timestamps: [1_500], since: store.lastEntered(familyId: "fam-a", room: .kitchen)), 1)
        XCTAssertEqual(
            HouseBadges.countNew(timestamps: [1_500], since: store.lastEntered(familyId: "fam-b", room: .kitchen)), 0)
    }

    func testKitchenBadgeUsesCreatedOrChangedTime() {
        let since = Date(timeIntervalSince1970: 1_000)
        let events = [
            event(created: 900, updated: 900),   // old, unchanged
            event(created: 900, updated: 1_100), // changed since entry
            event(created: 1_200, updated: 1_200), // created since entry
        ]
        XCTAssertEqual(HouseBadges.countNew(events: events, since: since), 2)
        XCTAssertEqual(HouseBadges.countNew(events: events, since: nil), 0)
    }

    func testDirectBadgeTimestampsCountOnlyIncomingFromThatPerson() {
        let messages = [
            message(timestamp: 10, sender: 0xAA, groupId: nil),
            message(timestamp: 20, sender: 0xBB, groupId: nil), // mine
            message(timestamp: 30, sender: 0xAA, groupId: 0x01), // group, not direct
            message(timestamp: 40, sender: 0xCC, groupId: nil), // someone else
        ]
        XCTAssertEqual(
            HouseBadges.directTimestamps(messages: messages, partnerPubkeyHex: "aa", myPubkeyHex: "bb"),
            [10])
    }

    func testGroupBadgeTimestampsCountOnlyIncomingInThatGroup() {
        let messages = [
            message(timestamp: 10, sender: 0xAA, groupId: 0x01),
            message(timestamp: 20, sender: 0xBB, groupId: 0x01), // mine
            message(timestamp: 30, sender: 0xAA, groupId: 0x02), // other group
            message(timestamp: 40, sender: 0xAA, groupId: nil), // direct
        ]
        XCTAssertEqual(
            HouseBadges.groupTimestamps(messages: messages, groupId: "01", myPubkeyHex: "bb"),
            [10])
    }

    // MARK: Presence (honest, activity only)

    func testPresenceLabelOnlyForRecentKnownActivity() {
        let now = Date(timeIntervalSince1970: 100_000)
        XCTAssertEqual(HousePresence.label(lastMessageTimestamp: 99_000, now: now), "Active recently")
        XCTAssertNil(HousePresence.label(lastMessageTimestamp: 1_000, now: now))
        XCTAssertNil(HousePresence.label(lastMessageTimestamp: 0, now: now))
        XCTAssertNil(HousePresence.label(lastMessageTimestamp: nil, now: now))
    }

    // MARK: House view-model mapping

    func testBedroomsExcludeViewerKeepNameOrderAndPresence() {
        let now = Date(timeIntervalSince1970: 100_000)
        let users = [user("cc", "Zoe"), user("aa", "Amy"), user("bb", "Ben")]
        let conversations = [
            ConversationSummary(partnerPubkey: Data([0xAA]), lastMessageTimestamp: 99_500),
            ConversationSummary(partnerPubkey: Data([0xCC]), lastMessageTimestamp: 1_000),
        ]
        // ConversationSummary keys partners by hex of the raw bytes.
        let doors = HouseViewModel.bedrooms(
            users: users, conversations: conversations, myPubkeyHex: "bb", now: now)
        XCTAssertEqual(doors.map(\.name), ["Amy", "Zoe"])
        XCTAssertEqual(doors.map(\.pubkeyHex), ["aa", "cc"])
        XCTAssertEqual(doors.map(\.isYou), [false, false])
        XCTAssertEqual(doors.first { $0.pubkeyHex == "aa" }?.presenceLabel, "Active recently")
    }

    func testBedroomsFromAnotherMemberStillIncludeEveryoneElse() {
        let users = [user("aa", "Amy"), user("bb", "Ben"), user("cc", "Zoe")]
        let doors = HouseViewModel.bedrooms(
            users: users, conversations: [], myPubkeyHex: "aa", now: Date(timeIntervalSince1970: 0))
        XCTAssertEqual(Set(doors.map(\.pubkeyHex)), ["bb", "cc"])
        XCTAssertFalse(doors.contains { $0.pubkeyHex == "aa" })
    }

    func testBedroomPresenceFollowsConversationSummary() {
        let now = Date(timeIntervalSince1970: 100_000)
        // Partner pubkey hex must match the user's pubkey string:
        // Data([0xAA]).twHex == "aa".
        let users = [user("aa", "Amy"), user("cc", "Zoe")]
        let conversations = [
            ConversationSummary(partnerPubkey: Data([0xAA]), lastMessageTimestamp: 99_500),
            ConversationSummary(partnerPubkey: Data([0xCC]), lastMessageTimestamp: 1_000),
        ]
        let doors = HouseViewModel.bedrooms(
            users: users, conversations: conversations, myPubkeyHex: nil, now: now)
        let amy = doors.first { $0.pubkeyHex == "aa" }
        let zoe = doors.first { $0.pubkeyHex == "cc" }
        XCTAssertEqual(amy?.presenceLabel, "Active recently")
        XCTAssertEqual(amy?.lastMessageTimestamp, 99_500)
        XCTAssertNil(zoe?.presenceLabel)
        XCTAssertEqual(zoe?.lastMessageTimestamp, 1_000)
    }

    func testBulletinIsTheGroupTheBoxMarks() {
        let partial = group("01", "Partial", ["aa", "bb"])
        let board = boxBulletin("02", ["aa", "bb", "cc"])
        XCTAssertEqual(HouseViewModel.bulletinGroup(groups: [partial, board])?.group_id, "02")
        XCTAssertEqual(
            HouseViewModel.otherGroups(groups: [partial, board], bulletin: board).map(\.group_id),
            ["01"])
    }

    /// A hand-made group that happens to hold everyone is never
    /// promoted: only the box names the bulletin.
    func testHandMadeGroupIsNeverTheBulletin() {
        let everyone = group("01", "Everyone", ["aa", "bb", "cc"])
        let first = group("02", "First", ["aa"])
        XCTAssertNil(HouseViewModel.bulletinGroup(groups: [everyone, first]))
        XCTAssertEqual(
            HouseViewModel.otherGroups(groups: [everyone, first], bulletin: nil).map(\.group_id),
            ["01", "02"])
    }

    func testBulletinWithNoGroups() {
        XCTAssertNil(HouseViewModel.bulletinGroup(groups: []))
    }

    func testBulletinFlagDecodesAndDefaultsOff() throws {
        let marked = try JSONDecoder().decode(NodeGroup.self, from: Data("""
            {"group_id":"02","name":"Living Room","creator":"aa","created_at":1,"members":["aa"],"bulletin":true}
            """.utf8))
        XCTAssertTrue(marked.isBulletin)
        let older = try JSONDecoder().decode(NodeGroup.self, from: Data("""
            {"group_id":"01","name":"Chat","creator":"aa","created_at":1,"members":["aa"]}
            """.utf8))
        XCTAssertFalse(older.isBulletin)
    }

    func testLayoutCombinesBedroomsBulletinAndOtherGroups() {
        let users = [user("aa", "Amy"), user("bb", "Ben")]
        let bulletin = boxBulletin("02", ["aa", "bb"])
        let other = group("01", "Other", ["aa"])
        let layout = HouseViewModel.layout(
            users: users, groups: [other, bulletin], conversations: [],
            myPubkeyHex: "aa", now: Date(timeIntervalSince1970: 0))
        XCTAssertEqual(layout.bedrooms.count, 1)
        XCTAssertEqual(layout.bedrooms.first?.pubkeyHex, "bb")
        XCTAssertEqual(layout.bedrooms.first?.name, "Ben")
        XCTAssertEqual(layout.bulletin?.group_id, "02")
        XCTAssertEqual(layout.otherGroups.map(\.group_id), ["01"])
    }
}

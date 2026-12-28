import Combine
import XCTest
@testable import TinyWeb

/// Dots and badges follow what happens while the app is open: a push,
/// a look every few seconds, and leaving a room all read it again; and
/// what was seen stays seen.
final class NewsTests: XCTestCase {
    private let kim = String(repeating: "aa", count: 32)
    private let lee = String(repeating: "cc", count: 32)
    private let cousins = String(repeating: "0a", count: 16)
    private let chess = String(repeating: "0b", count: 16)
    private var now: UInt64 { UInt64(Date().timeIntervalSince1970) }

    private func message(from sender: String, at timestamp: UInt64, group: String? = nil) throws -> Message {
        Message(
            header: MessageHeader(
                timestamp: timestamp, senderPubkey: try TinyWebHex.decode(sender),
                groupId: try group.map { try TinyWebHex.decode($0) }),
            sessionId: group == nil ? Data() : Data([1]))
    }

    private func has(_ box: PretendBox, _ messages: [Message]) {
        box.answer("/messages/recent", MessageList(messages: messages).encoded())
        box.answer("/messages/conversation", MessageList(messages: messages.filter { $0.header.groupId == nil }).encoded())
    }

    private func notices(_ box: PretendBox, _ ids: [Int]) {
        let rows = ids.map { #"{"id":\#($0),"title":"Home","text":"New message from Kim","created_at":1}"# }
        box.reply(to: "POST /push/notices", 200,
                  #"{"latest":\#(ids.max() ?? 0),"notices":[\#(rows.joined(separator: ","))]}"#)
    }

    private func looks(_ box: PretendBox) -> Int { box.sent.filter { $0.what == "POST /push/notices" }.count }

    /// An open app at home with Kim and two groups, nothing new.
    @MainActor
    private func atHome(_ box: PretendBox) async throws -> (phone: PhoneModel, model: AppModel) {
        box.answer("/users", #"{"users":[{"pubkey":"\#(kim)","username":"Kim"}]}"#)
        box.answer("/groups", #"""
        {"groups":[{"group_id":"\#(cousins)","name":"Cousins","creator":"\#(kim)","created_at":1,"members":["\#(kim)"]},
        {"group_id":"\#(chess)","name":"Chess","creator":"\#(kim)","created_at":1,"members":["\#(kim)"]}]}
        """#)
        box.answer("/content/recent", #"{"envelopes":[]}"#)
        box.answer("/reactions", #"{"context":"c","reactions":[]}"#)
        box.answer("/photo-posts", #"{"posts":[]}"#)
        box.answer("/events", #"{"events":[]}"#)
        has(box, [])
        notices(box, [])
        let model = try await box.phone().model
        await model.refreshAll()
        model.errorMessage = nil // this box answers only what the dots need
        let phone = PhoneModel(first: model)
        phone.noticeDefaults = try XCTUnwrap(UserDefaults(suiteName: "tw-news-\(UUID().uuidString)"))
        phone.voIPPushManager.isAppActive = true
        XCTAssertEqual(model.houseBadges.values.filter { $0 > 0 }, [])
        return (phone, model)
    }

    // MARK: When it is read again

    @MainActor
    func testAPushPutsTheBadgeOnTheRoomOfTheOpenFamily() async throws {
        let box = PretendBox()
        let (phone, model) = try await atHome(box)
        has(box, [try message(from: kim, at: now + 5), try message(from: kim, at: now + 6, group: cousins)])
        // The timer already took the notice: the push reads anyway.
        await phone.handleNotice()
        XCTAssertEqual(model.badge(for: .bedroom(kim)), 1)
        XCTAssertEqual(model.badge(for: .group(cousins)), 1)
        XCTAssertEqual(model.badge(for: .group(chess)), 0)
        XCTAssertEqual(model.badge(in: .chats), 2)
        XCTAssertNil(model.errorMessage)
    }

    @MainActor
    func testALookIsSmallUntilSomethingHappened() async throws {
        let box = PretendBox()
        let (phone, model) = try await atHome(box)
        has(box, [try message(from: kim, at: now + 5)])
        let (read, sent) = (box.asked.count, box.sent.count)
        await phone.newsWatch.look()
        XCTAssertEqual(Array(box.asked.dropFirst(read)), ["/photo-posts"], "photos have no notices")
        XCTAssertEqual(box.sent.count, sent + 1)
        XCTAssertEqual(model.badge(for: .bedroom(kim)), 0)
        try box.answer("/photo-posts", "posts", [
            NodePhotoPost(blob_id: "aa", poster_member_pubkey: kim, created_at: now)])
        notices(box, [1])
        await phone.newsWatch.look()
        XCTAssertEqual(model.badge(for: .bedroom(kim)), 1)
        XCTAssertEqual(model.badge(in: .photos), 1)
        for path in ["/games", "/chores"] {
            XCTAssertTrue(box.asked.dropFirst(read).contains(path), path)
        }
    }

    /// An older box has no notices: the badge still comes, once a minute.
    @MainActor
    func testABoxWithoutNoticesIsReadOnceAMinute() async throws {
        let box = PretendBox()
        let (phone, model) = try await atHome(box)
        box.reply(to: "POST /push/notices", 404, #"{"error":"Not Found"}"#)
        has(box, [try message(from: kim, at: now + 5)])
        for _ in 1..<NewsWatch.readAllEvery { await phone.newsWatch.look() }
        XCTAssertEqual(model.badge(for: .bedroom(kim)), 0)
        await phone.newsWatch.look()
        XCTAssertEqual(model.badge(for: .bedroom(kim)), 1)
        XCTAssertNil(model.errorMessage)
        XCTAssertNil(model.warningMessage)
    }

    @MainActor
    func testItLooksOnlyWhileTheAppIsOpenAndOneAtATime() async throws {
        let box = PretendBox()
        let (phone, _) = try await atHome(box)
        phone.newsWatch.pause = { try await Task.sleep(nanoseconds: 5_000_000) }
        let slow = box.hold("/push/notices")
        let before = looks(box)
        phone.newsWatch.start()
        phone.newsWatch.start()
        await slow.reached()
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(looks(box), before + 1, "the next look waits for this one")
        slow.letGo()
        let deadline = Date().addingTimeInterval(5)
        while looks(box) < before + 3, Date() < deadline { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertGreaterThanOrEqual(looks(box), before + 3)
        phone.setAppActive(false)
        try await Task.sleep(nanoseconds: 50_000_000)
        let stopped = box.sent.count
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(box.sent.count, stopped, "none in the background")
        await phone.newsWatch.look()
        XCTAssertEqual(box.sent.count, stopped)
    }

    /// News during a read is read right after, never beside it.
    @MainActor
    func testNewsDuringAReadIsReadAfterIt() async throws {
        let box = PretendBox()
        let (_, model) = try await atHome(box)
        let slow = box.hold("/messages/recent")
        let first = Task { await model.refreshNews() }
        await slow.reached()
        has(box, [try message(from: kim, at: now + 5)])
        let second = Task { await model.refreshNews() }
        try await Task.sleep(nanoseconds: 50_000_000)
        let reads = box.asked.filter { $0.hasPrefix("/messages/recent") }.count
        XCTAssertEqual(model.badge(for: .bedroom(kim)), 0)
        slow.letGo()
        await first.value
        await second.value
        XCTAssertEqual(box.asked.filter { $0.hasPrefix("/messages/recent") }.count, reads + 1)
        XCTAssertEqual(model.badge(for: .bedroom(kim)), 1)
    }

    /// The join froze once because a change reached the screen from
    /// another thread.
    @MainActor
    func testEveryChangeReachesTheScreenOnTheMainThread() async throws {
        let box = PretendBox()
        let (phone, model) = try await atHome(box)
        has(box, [try message(from: kim, at: now + 5)])
        notices(box, [1])
        let elsewhere = Elsewhere()
        let watching = model.objectWillChange.sink { if !Thread.isMainThread { elsewhere.note() } }
        phone.newsWatch.pause = { try await Task.sleep(nanoseconds: 1_000_000) }
        phone.newsWatch.start()
        let deadline = Date().addingTimeInterval(5)
        while model.badge(for: .bedroom(kim)) == 0, Date() < deadline { try await Task.sleep(nanoseconds: 5_000_000) }
        phone.newsWatch.stop()
        XCTAssertEqual(model.badge(for: .bedroom(kim)), 1)
        XCTAssertFalse(elsewhere.happened)
        watching.cancel()
    }

    private final class Elsewhere: @unchecked Sendable {
        private let lock = NSLock()
        private var _happened = false
        var happened: Bool { lock.lock(); defer { lock.unlock() }; return _happened }
        func note() { lock.lock(); defer { lock.unlock() }; _happened = true }
    }

    // MARK: What counts as new

    /// The sender's clock is a minute ahead of this phone's.
    @MainActor
    func testWhatWasReadInAChatIsNotNewAgain() async throws {
        let box = PretendBox()
        let (_, model) = try await atHome(box)
        let read = try message(from: kim, at: now + 60)
        has(box, [read])
        await model.refreshNews()
        XCTAssertEqual(model.badge(for: .bedroom(kim)), 1)
        await model.messages.loadDirectThread(partnerHex: kim)
        XCTAssertEqual(model.badge(for: .bedroom(kim)), 0)
        await model.refreshNews()
        XCTAssertEqual(model.badge(for: .bedroom(kim)), 0)
        has(box, [read, try message(from: kim, at: now + 61)])
        await model.refreshNews()
        XCTAssertEqual(model.badge(for: .bedroom(kim)), 1)
    }

    /// Reading one group says nothing about another, and a message
    /// written before the chat was closed but delivered later is new.
    @MainActor
    func testEachGroupKeepsItsOwnBadge() async throws {
        let box = PretendBox()
        let (_, model) = try await atHome(box)
        let first = try message(from: kim, at: now + 10, group: cousins)
        let other = try message(from: kim, at: now + 5, group: chess)
        has(box, [first, other])
        await model.refreshNews()
        XCTAssertEqual(model.badge(in: .chats), 2)
        let group = try XCTUnwrap(model.messages.groups.first { $0.group_id == cousins })
        await model.messages.loadGroupThread(group: group)
        XCTAssertEqual(model.badge(for: .group(cousins)), 0)
        XCTAssertEqual(model.badge(for: .group(chess)), 1)
        XCTAssertEqual(model.badge(in: .chats), 1)
        has(box, [first, other, try message(from: kim, at: now + 11, group: cousins)])
        await model.refreshNews()
        XCTAssertEqual(model.badge(for: .group(cousins)), 1)
    }

    @MainActor
    func testNothingIsReadByALockedPhone() async throws {
        let box = PretendBox()
        let (phone, model) = try await atHome(box)
        has(box, [try message(from: kim, at: now + 5)])
        await model.refreshNews()
        phone.voIPPushManager.isAppActive = false
        await model.messages.loadDirectThread(partnerHex: kim)
        XCTAssertEqual(model.badge(for: .bedroom(kim)), 1)
        phone.voIPPushManager.isAppActive = true
        await model.messages.loadDirectThread(partnerHex: kim)
        XCTAssertEqual(model.badge(for: .bedroom(kim)), 0)
    }

    /// Someone who joined and wrote before this phone had heard of them.
    @MainActor
    func testAFirstMessageFromSomeoneNewIsNew() async throws {
        let box = PretendBox()
        let (_, model) = try await atHome(box)
        box.answer("/users", #"""
        {"users":[{"pubkey":"\#(kim)","username":"Kim"},{"pubkey":"\#(lee)","username":"Lee"}]}
        """#)
        has(box, [try message(from: lee, at: now + 1)])
        try await Task.sleep(nanoseconds: 2_100_000_000) // this phone's clock passes the message
        await model.refreshNews()
        XCTAssertEqual(model.badge(for: .bedroom(lee)), 1)
        let asked = box.asked.filter { $0 == "/users" }.count
        await model.refreshNews()
        XCTAssertEqual(box.asked.filter { $0 == "/users" }.count, asked)
    }

    @MainActor
    func testAPhotoShowsOnItsTabUntilThePhotosAreSeen() async throws {
        let box = PretendBox()
        let (_, model) = try await atHome(box)
        try box.answer("/photo-posts", "posts", [
            NodePhotoPost(blob_id: "aa", poster_member_pubkey: kim, created_at: now)])
        await model.refreshNews()
        XCTAssertEqual(model.badge(in: .photos), 1)
        model.photoWall.markPhotoWallSeen()
        await model.refreshNews()
        XCTAssertEqual(model.badge(in: .photos), 0)
    }

    @MainActor
    func testAnEventIsNewUntilTheCalendarShowsItAndNeverForWhoMadeIt() async throws {
        let box = PretendBox()
        let (_, model) = try await atHome(box)
        func event(_ id: String, by member: String) -> NodeEvent {
            NodeEvent(
                event_id: id, title: "Dinner", notes: "", location: "", start_unix: Int64(now) + 3_600,
                end_unix: Int64(now) + 7_200, timezone: "UTC", all_day: false, rrule: "", recurring: false,
                created_by: member, created_at: now + 60, updated_at: now + 60, deleted: false)
        }
        try box.answer("/events", "events", [event("01", by: kim), event("02", by: try XCTUnwrap(model.myPubkeyHex))])
        await model.refreshNews()
        XCTAssertEqual(model.badge(for: .kitchen), 1)
        model.sawCalendar()
        await model.refreshNews()
        XCTAssertEqual(model.badge(for: .kitchen), 0)
    }

    // MARK: Where a notification leads

    @MainActor
    func testATappedNotificationOpensTheOnlyChatWithNews() async throws {
        let box = PretendBox()
        let (phone, model) = try await atHome(box)
        phone.isReady = true
        model.go(to: [.settings], in: .more)
        has(box, [try message(from: kim, at: now + 5)])
        await phone.openNotice(familyId: model.familyId)
        XCTAssertEqual(model.shownTab, .chats)
        XCTAssertEqual(model.path(in: .chats), [.chat(kim)])
        XCTAssertEqual(model.path(in: .more), [.settings], "the other tab keeps its place")
    }

    @MainActor
    func testWithNewsInMoreThanOneChatItShowsTheList() async throws {
        let box = PretendBox()
        let (phone, model) = try await atHome(box)
        phone.isReady = true
        model.go(to: [.chat(kim)], in: .chats)
        has(box, [try message(from: kim, at: now + 5), try message(from: kim, at: now + 6, group: chess)])
        await phone.openNotice(familyId: nil)
        XCTAssertEqual(model.shownTab, .chats)
        XCTAssertEqual(model.path(in: .chats), [])
    }

    @MainActor
    func testANotificationWithNothingNewLeavesThePersonWhereTheyAre() async throws {
        let box = PretendBox()
        let (phone, model) = try await atHome(box)
        phone.isReady = true
        model.go(to: [.settings], in: .more)
        await phone.openNotice(familyId: model.familyId)
        XCTAssertEqual(model.shownTab, .more)
        try box.answer("/photo-posts", "posts", [
            NodePhotoPost(blob_id: "aa", poster_member_pubkey: kim, created_at: now)])
        await phone.openNotice(familyId: model.familyId)
        XCTAssertEqual(model.shownTab, .photos)
    }

    /// Reading the news takes a moment, and they may have gone on.
    @MainActor
    func testWhoeverWentSomewhereMeanwhileStaysThere() async throws {
        let box = PretendBox()
        let (phone, model) = try await atHome(box)
        phone.isReady = true
        has(box, [try message(from: kim, at: now + 5)])
        let slow = box.hold("/messages/recent")
        let tap = Task { await phone.openNotice(familyId: nil) }
        await slow.reached()
        model.show(.calendar)
        slow.letGo()
        await tap.value
        XCTAssertEqual(model.shownTab, .calendar)
        XCTAssertEqual(model.path(in: .chats), [])
    }

    /// The tap started the app: nothing has been read yet.
    @MainActor
    func testATapThatStartedTheAppWaitsUntilItIsReady() async throws {
        let box = PretendBox()
        let (phone, model) = try await atHome(box)
        has(box, [try message(from: kim, at: now + 5)])
        await phone.openNotice(familyId: nil)
        XCTAssertEqual(model.path(in: .chats), [])
        await phone.launch()
        XCTAssertEqual(model.path(in: .chats), [.chat(kim)])
    }
}

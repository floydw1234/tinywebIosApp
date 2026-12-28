import Foundation
import XCTest
@testable import TinyWeb

/// Chores, events and the intercom on this phone: what they send to
/// the box and show, whichever class holds the code.
final class HouseFeaturesModelTests: XCTestCase {
    override func setUp() { super.setUp(); SodiumKit.initialize() }

    private final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var _chores: [NodeChore] = []
        private var _events: [NodeEvent] = []
        private var _rsvps: [NodeEventRsvp] = []
        private var _broken: Set<String> = []
        private var _sent: [(what: String, body: Data)] = []

        private func locked<T>(_ work: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return work() }
        var chores: [NodeChore] { get { locked { _chores } } set { locked { _chores = newValue } } }
        var events: [NodeEvent] { get { locked { _events } } set { locked { _events = newValue } } }
        var rsvps: [NodeEventRsvp] { get { locked { _rsvps } } set { locked { _rsvps = newValue } } }
        /// Paths that answer 500.
        var broken: Set<String> { get { locked { _broken } } set { locked { _broken = newValue } } }
        var sent: [(what: String, body: Data)] { locked { _sent } }

        func handle(_ request: URLRequest) -> (Int, Data) {
            let path = String((request.url?.path ?? "").dropFirst("/api".count))
            let method = request.httpMethod ?? "GET"
            return locked {
                if _broken.contains(path) { return (500, Data(#"{"error":"broken"}"#.utf8)) }
                if method != "GET" {
                    _sent.append(("\(method) \(path)", request.httpBody ?? Data()))
                    return (200, Data(#"{"ok":true}"#.utf8))
                }
                switch path {
                case "/chores":
                    struct Reply: Encodable { let chores: [NodeChore] }
                    return (200, try! JSONEncoder().encode(Reply(chores: _chores)))
                case "/events":
                    struct Reply: Encodable { let events: [NodeEvent] }
                    return (200, try! JSONEncoder().encode(Reply(events: _events)))
                case "/events/rsvps":
                    struct Reply: Encodable { let rsvps: [NodeEventRsvp] }
                    return (200, try! JSONEncoder().encode(Reply(rsvps: _rsvps)))
                case "/announcements": return (200, Data(#"{"announcements":[],"count":0}"#.utf8))
                case "/content/recent": return (200, Data(#"{"envelopes":[]}"#.utf8))
                default: return (404, Data(#"{"error":"unexpected"}"#.utf8))
                }
            }
        }
    }

    private let kid = String(repeating: "bb", count: 32)
    private let eventId = String(repeating: "cd", count: 16)

    @MainActor
    private func makeModel(_ box: Box) async throws -> (model: AppModel, me: String) {
        let member = try SodiumKit.generateSignKeyPair()
        let device = try SodiumKit.generateSignKeyPair()
        let me = member.publicKey.twHex
        let client = TinyWebClient(
            configuration: TinyWebClientConfiguration(
                baseURL: URL(string: "https://home.test/api")!, apiKey: "k"),
            transport: { request in
                let reply = box.handle(request)
                return (reply.1, HTTPURLResponse(
                    url: request.url!, statusCode: reply.0, httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"])!)
            },
            now: { Date(timeIntervalSince1970: 1_700_000_000) })
        let families = FamilyStore.inMemory(legacyStore: nil)
        let record = FamilyRecord(
            nodeURLString: "https://home.test/api",
            meta: EnrollmentMeta(
                displayName: "Me", deviceLabel: "Phone", memberPubkey: me,
                devicePubkey: device.publicKey.twHex, phase: .enrolled),
            memberSeed: member.seed, deviceSeed: device.seed, kind: .home)
        _ = try families.addFamily(record)
        let manager = EnrollmentManager(
            store: families.store(for: record.id), client: client, now: { 1_700_000_000 })
        let model = AppModel(
            enrollmentManager: manager,
            groupSessions: GroupSessionManager(
                identityProvider: { try manager.identity() },
                stateFileURL: FileManager.default.temporaryDirectory
                    .appendingPathComponent("tw-house-\(UUID().uuidString).json")),
            configuration: client.configuration, familyStore: families)
        await model.bootstrap()
        XCTAssertNotNil(model.signedClient)
        model.errorMessage = nil
        return (model, me)
    }

    private func chore(_ state: String) -> NodeChore {
        NodeChore(
            chore_id: String(repeating: "ab", count: 16), title: "Dishes", kid_pubkey: kid,
            repeatValue: "daily", state: state)
    }

    private func event(by creator: String) -> NodeEvent {
        NodeEvent(
            event_id: eventId, title: "Dinner", notes: "", location: "", start_unix: 1_800_000_000,
            end_unix: 1_800_003_600, timezone: "America/Denver", all_day: false, rrule: "",
            recurring: false, created_by: creator, created_at: 100, updated_at: 100, deleted: false)
    }

    @MainActor
    func testAChoreWithSomethingMissingIsNotSent() async throws {
        let box = Box()
        let (model, _) = try await makeModel(box)
        await model.choreChart.createChore(title: "  ", kidPubkeyHex: kid, repeatKind: .none)
        XCTAssertEqual(model.choreChart.choreNotice, "Give the chore a name first.")
        await model.choreChart.createChore(title: "Dishes", kidPubkeyHex: "", repeatKind: .none)
        XCTAssertEqual(model.choreChart.choreNotice, "Choose who the chore is for.")
        XCTAssertTrue(box.sent.filter { $0.what == "POST /content/submit" }.isEmpty)
    }

    @MainActor
    func testAddingAChoreSendsItAndReadsTheChartAgain() async throws {
        let box = Box()
        let (model, _) = try await makeModel(box)
        box.chores = [chore("open")]
        await model.choreChart.createChore(title: " Dishes ", kidPubkeyHex: kid, repeatKind: .daily)
        let body = try XCTUnwrap(box.sent.last { $0.what == "POST /content/submit" }?.body)
        let definition = try Chores.definitionPayload(inEnvelopeBytes: body)
        XCTAssertEqual(definition.title, "Dishes")
        XCTAssertNil(model.choreChart.choreNotice)
        XCTAssertEqual(model.choreChart.chores.map(\.title), ["Dishes"])
    }

    @MainActor
    func testEachChoreActionSendsItsOwnUpdate() async throws {
        let box = Box()
        let (model, _) = try await makeModel(box)
        await model.choreChart.markChoreDone(chore("open"))
        await model.choreChart.confirmChore(chore("awaiting_confirmation"))
        await model.choreChart.reopenChore(chore("done"))
        await model.choreChart.deleteChore(chore("open"))
        let actions = try box.sent.filter { $0.what == "POST /content/submit" }
            .map { try Chores.updatePayload(inEnvelopeBytes: $0.body).action }
        XCTAssertEqual(actions, ["mark_done", "confirm", "reopen", "delete"])
    }

    @MainActor
    func testAFailedChartKeepsTheLastOne() async throws {
        let box = Box()
        let (model, _) = try await makeModel(box)
        box.chores = [chore("open")]
        await model.choreChart.loadChores()
        XCTAssertNil(model.choreChart.choresError)
        box.broken = ["/chores"]
        await model.choreChart.loadChores()
        XCTAssertNotNil(model.choreChart.choresError)
        XCTAssertEqual(model.choreChart.chores.count, 1)
    }

    @MainActor
    func testEventsAreSentAndReadAgain() async throws {
        let box = Box()
        let (model, me) = try await makeModel(box)
        let mine = event(by: me)
        box.events = [mine]
        let fields = Messaging.EventFields(
            title: "Dinner", startUnix: 1_800_000_000, endUnix: 1_800_003_600)
        await model.calendar.createEvent(fields: fields)
        XCTAssertEqual(model.calendar.events.map(\.event_id), [eventId])
        await model.calendar.updateEvent(event: mine, fields: fields)
        await model.calendar.deleteEvent(event: mine)
        let about = box.sent.map(\.what).filter { $0.contains("/events") }
        XCTAssertEqual(about, ["POST /events", "PUT /events/\(eventId)", "DELETE /events/\(eventId)"])
        XCTAssertNil(model.errorMessage)
    }

    @MainActor
    func testAnsweringAnEventOnceSendsItOnce() async throws {
        let box = Box()
        let (model, me) = try await makeModel(box)
        box.events = [event(by: me)]
        await model.calendar.loadEvents()
        XCTAssertNil(model.calendar.myRsvpStatus(forEventId: eventId))
        box.rsvps = [NodeEventRsvp(
            event: eventId, status: "yes", member_pubkey: me, device_pubkey: "dd", updated_at: 5)]
        await model.calendar.postRsvp(eventIdHex: eventId.uppercased(), status: "yes")
        XCTAssertEqual(model.calendar.myRsvpStatus(forEventId: eventId), "yes")
        XCTAssertFalse(model.calendar.isPostingRsvp(forEventId: eventId))
        await model.calendar.postRsvp(eventIdHex: eventId, status: "yes")
        XCTAssertEqual(box.sent.filter { $0.what == "POST /content/submit" }.count, 1)
        await model.calendar.postRsvp(eventIdHex: eventId, status: "perhaps")
        XCTAssertEqual(
            model.calendar.rsvpError(forEventId: eventId), "That answer could not be sent. Please try again.")
    }

    @MainActor
    func testAChoreToConfirmPutsANumberOnTheCalendar() async throws {
        let box = Box()
        let (model, _) = try await makeModel(box)
        box.chores = [chore("awaiting_confirmation")]
        await model.choreChart.loadChores()
        XCTAssertFalse(model.needsAction(in: .kitchen), "not for someone who cannot confirm")
        model.choreChart.take(Listed(rows: [chore("awaiting_confirmation")], can: Capabilities([.manage])))
        XCTAssertTrue(model.needsAction(in: .kitchen))
        XCTAssertEqual(model.badge(in: .calendar), 1)
        model.sawCalendar()
        XCTAssertTrue(model.needsAction(in: .kitchen), "looking is not doing")
        model.choreChart.take(Listed(rows: [chore("done")], can: Capabilities([.manage])))
        XCTAssertFalse(model.needsAction(in: .kitchen))
    }

    func testMovingTheStartMovesTheEnd() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let later = start.addingTimeInterval(86_400)
        XCTAssertEqual(
            EventTimes.end(start.addingTimeInterval(3600), movingStartFrom: start, to: later),
            later.addingTimeInterval(3600))
        XCTAssertEqual(
            EventTimes.end(start.addingTimeInterval(-60), movingStartFrom: start, to: later), later,
            "never before the start")
    }

    @MainActor
    func testAFailedAnswerIsSaidOnThatEvent() async throws {
        let box = Box()
        let (model, _) = try await makeModel(box)
        box.broken = ["/content/submit"]
        await model.calendar.postRsvp(eventIdHex: eventId, status: "no")
        XCTAssertNotNil(model.calendar.rsvpError(forEventId: eventId))
        XCTAssertNil(model.errorMessage)
        XCTAssertFalse(model.calendar.isPostingRsvp(forEventId: eventId))
    }

    @MainActor
    func testTheIntercomSendsOnlyWords() async throws {
        let box = Box()
        let (model, _) = try await makeModel(box)
        await model.intercom.postAnnouncement(text: "  ")
        XCTAssertEqual(model.intercom.intercomNotice, "Write something to announce.")
        XCTAssertTrue(box.sent.filter { $0.what == "POST /content/submit" }.isEmpty)
        await model.intercom.postAnnouncement(text: " Dinner ", showFor: .oneWeek)
        XCTAssertNil(model.intercom.intercomNotice)
        let posts = box.sent.filter { $0.what == "POST /content/submit" }
        XCTAssertEqual(posts.count, 1)
        XCTAssertEqual(
            try Announcements.payload(inEnvelopeBytes: XCTUnwrap(posts.first).body),
            AnnouncementPayload(text: "Dinner", showFor: .oneWeek))
    }
}

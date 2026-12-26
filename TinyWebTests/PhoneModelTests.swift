import XCTest
@testable import TinyWeb

/// One model per family under one phone: a late answer lands only in
/// the family that asked, and a wake rings the family that called.
final class PhoneModelTests: XCTestCase {

    override func setUp() {
        super.setUp()
        _ = SodiumKit.initialize()
    }

    /// Answers for both boxes; each test fills in what it needs.
    private final class Boxes: @unchecked Sendable {
        private let lock = NSLock()
        private var signals: [String: String] = [:]
        /// Each box's notices, by id; a box without an entry is off.
        private var notices: [String: [Int]] = [:]
        private var asked: [String] = []
        private var held: [CheckedContinuation<Void, Never>] = []
        private var holding = false

        func setSignals(_ json: String, host: String) {
            lock.lock(); defer { lock.unlock() }
            signals[host] = json
        }
        func signalsJSON(host: String) -> String {
            lock.lock(); defer { lock.unlock() }
            return signals[host] ?? #"{"signals":[],"count":0}"#
        }
        func setNotices(_ ids: [Int]?, host: String) {
            lock.lock(); defer { lock.unlock() }
            notices[host] = ids
        }
        /// As the box answers: what is numbered after `after`.
        func noticesJSON(host: String, body: Data?) -> String? {
            lock.lock(); defer { lock.unlock() }
            guard let ids = notices[host] else { return nil }
            let asked = body.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
            let after = (asked?["after"] as? NSNumber)?.intValue ?? 0
            let rows = ids.filter { $0 > after }.map {
                "{\"id\":\($0),\"title\":\"\(host)\",\"text\":\"New message from Kim\",\"created_at\":1}"
            }
            return "{\"latest\":\(ids.max() ?? 0),\"notices\":[\(rows.joined(separator: ","))]}"
        }
        func note(_ request: String) {
            lock.lock(); defer { lock.unlock() }
            asked.append(request)
        }
        func requests() -> [String] {
            lock.lock(); defer { lock.unlock() }
            return asked
        }
        /// Holds box A's `/locations` answer until `release()`.
        func holdLocations() {
            lock.lock(); defer { lock.unlock() }
            holding = true
        }
        private func isHolding() -> Bool {
            lock.lock(); defer { lock.unlock() }
            return holding
        }
        func waitIfHeld() async {
            guard isHolding() else { return }
            await withCheckedContinuation { continuation in
                lock.lock(); defer { lock.unlock() }
                held.append(continuation)
            }
        }
        func heldCount() -> Int {
            lock.lock(); defer { lock.unlock() }
            return held.count
        }
        func release() {
            lock.lock(); let waiting = held; held = []; holding = false; lock.unlock()
            waiting.forEach { $0.resume() }
        }
    }

    private func client(_ boxes: Boxes) -> TinyWebClient {
        TinyWebClient(
            configuration: TinyWebClientConfiguration(
                baseURL: URL(string: "https://node-a.test/api")!, apiKey: "unit-test-key"),
            transport: { request in
                let host = request.url?.host ?? ""
                let path = request.url?.path ?? ""
                boxes.note("\(host)\(path)")
                var status = 200
                var body = Data(#"{"error":"unexpected"}"#.utf8)
                if path.hasSuffix("/calls/signals") {
                    body = Data(boxes.signalsJSON(host: host).utf8)
                } else if path.hasSuffix("/push/notices"),
                          let answer = boxes.noticesJSON(host: host, body: request.httpBody) {
                    body = Data(answer.utf8)
                } else if path.hasSuffix("/users") {
                    body = Data(#"{"users":[]}"#.utf8)
                } else if path.hasSuffix("/locations") {
                    if host == "node-a.test" { await boxes.waitIfHeld() }
                    body = Data("""
                        {"locations":[{"member_pubkey":"\(host)","latitude":1,"longitude":2,\
                        "accuracy":3,"updated_at":4}],"count":1}
                        """.utf8)
                } else {
                    status = 404
                }
                return (body, HTTPURLResponse(
                    url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"])!)
            },
            now: { Date(timeIntervalSince1970: 1_700_000_000) })
    }

    private func record(_ host: String, name: String) throws -> FamilyRecord {
        let member = try SodiumKit.generateSignKeyPair()
        let device = try SodiumKit.generateSignKeyPair()
        return FamilyRecord(
            nodeURLString: "https://\(host)/api",
            meta: EnrollmentMeta(
                displayName: name, deviceLabel: "iPhone",
                memberPubkey: member.publicKey.twHex,
                devicePubkey: device.publicKey.twHex, phase: .enrolled),
            memberSeed: member.seed, deviceSeed: device.seed)
    }

    /// A phone holding families A (on screen) and B.
    @MainActor
    private func twoFamilyPhone(
        _ boxes: Boxes
    ) throws -> (phone: PhoneModel, a: FamilyRecord, b: FamilyRecord) {
        let families = FamilyStore.inMemory(legacyStore: nil)
        let recordA = try record("node-a.test", name: "Ay")
        let recordB = try record("node-b.test", name: "Bee")
        _ = try families.addFamily(recordA)
        _ = try families.addFamily(recordB, makeActive: false)
        let client = client(boxes)
        let manager = EnrollmentManager(
            store: families.store(for: recordA.id), client: client,
            now: { 1_700_000_000 })
        let model = AppModel(
            enrollmentManager: manager,
            groupSessions: GroupSessionManager(
                identityProvider: { try manager.identity() },
                stateFileURL: FileManager.default.temporaryDirectory
                    .appendingPathComponent("tw-phone-\(UUID().uuidString).json")),
            configuration: client.configuration,
            familyStore: families)
        model.refreshStepSleep = { _ in }
        return (PhoneModel(first: model), recordA, recordB)
    }

    private func inviteJSON(callByte: UInt8) -> String {
        let now = UInt64(Date().timeIntervalSince1970)
        return "{\"signals\":[{\"call_id\":\"\(twFill(callByte, 16).twHex)\",\"kind\":\"invite\","
            + "\"from_member_pubkey\":\"\(twFill(0x61, 32).twHex)\","
            + "\"from_device_pubkey\":\"\(twFill(0x62, 32).twHex)\","
            + "\"media_fingerprint\":\"\",\"payload\":\"\",\"created_at\":\(now)}],\"count\":1}"
    }

    /// The loader had no family check: its answer, arriving after a
    /// switch, used to be shown as the new family's.
    @MainActor
    func testLateLocationsLandInTheFamilyThatAsked() async throws {
        let boxes = Boxes()
        let (phone, _, b) = try twoFamilyPhone(boxes)
        await phone.model.bootstrap()
        let modelA = phone.model
        boxes.holdLocations()
        let late = Task { await modelA.location.loadLocations() }
        while boxes.heldCount() == 0 { await Task.yield() }

        await phone.switchFamily(id: b.id)
        await phone.model.location.loadLocations()
        boxes.release()
        await late.value

        XCTAssertEqual(phone.model.location.locations.map(\.member_pubkey), ["node-b.test"])
        XCTAssertEqual(modelA.location.locations.map(\.member_pubkey), ["node-a.test"])
    }

    /// The push names no family: B's call must ring as B's although
    /// A is on screen, and leave A where it is.
    @MainActor
    func testWakeRingsTheFamilyThatCalled() async throws {
        let boxes = Boxes()
        let (phone, a, b) = try twoFamilyPhone(boxes)
        await phone.model.bootstrap()
        boxes.setSignals(inviteJSON(callByte: 0x51), host: "node-b.test")

        let decision = await phone.handleVoIPWake()

        guard case .reportInvite(let callId, _, _) = decision else {
            return XCTFail("expected reportInvite, got \(decision)")
        }
        XCTAssertEqual(callId, twFill(0x51, 16).twHex)
        XCTAssertEqual(phone.callModel?.familyId, b.id)
        XCTAssertEqual(phone.model.familyId, a.id)
        XCTAssertFalse(phone.model.calls.callPhase.isActive)
        let again = await phone.handleVoIPWake()
        XCTAssertEqual(again, .suppressDuplicate(callId: callId))

        // CallKit's end reaches B's call, and the call screen clears.
        // `onEnd` is fire-and-forget — the CallKit delegate it serves
        // cannot await — so the end lands through two unstructured
        // tasks and an awaited decline signal before `teardownCall`
        // idles B's phase and `PhoneModel` clears `callModel`. Wait
        // for that state itself instead of assuming the chain
        // finishes within a fixed sleep; the deadline only bounds
        // the failure, so an end that never lands still fails here.
        phone.voIPPushManager.onEnd?(callId)
        let deadline = Date().addingTimeInterval(5)
        while phone.callModel != nil, Date() < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertNil(phone.callModel)
    }

    /// One call at a time on the phone, whichever family it is in.
    @MainActor
    func testSecondFamilysCallDoesNotRingOverALiveOne() async throws {
        let boxes = Boxes()
        let (phone, _, _) = try twoFamilyPhone(boxes)
        await phone.model.bootstrap()
        phone.model.calls.callPhase = .inCall(
            callId: twFill(0x41, 16).twHex, partnerHex: twFill(0x42, 32).twHex, media: .voice)
        boxes.setSignals(inviteJSON(callByte: 0x51), host: "node-b.test")

        let decision = await phone.handleVoIPWake()

        XCTAssertEqual(decision, .reportPlaceholder)
        XCTAssertNil(phone.callModel)
        XCTAssertTrue(phone.model.calls.callPhase.isActive)
    }

    @MainActor
    private final class Shade: NoticeCenter {
        var shown: [String] = []
        var cleared: [String?] = []
        var unknown = 0
        func askPermission() {}
        func showUnknown() { unknown += 1 }
        func show(_ notice: NodeNotice, familyId: String) { shown.append("\(notice.title) \(notice.id)") }
        func clear(familyId: String?) async { cleared.append(familyId) }
    }

    /// A push says only that something happened. Each family's box is
    /// asked what, each notice is shown once, and never over the family
    /// that is on screen.
    @MainActor
    func testANoticeShowsWhatEachBoxSaysOnce() async throws {
        let boxes = Boxes()
        let (phone, a, b) = try twoFamilyPhone(boxes)
        await phone.model.bootstrap()
        let shade = Shade()
        phone.noticeCenter = shade
        phone.noticeDefaults = try XCTUnwrap(UserDefaults(suiteName: "tw-notices-\(UUID().uuidString)"))
        phone.voIPPushManager.isAppActive = false

        // Neither box answers: the push's own words are all there is.
        await phone.handleNotice()
        XCTAssertEqual(shade.shown, [])
        XCTAssertEqual(shade.cleared, [])

        boxes.setNotices([1, 2], host: "node-a.test")
        boxes.setNotices([7], host: "node-b.test")
        await phone.handleNotice()
        XCTAssertEqual(shade.shown.sorted(), ["node-a.test 1", "node-a.test 2", "node-b.test 7"])
        XCTAssertEqual(shade.cleared, [nil], "the push's own words are replaced")
        await phone.handleNotice()
        XCTAssertEqual(shade.shown.count, 3, "each once")

        // With A on screen, only B's is shown, and A's is not told later.
        phone.voIPPushManager.isAppActive = true
        boxes.setNotices([1, 2, 3], host: "node-a.test")
        boxes.setNotices([7, 8], host: "node-b.test")
        await phone.handleNotice()
        XCTAssertEqual(shade.shown.suffix(1), ["node-b.test 8"])
        phone.voIPPushManager.isAppActive = false
        await phone.handleNotice()
        XCTAssertEqual(shade.shown.count, 4)
        XCTAssertEqual(phone.model.familyId, a.id)
        XCTAssertNotNil(phone.familyStore.record(id: b.id))
    }

    /// One message is one notification: news from any family takes the
    /// place of the push's own words, even with another's box off. They
    /// stay only when there is nothing to tell and a box was not asked.
    @MainActor
    func testNewsReplacesThePushsOwnWordsWithAnotherBoxOff() async throws {
        let boxes = Boxes()
        let (phone, _, _) = try twoFamilyPhone(boxes)
        await phone.model.bootstrap()
        let shade = Shade()
        phone.noticeCenter = shade
        phone.noticeDefaults = try XCTUnwrap(UserDefaults(suiteName: "tw-notices-\(UUID().uuidString)"))

        phone.voIPPushManager.isAppActive = false
        boxes.setNotices([1], host: "node-a.test")
        await phone.handleNotice()
        XCTAssertEqual(shade.shown, ["node-a.test 1"])
        XCTAssertEqual(shade.cleared, [nil], "the news says it better")
        XCTAssertEqual(shade.unknown, 0)

        // Nothing new, and it may have been about B: the words stay.
        await phone.handleNotice()
        XCTAssertEqual(shade.shown.count, 1)
        XCTAssertEqual(shade.cleared, [nil])
        XCTAssertEqual(shade.unknown, 0, "the push's own words are still up")

        // Over the open app iOS does not show the push itself.
        phone.voIPPushManager.isAppActive = true
        await phone.handleNotice()
        XCTAssertEqual(shade.unknown, 1)
        XCTAssertEqual(shade.cleared, [nil])

        // A is on screen and shows its own state; B has answered.
        boxes.setNotices(nil, host: "node-a.test")
        boxes.setNotices([], host: "node-b.test")
        await phone.handleNotice()
        XCTAssertEqual(shade.unknown, 1)
        XCTAssertEqual(shade.cleared, [nil, nil])
    }

    /// The list of families marks one where something happened, until
    /// it is opened, whether a push or the open app found out.
    @MainActor
    func testAnotherFamilysNewsMarksItUntilItIsOpened() async throws {
        let boxes = Boxes()
        let (phone, a, b) = try twoFamilyPhone(boxes)
        await phone.model.bootstrap()
        let shade = Shade()
        phone.noticeCenter = shade
        phone.noticeDefaults = try XCTUnwrap(UserDefaults(suiteName: "tw-notices-\(UUID().uuidString)"))
        phone.voIPPushManager.isAppActive = true
        boxes.setNotices([1], host: "node-a.test")
        boxes.setNotices([6], host: "node-b.test")
        await phone.newsWatch.look()
        XCTAssertFalse(phone.hasNews(familyId: a.id), "it is on screen")
        XCTAssertFalse(phone.hasNews(familyId: b.id), "the first answer only says where the list is")
        XCTAssertEqual(shade.shown, [])
        boxes.setNotices([6, 7], host: "node-b.test")
        await phone.newsWatch.look()
        XCTAssertTrue(phone.model.hasNews(familyId: b.id))
        XCTAssertEqual(shade.shown, ["node-b.test 7"], "told as a push would have")

        await phone.switchFamily(id: b.id)
        XCTAssertFalse(phone.hasNews(familyId: b.id))
        await phone.handleNotice()
        XCTAssertFalse(phone.hasNews(familyId: b.id), "seen stays seen")
        boxes.setNotices([1, 2], host: "node-a.test")
        await phone.handleNotice()
        XCTAssertTrue(phone.hasNews(familyId: a.id))
    }

    /// Both tokens go to every family's box.
    @MainActor
    func testTheNoticeTokenReachesEveryFamily() async throws {
        let boxes = Boxes()
        let (phone, _, _) = try twoFamilyPhone(boxes)
        await phone.model.bootstrap()
        phone.noticeTokenUpdated("a1b2")
        let deadline = Date().addingTimeInterval(5)
        func told() -> Set<String> { Set(boxes.requests().filter { $0.hasSuffix("/push/register") }) }
        while told().count < 2, Date() < deadline { try? await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(told(), ["node-a.test/api/push/register", "node-b.test/api/push/register"])
    }

    /// Late work for a forgotten family cannot put its record back.
    @MainActor
    func testForgottenFamilyStaysForgotten() async throws {
        let boxes = Boxes()
        let (phone, a, b) = try twoFamilyPhone(boxes)
        await phone.model.bootstrap()
        let modelA = phone.model
        await phone.forgetFamily(id: a.id)

        modelA.syncActiveRecordFromManager()

        XCTAssertEqual(phone.model.familyId, b.id)
        XCTAssertEqual(phone.familyStore.families.map(\.id), [b.id])
        XCTAssertNil(modelA.signedClient)
    }

    /// Each family's sharing choice is its own: a fix goes to the
    /// families that chose it, on screen or not, and to no other.
    @MainActor
    func testLocationGoesOnlyToFamiliesThatAreSharedWith() async throws {
        let boxes = Boxes()
        let (phone, a, b) = try twoFamilyPhone(boxes)
        try XCTSkipIf(
            phone.model.locationPublisher.isDenied, "this phone denies TinyWeb location")
        await phone.model.bootstrap()
        let store = phone.model.locationSharingStore
        defer {
            for id in [a.id, b.id] {
                FamilyStateManifest.eraseFamilyDurableState(defaults: .standard, familyId: id)
            }
        }
        func hostsSentTo() async -> Set<String> {
            let before = boxes.requests().count
            await phone.shareLocation(latitude: 1, longitude: 2, accuracy: 3)
            return Set(boxes.requests().dropFirst(before)
                .filter { $0.hasSuffix("/content/submit") }
                .map { String($0.prefix(while: { $0 != "/" })) })
        }
        phone.isInBackground = { false }
        var sent = await hostsSentTo()
        XCTAssertEqual(sent, [], "off until chosen")

        // B is not on screen, and A never chose to share.
        // The choice is made in B's Settings, as a person makes it: B's
        // model may exist already (a push token makes it), and one
        // written past it to the store is not what the app does.
        await phone.switchFamily(id: b.id)
        await phone.model.location.setLocationSharing(mode: .always, precise: true)
        await phone.switchFamily(id: a.id)
        XCTAssertEqual(phone.model.familyId, a.id)
        sent = await hostsSentTo()
        XCTAssertEqual(sent, ["node-b.test"])

        // "While using the app" stays quiet in the background even
        // though B's "Always" wakes the phone.
        await phone.model.location.setLocationSharing(mode: .whenInUse, precise: true)
        XCTAssertEqual(store.load(familyId: b.id).mode, .always)
        sent = await hostsSentTo()
        XCTAssertEqual(sent, ["node-a.test", "node-b.test"])
        phone.isInBackground = { true }
        sent = await hostsSentTo()
        XCTAssertEqual(sent, ["node-b.test"])
    }
}

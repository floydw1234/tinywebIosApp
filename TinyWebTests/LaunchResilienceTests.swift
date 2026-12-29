import XCTest
@testable import TinyWeb

/// Launch resilience (brief Dec 3): transport-only retry inside
/// `refreshStep`, concurrent `refreshAll` steps, coalesced
/// refreshes, and connectivity-aware box sessions.
final class LaunchResilienceTests: XCTestCase {

    override func setUp() {
        super.setUp()
        SodiumKit.initialize()
    }

    // MARK: Stub box

    private enum UsersMode {
        case healthy
        case failRetryableTimes(Int)
        case http404
        case http500
        case failHTTP503Times(Int)
        case http503Always
        case failDecodeTimes(Int)
        case certificatePin
    }

    /// Thread-safe stub state: the transport runs off the main
    /// actor, the assertions read it back on it.
    private final class StubBox: @unchecked Sendable {
        private let lock = NSLock()
        private var _usersMode: UsersMode = .healthy
        private var _usersAttempts = 0
        private var _configAttempts = 0
        var latch: StepLatch?
        var configGate: Gate?
        /// Holds back each answer about the people, a failure too.
        var usersGate: Gate?

        var usersMode: UsersMode {
            get { lock.lock(); defer { lock.unlock() }; return _usersMode }
            set { lock.lock(); _usersMode = newValue; lock.unlock() }
        }
        var usersAttempts: Int { lock.lock(); defer { lock.unlock() }; return _usersAttempts }
        var configAttempts: Int { lock.lock(); defer { lock.unlock() }; return _configAttempts }

        func resetCounts() {
            lock.lock(); _usersAttempts = 0; _configAttempts = 0; lock.unlock()
        }

        func noteUsersAttempt() -> UsersMode {
            lock.lock(); _usersAttempts += 1; let mode = _usersMode; lock.unlock()
            return mode
        }

        func noteConfigAttempt() {
            lock.lock(); _configAttempts += 1; lock.unlock()
        }
    }

    /// Blocks each arriving step until every latched step has
    /// started (or the test opens it): concurrency proof without
    /// wall-clock timing.
    private final class StepLatch: @unchecked Sendable {
        private let lock = NSLock()
        private let target: Int
        private var arrived: Set<String> = []
        private var waiters: [CheckedContinuation<Void, Never>] = []
        private var opened = false

        init(target: Int) { self.target = target }

        var arrivedCount: Int { lock.lock(); defer { lock.unlock() }; return arrived.count }

        func arriveAndWait(_ key: String) async {
            await withCheckedContinuation { continuation in
                lock.lock()
                arrived.insert(key)
                if opened || arrived.count >= target {
                    let pending = waiters
                    waiters = []
                    lock.unlock()
                    pending.forEach { $0.resume() }
                    continuation.resume()
                } else {
                    waiters.append(continuation)
                    lock.unlock()
                }
            }
        }

        func open() {
            lock.lock()
            opened = true
            let pending = waiters
            waiters = []
            lock.unlock()
            pending.forEach { $0.resume() }
        }
    }

    /// A one-shot gate: requests wait until the test opens it.
    private final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var waiters: [CheckedContinuation<Void, Never>] = []
        private var opened = false

        func wait() async {
            await withCheckedContinuation { continuation in
                lock.lock()
                if opened { lock.unlock(); continuation.resume() }
                else { waiters.append(continuation); lock.unlock() }
            }
        }

        func open() {
            lock.lock()
            opened = true
            let pending = waiters
            waiters = []
            lock.unlock()
            pending.forEach { $0.resume() }
        }
    }

    private final class DelayRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var _delays: [TimeInterval] = []
        var delays: [TimeInterval] { lock.lock(); defer { lock.unlock() }; return _delays }
        func record(_ delay: TimeInterval) { lock.lock(); _delays.append(delay); lock.unlock() }
    }

    private func memberHex() throws -> String {
        try SodiumKit.signKeyPair(seed: twFill(0x81, 32)).publicKey.twHex
    }

    private func stubClient(box: StubBox) -> TinyWebClient {
        let nodeURL = URL(string: "https://node.test/api")!
        return TinyWebClient(
            configuration: TinyWebClientConfiguration(baseURL: nodeURL, apiKey: "k"),
            transport: { request in
                let path = request.url?.path ?? ""
                func reply(_ status: Int, _ body: Data) -> (Data, URLResponse) {
                    (body, HTTPURLResponse(
                        url: request.url!, statusCode: status,
                        httpVersion: "HTTP/1.1",
                        headerFields: ["Content-Type": "application/json"])!)
                }
                if path.hasSuffix("/household/config") {
                    box.noteConfigAttempt()
                    if let gate = box.configGate { await gate.wait() }
                    return reply(200, Data(#"{}"#.utf8))
                }
                if path.hasSuffix("/users") {
                    if let gate = box.usersGate { await gate.wait() }
                    switch box.noteUsersAttempt() {
                    case .healthy:
                        break
                    case .failRetryableTimes(let times):
                        if box.usersAttempts <= times {
                            throw URLError(.timedOut)
                        }
                    case .http404:
                        return reply(404, Data(#"{"error":"Location not found"}"#.utf8))
                    case .http500:
                        return reply(500, Data(#"{"error":"boom"}"#.utf8))
                    case .failHTTP503Times(let times):
                        if box.usersAttempts <= times {
                            return reply(503, Data(#"{"error":"busy"}"#.utf8))
                        }
                    case .http503Always:
                        return reply(503, Data(#"{"error":"busy"}"#.utf8))
                    case .failDecodeTimes(let times):
                        if box.usersAttempts <= times {
                            return reply(200, Data("this is not json".utf8))
                        }
                    case .certificatePin:
                        throw TinyWebClientError.transport(TlsPinning.mismatchPlainMessage)
                    }
                    if let latch = box.latch { await latch.arriveAndWait("users") }
                    let hex = (try? SodiumKit.signKeyPair(seed: twFill(0x81, 32)))?.publicKey.twHex ?? "aa"
                    return reply(200, Data(
                        #"{"users":[{"pubkey":"\#(hex)","username":"Mom"}]}"#.utf8))
                }
                if let latch = box.latch {
                    if path.hasSuffix("/groups") { await latch.arriveAndWait("groups") }
                    if path.hasSuffix("/events") { await latch.arriveAndWait("events") }
                    if path.hasSuffix("/locations") { await latch.arriveAndWait("locations") }
                }
                if path.hasSuffix("/messages/conversations") { return reply(200, Data()) }
                if path.hasSuffix("/messages/recent") { return reply(200, Data()) }
                if path.hasSuffix("/groups") { return reply(200, Data(#"{"groups":[]}"#.utf8)) }
                if path.hasSuffix("/events") { return reply(200, Data(#"{"events":[]}"#.utf8)) }
                if path.hasSuffix("/locations") { return reply(200, Data(#"{"locations":[]}"#.utf8)) }
                if path.hasSuffix("/missed-notes") { return reply(200, Data(#"{"notes":[]}"#.utf8)) }
                if path.hasSuffix("/household/devices") { return reply(200, Data(#"{"members":[]}"#.utf8)) }
                if path.hasSuffix("/family/roles") { return reply(200, Data(#"{"members":[]}"#.utf8)) }
                if path.hasSuffix("/family/visibility") {
                    return reply(200, Data(#"{"settings":[],"monitoring_enabled":false}"#.utf8))
                }
                if path.hasSuffix("/family/neighborhoods") { return reply(200, Data(#"{"neighborhoods":[]}"#.utf8)) }
                if path.hasSuffix("/family/monitoring") { return reply(200, Data(#"{"enabled":false}"#.utf8)) }
                if path.hasSuffix("/announcements") { return reply(200, Data(#"{"announcements":[]}"#.utf8)) }
                if path.hasSuffix("/content/recent") { return reply(200, Data(#"{"envelopes":[]}"#.utf8)) }
                if path.hasSuffix("/chores") { return reply(200, Data(#"{"chores":[]}"#.utf8)) }
                if path.hasSuffix("/games") { return reply(200, Data(#"{"records":[]}"#.utf8)) }
                if path.hasSuffix("/photo-posts") { return reply(200, Data(#"{"posts":[]}"#.utf8)) }
                if path.hasSuffix("/calls/signals") { return reply(200, Data(#"{"signals":[]}"#.utf8)) }
                return reply(404, Data(#"{"error":"no"}"#.utf8))
            },
            now: { Date(timeIntervalSince1970: 1_700_000_000) }
        )
    }

    @MainActor
    private func makeModel(box: StubBox) throws -> AppModel {
        let legacyStore = InMemoryEnrollmentStore()
        let member = try SodiumKit.signKeyPair(seed: twFill(0x81, 32))
        let device = try SodiumKit.signKeyPair(seed: twFill(0x82, 32))
        try legacyStore.saveMemberSeed(member.seed)
        try legacyStore.saveDeviceSeed(device.seed)
        try legacyStore.saveMeta(EnrollmentMeta(
            displayName: "Parent", deviceLabel: "Phone",
            memberPubkey: member.publicKey.twHex,
            devicePubkey: device.publicKey.twHex,
            phase: .enrolled, enrolledAt: 1_699_000_000))
        let families = FamilyStore.inMemory(legacyStore: legacyStore)
        let nodeURL = URL(string: "https://node.test/api")!
        let record = try XCTUnwrap(families.migrateIfNeeded(defaultNodeURL: nodeURL))
        let client = stubClient(box: box)
        let manager = EnrollmentManager(
            store: families.store(for: record.id), client: client,
            now: { 1_700_000_000 })
        let sessions = GroupSessionManager(
            identityProvider: { try manager.identity() },
            stateFileURL: FileManager.default.temporaryDirectory
                .appendingPathComponent("tw-resilience-\(UUID().uuidString).json"))
        return AppModel(
            enrollmentManager: manager,
            groupSessions: sessions,
            configuration: client.configuration,
            familyStore: families)
    }

    // MARK: (a) Retryable transport failure, then success

    @MainActor
    func testRetryableTransportFailureTwiceThenSuccessPublishesData() async throws {
        let box = StubBox()
        let model = try makeModel(box: box)
        await model.bootstrap()
        XCTAssertEqual(model.users.map(\.username), ["Mom"])

        let recorder = DelayRecorder()
        model.refreshStepSleep = { recorder.record($0) }
        box.usersMode = .failRetryableTimes(2)
        box.resetCounts()
        await model.refreshAll()

        XCTAssertEqual(box.usersAttempts, 3)
        XCTAssertEqual(recorder.delays, [2, 4])
        XCTAssertEqual(model.users.map(\.username), ["Mom"])
        XCTAssertNil(model.loaderErrors["People"])
        XCTAssertTrue(model.loaderErrors.isEmpty)
        XCTAssertNil(model.errorMessage)
    }

    // MARK: (b) Non-retryable error: exactly one attempt

    @MainActor
    func testNonRetryableErrorAttemptedExactlyOnce() async throws {
        let box = StubBox()
        let model = try makeModel(box: box)
        await model.bootstrap()

        let recorder = DelayRecorder()
        model.refreshStepSleep = { recorder.record($0) }
        box.usersMode = .http404
        box.resetCounts()
        await model.refreshAll()

        // No in-pass retry for 404; the only second attempt is
        // the post-pass single re-run for failed idempotent steps.
        XCTAssertEqual(box.usersAttempts, 2)
        XCTAssertEqual(recorder.delays, [])
        XCTAssertEqual(model.loaderErrors["People"], "Location not found")
        XCTAssertEqual(model.loaderErrorKinds["People"], "not found")
        XCTAssertEqual(
            model.errorMessage,
            "Some things could not be loaded: People (not found). Pull to refresh to try again.")
    }

    // MARK: Extended retry for idempotent GET steps

    @MainActor
    func testGETStepHTTP503TwiceThenSuccess() async throws {
        let box = StubBox()
        let model = try makeModel(box: box)
        await model.bootstrap()
        let recorder = DelayRecorder()
        model.refreshStepSleep = { recorder.record($0) }
        box.usersMode = .failHTTP503Times(2)
        box.resetCounts()
        await model.refreshAll()
        XCTAssertEqual(box.usersAttempts, 3)
        XCTAssertEqual(recorder.delays, [2, 4])
        XCTAssertEqual(model.users.map(\.username), ["Mom"])
        XCTAssertTrue(model.loaderErrors.isEmpty)
        XCTAssertNil(model.errorMessage)
    }

    @MainActor
    func testGETStepDecodeFailureOnceThenSuccess() async throws {
        let box = StubBox()
        let model = try makeModel(box: box)
        await model.bootstrap()
        let recorder = DelayRecorder()
        model.refreshStepSleep = { recorder.record($0) }
        box.usersMode = .failDecodeTimes(1)
        box.resetCounts()
        await model.refreshAll()
        XCTAssertEqual(box.usersAttempts, 2)
        XCTAssertEqual(recorder.delays, [2])
        XCTAssertEqual(model.users.map(\.username), ["Mom"])
        XCTAssertTrue(model.loaderErrors.isEmpty)
        XCTAssertNil(model.errorMessage)
    }

    @MainActor
    func testGETStepHTTP500AttemptedExactlyOnce() async throws {
        let box = StubBox()
        let model = try makeModel(box: box)
        await model.bootstrap()
        let recorder = DelayRecorder()
        model.refreshStepSleep = { recorder.record($0) }
        box.usersMode = .http500
        box.resetCounts()
        await model.refreshAll()
        // One main-pass attempt plus the post-pass single attempt
        // for a still-failed idempotent step.
        XCTAssertEqual(box.usersAttempts, 2)
        XCTAssertEqual(recorder.delays, [])
        XCTAssertEqual(model.loaderErrorKinds["People"], "server error")
        XCTAssertEqual(
            model.errorMessage,
            "Some things could not be loaded: People (server error). Pull to refresh to try again.")
    }

    @MainActor
    func testGETStepHTTP404And500ExactlyOneRetryAttempt() async throws {
        let model = try makeModel(box: StubBox())
        for status in [404, 500] {
            var attempts = 0
            await model.refreshStep("GET step", idempotent: true) {
                attempts += 1
                RefreshStepContext.record(
                    error: TinyWebClientError.http(status: status, body: ""),
                    message: "failed")
            }
            XCTAssertEqual(attempts, 1, "status \(status)")
        }
        var certAttempts = 0
        await model.refreshStep("GET step", idempotent: true) {
            certAttempts += 1
            RefreshStepContext.record(
                error: TinyWebClientError.transport(TlsPinning.mismatchPlainMessage),
                message: "failed")
        }
        XCTAssertEqual(certAttempts, 1)
        XCTAssertEqual(model.loaderErrorKinds["GET step"], "security check failed")
    }

    @MainActor
    func testWriteStepHTTP503AttemptedExactlyOnce() async throws {
        let model = try makeModel(box: StubBox())
        var attempts = 0
        // Default (no idempotent tag): a write step gets no
        // extended retry, so HTTP 503 attempts exactly once.
        await model.refreshStep("Write step") {
            attempts += 1
            RefreshStepContext.record(
                error: TinyWebClientError.http(status: 503, body: ""),
                message: "busy")
        }
        XCTAssertEqual(attempts, 1)
        XCTAssertEqual(model.loaderErrorKinds["Write step"], "server busy")
    }

    @MainActor
    func testGETStepCertificatePinErrorNeverRetried() async throws {
        let box = StubBox()
        let model = try makeModel(box: box)
        await model.bootstrap()
        let recorder = DelayRecorder()
        model.refreshStepSleep = { recorder.record($0) }
        box.usersMode = .certificatePin
        box.resetCounts()
        await model.refreshAll()
        // Pin errors are non-retryable everywhere; the post-pass
        // re-run is the only extra attempt.
        XCTAssertEqual(box.usersAttempts, 2)
        XCTAssertEqual(recorder.delays, [])
        XCTAssertEqual(model.loaderErrorKinds["People"], "security check failed")
        XCTAssertEqual(
            model.errorMessage,
            "Some things could not be loaded: People (security check failed). Pull to refresh to try again.")
    }

    // MARK: Post-pass re-run

    @MainActor
    func testPostPassRerunSuccessClearsBannerEntry() async throws {
        let box = StubBox()
        let model = try makeModel(box: box)
        await model.bootstrap()
        let recorder = DelayRecorder()
        model.refreshStepSleep = { recorder.record($0) }
        // Exhaust the main pass (initial + 4 retries), then the
        // post-pass attempt succeeds.
        box.usersMode = .failHTTP503Times(5)
        box.resetCounts()
        await model.refreshAll()
        XCTAssertEqual(box.usersAttempts, 6)
        XCTAssertEqual(recorder.delays, [2, 4, 8, 16])
        XCTAssertEqual(model.users.map(\.username), ["Mom"])
        XCTAssertTrue(model.loaderErrors.isEmpty)
        XCTAssertNil(model.errorMessage)
    }

    @MainActor
    func testPostPassRerunFailureKeepsBannerEntryWithKind() async throws {
        let box = StubBox()
        let model = try makeModel(box: box)
        await model.bootstrap()
        let recorder = DelayRecorder()
        model.refreshStepSleep = { recorder.record($0) }
        box.usersMode = .http503Always
        box.resetCounts()
        await model.refreshAll()
        XCTAssertEqual(box.usersAttempts, 6)
        XCTAssertEqual(recorder.delays, [2, 4, 8, 16])
        XCTAssertEqual(model.loaderErrorKinds["People"], "server busy")
        XCTAssertEqual(
            model.errorMessage,
            "Some things could not be loaded: People (server busy). Pull to refresh to try again.")
    }

    @MainActor
    func testBannerNamesConnectionProblemForTransportFailure() async throws {
        let box = StubBox()
        let model = try makeModel(box: box)
        await model.bootstrap()
        model.refreshStepSleep = { _ in }
        box.usersMode = .failRetryableTimes(99)
        box.resetCounts()
        await model.refreshAll()
        XCTAssertEqual(box.usersAttempts, 6)
        XCTAssertEqual(model.loaderErrorKinds["People"], "connection problem")
        XCTAssertEqual(
            model.errorMessage,
            "Some things could not be loaded: People (connection problem). Pull to refresh to try again.")
    }

    /// The same words whether the read that fails is the first to end or
    /// the last: the box answered the others either way.
    @MainActor
    func testWhatIsMissingIsNamedInWhateverOrderTheStepsEnd() async throws {
        for failsFirst in [true, false] {
            let order = failsFirst ? "fails first" : "fails last"
            let box = StubBox()
            let model = try makeModel(box: box)
            await model.bootstrap()
            model.calls.stopCallPolling()
            model.refreshStepSleep = { _ in }
            box.usersMode = .failRetryableTimes(99)
            box.resetCounts()
            let held = StepLatch(target: .max)
            let people = Gate()
            if failsFirst { box.latch = held } else { box.usersGate = people }

            let refresh = Task { await model.refreshAll() }
            if failsFirst {
                // Groups, events and locations wait until the people have
                // failed every time they were asked for alongside them.
                for _ in 0..<500 where box.usersAttempts < 5 || held.arrivedCount < 3 {
                    try await Task.sleep(for: .milliseconds(10))
                }
                XCTAssertEqual(box.usersAttempts, 5, order)
                XCTAssertEqual(held.arrivedCount, 3, order)
                held.open()
            } else {
                // Every other step has its answers before the people fail once.
                var answers = -1
                while answers != model.boxAnswers {
                    answers = model.boxAnswers
                    try await Task.sleep(for: .milliseconds(200))
                }
                XCTAssertEqual(box.usersAttempts, 0, order)
                people.open()
            }
            await refresh.value

            XCTAssertEqual(box.usersAttempts, 6, order)
            XCTAssertEqual(
                model.errorMessage,
                "Some things could not be loaded: People (connection problem). Pull to refresh to try again.",
                order)
            XCTAssertNil(model.boxAway, order)
        }
    }

    // MARK: (c) refreshAll runs steps concurrently

    @MainActor
    func testRefreshAllRunsStepsConcurrently() async throws {
        let box = StubBox()
        let model = try makeModel(box: box)
        await model.bootstrap()

        let latch = StepLatch(target: 4)
        box.latch = latch
        box.resetCounts()
        let refresh = Task { await model.refreshAll() }
        // Success is the latch filling (four steps in flight at
        // once); the poll bound only keeps a serial regression
        // from hanging the suite instead of failing it.
        for _ in 0..<500 where latch.arrivedCount < 4 {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(latch.arrivedCount, 4)
        latch.open()
        await refresh.value
        XCTAssertTrue(model.loaderErrors.isEmpty)
        XCTAssertNil(model.errorMessage)
    }

    // MARK: Coalescing

    @MainActor
    func testConcurrentRefreshAllCoalescesIntoOneChain() async throws {
        let box = StubBox()
        let model = try makeModel(box: box)
        await model.bootstrap()

        let gate = Gate()
        box.configGate = gate
        box.resetCounts()
        let first = Task { await model.refreshAll() }
        for _ in 0..<500 where box.configAttempts < 1 {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(box.configAttempts, 1)
        let second = Task { await model.refreshAll() }
        // Give a competing chain every chance to start; while the
        // first refresh is blocked, no second config fetch may
        // appear.
        for _ in 0..<50 {
            try await Task.sleep(nanoseconds: 10_000_000)
            XCTAssertEqual(box.configAttempts, 1)
        }
        gate.open()
        await first.value
        await second.value
        XCTAssertEqual(box.configAttempts, 1)
        XCTAssertTrue(model.loaderErrors.isEmpty)
    }

    // MARK: Session configuration

    func testBoxSessionsWaitForConnectivity() {
        let made = TinyWebClient.makeBoxSessionConfiguration()
        XCTAssertTrue(made.waitsForConnectivity)
        XCTAssertEqual(made.timeoutIntervalForRequest, 30)

        let plain = TinyWebClient(configuration: TinyWebClientConfiguration(
            baseURL: URL(string: "https://node.test/api")!))
        XCTAssertTrue(plain.activeSessionConfiguration.waitsForConnectivity)
        XCTAssertEqual(plain.activeSessionConfiguration.timeoutIntervalForRequest, 30)

        let pinned = PinnedURLSessionBox(
            baseURL: URL(string: "https://node.test/api")!,
            expectedFingerprint: String(repeating: "aa", count: 32))
        XCTAssertTrue(pinned.session.configuration.waitsForConnectivity)
        XCTAssertEqual(pinned.session.configuration.timeoutIntervalForRequest, 30)
    }
}

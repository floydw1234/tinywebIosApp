import XCTest
@testable import TinyWeb

/// The joiner's waiting screen must never be a dead end: while a
/// join request is live it offers Cancel, and once the request has
/// expired its primary action is Start over. Both run
/// `JoiningModel.abandonPendingJoin()`, which clears the pending
/// enrollment and returns to the entry (scan) screen — including
/// after relaunch into a restored pending state. The waiting
/// screen shows no QR code: the parent already knows who to
/// expect from its invite. No network, no Keychain — same style
/// as `SetupTests`.
final class JoinWaitingEscapeTests: XCTestCase {

    override func setUp() {
        super.setUp()
        SodiumKit.initialize()
    }

    // MARK: Fixtures

    private func stubClient(
        handler: @escaping (URLRequest) -> (status: Int, body: Data)
    ) -> TinyWebClient {
        TinyWebClient(
            configuration: TinyWebClientConfiguration(
                baseURL: URL(string: "https://node.test/api")!,
                apiKey: "unit-test-key"
            ),
            transport: { request in
                let reply = stubTurn.withLock { handler(request) }
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: reply.status,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"]
                )!
                return (reply.body, response)
            },
            now: { Date(timeIntervalSince1970: 1_700_000_000) }
        )
    }

    @MainActor
    private func makeModel(
        store: InMemoryEnrollmentStore,
        client: TinyWebClient
    ) -> AppModel {
        let manager = EnrollmentManager(store: store, client: client, now: { 1_700_000_000 })
        let sessions = GroupSessionManager(
            identityProvider: { try manager.identity() },
            stateFileURL: FileManager.default.temporaryDirectory
                .appendingPathComponent("tw-escape-\(UUID().uuidString).json")
        )
        return AppModel(
            enrollmentManager: manager,
            groupSessions: sessions,
            configuration: client.configuration
        )
    }

    /// A stub node whose /enroll/begin lands pending with the given
    /// expiry and whose /enroll/status keeps reporting pending (the
    /// server has not been re-asked yet, as on a fresh relaunch).
    private func stubJoinNode(expiresAt: UInt64) -> TinyWebClient {
        stubClient { request in
            let path = request.url?.path ?? ""
            if path.hasSuffix("/enroll/begin") {
                return (200, Data("""
                    {"status":"pending","code":"pair42","expires_at":\(expiresAt),\
                    "member_pubkey":"\(String(repeating: "a", count: 64))",\
                    "device_pubkey":"\(String(repeating: "b", count: 64))"}
                    """.utf8))
            }
            if path.hasSuffix("/enroll/status") {
                return (200, Data("{\"status\":\"pending\",\"expires_at\":\(expiresAt)}".utf8))
            }
            return (404, Data(#"{"error":"unexpected"}"#.utf8))
        }
    }

    /// Saves a restored pending enrollment straight into the store,
    /// as a relaunch after quitting while waiting would find it.
    private func saveRestoredPending(
        store: InMemoryEnrollmentStore,
        expiresAt: UInt64?,
        deviceCertHex: String?
    ) throws {
        let member = try SodiumKit.generateSignKeyPair()
        let device = try SodiumKit.generateSignKeyPair()
        try store.saveMemberSeed(member.seed)
        try store.saveDeviceSeed(device.seed)
        try store.saveMeta(EnrollmentMeta(
            displayName: "Alex",
            deviceLabel: "Kid iPhone",
            memberPubkey: member.publicKey.twHex,
            devicePubkey: device.publicKey.twHex,
            phase: .pending,
            code: "pair42",
            expiresAt: expiresAt,
            deviceCertHex: deviceCertHex
        ))
    }

    // MARK: Expired state exposes the escape

    @MainActor
    func testRestoredExpiredPendingExposesStartOver() async throws {
        let store = InMemoryEnrollmentStore()
        // Expiry in the past relative to any real clock: the request
        // died while the app was quit, before any re-check could run.
        try saveRestoredPending(
            store: store, expiresAt: 1_700_000_600, deviceCertHex: "abcd")
        let model = makeModel(store: store, client: stubJoinNode(expiresAt: 1_700_000_600))

        await model.bootstrap()

        XCTAssertTrue(model.isPending)
        XCTAssertEqual(model.shellRoute, .pendingGate)
        // The waiting screen must offer Start over, not only a
        // re-check of the dead request.
        XCTAssertTrue(model.joining.isPendingExpired)
    }

    @MainActor
    func testPendingWithGoneCertDoesNotExposeStartOver() async throws {
        let store = InMemoryEnrollmentStore()
        // Far-future expiry and the retained device certificate is
        // gone. Nothing is shown to a parent any more, so this no
        // longer makes the request unusable — Cancel is the escape
        // while it is live.
        try saveRestoredPending(
            store: store, expiresAt: 4_102_444_800, deviceCertHex: nil)
        let model = makeModel(store: store, client: stubJoinNode(expiresAt: 4_102_444_800))

        await model.bootstrap()

        XCTAssertTrue(model.isPending)
        XCTAssertEqual(model.pairingCode, "pair42")
        XCTAssertFalse(model.joining.isPendingExpired)
        model.joining.abandonPendingJoin()
    }

    @MainActor
    func testLivePendingDoesNotExposeStartOver() async throws {
        let store = InMemoryEnrollmentStore()
        let model = makeModel(store: store, client: stubJoinNode(expiresAt: 4_102_444_800))
        model.joining.displayNameDraft = "Alex"
        model.joining.deviceLabelDraft = "Kid iPhone"

        await model.joining.createIdentityAndBegin()

        XCTAssertTrue(model.isPending)
        XCTAssertEqual(model.pairingCode, "pair42")
        XCTAssertFalse(model.joining.isPendingExpired)
        XCTAssertEqual(model.shellRoute, .pendingGate)
        model.joining.abandonPendingJoin()
    }

    // MARK: The abandon action

    @MainActor
    func testAbandonClearsPendingStateAndReturnsToEntry() async throws {
        let store = InMemoryEnrollmentStore()
        let model = makeModel(store: store, client: stubJoinNode(expiresAt: 4_102_444_800))
        model.joining.displayNameDraft = "Alex"
        model.joining.deviceLabelDraft = "Kid iPhone"
        await model.joining.createIdentityAndBegin()
        XCTAssertTrue(model.isPending)
        XCTAssertEqual(model.pairingCode, "pair42")

        model.joining.abandonPendingJoin()

        XCTAssertFalse(model.isPending)
        XCTAssertNil(model.meta)
        XCTAssertNil(model.pairingCode)
        XCTAssertNil(try store.loadMeta())
        XCTAssertEqual(model.shellRoute, .startGate)
        XCTAssertTrue(model.showsEnrollmentGate)
        XCTAssertNil(model.joining.entryRoute)
    }

    @MainActor
    func testAbandonExpiredRestoredPendingReturnsToEntry() async throws {
        let store = InMemoryEnrollmentStore()
        try saveRestoredPending(
            store: store, expiresAt: 1_700_000_600, deviceCertHex: "abcd")
        let model = makeModel(store: store, client: stubJoinNode(expiresAt: 1_700_000_600))
        await model.bootstrap()
        XCTAssertTrue(model.joining.isPendingExpired)

        model.joining.abandonPendingJoin()

        XCTAssertFalse(model.isPending)
        XCTAssertNil(try store.loadMeta())
        XCTAssertEqual(model.shellRoute, .startGate)
    }

    @MainActor
    func testAbandonWithoutPendingJoinIsHarmless() {
        let model = makeModel(
            store: InMemoryEnrollmentStore(), client: stubJoinNode(expiresAt: 4_102_444_800))

        model.joining.abandonPendingJoin()

        XCTAssertFalse(model.isPending)
        XCTAssertEqual(model.shellRoute, .startGate)
        XCTAssertNil(model.errorMessage)
    }
}

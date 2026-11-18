import XCTest
@testable import TinyWeb

/// The 6-digit comparison code both phones show during a join:
/// derived in one shared place (`ComparisonCode`) from the
/// enrollment's pairing-code bytes, identical on the joiner side
/// (its own pending enrollment) and the parent side (the pending
/// entry it looked up). It is a human comparison check only —
/// showing it approves nobody; approval fires only from the
/// parent's Allow button (`AppModel.approveNearbyJoin`).
final class ComparisonCodeTests: XCTestCase {

    private let fixedNow: UInt64 = 1_700_000_000
    private let vectorHex = "00112233445566778899aabbccddeeff"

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
                let reply = handler(request)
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

    private func pendingJoiner(code: String, name: String = "Alex") -> PendingJoiner {
        PendingJoiner(
            code: code,
            displayName: name,
            deviceLabel: "Kid iPhone",
            memberPubkey: String(repeating: "a", count: 64),
            devicePubkey: String(repeating: "b", count: 64),
            certHash: String(repeating: "c", count: 64),
            expiresAt: 4_102_444_800
        )
    }

    // MARK: Known-answer vector

    func testKnownAnswerVector() throws {
        XCTAssertEqual(
            ComparisonCode.digits(forPairingCodeHex: vectorHex), "420702")
        let bytes = try TinyWebHex.decode(vectorHex)
        XCTAssertEqual(bytes.count, 16)
        XCTAssertEqual(ComparisonCode.digits(codeBytes: bytes), "420702")
    }

    func testDigitsAreAlwaysSixWithLeadingZeros() {
        // Every valid code formats as exactly 6 digits.
        for hex in [
            vectorHex,
            "00000000000000000000000000000000",
            "ffffffffffffffffffffffffffffffff",
            "0123456789abcdeffedcba9876543210",
        ] {
            let digits = ComparisonCode.digits(forPairingCodeHex: hex)
            XCTAssertEqual(digits?.count, 6, hex)
            XCTAssertTrue(digits?.allSatisfy(\.isNumber) == true, hex)
        }
        // Not a 16-byte hex code: no code, never a guessed one.
        XCTAssertNil(ComparisonCode.digits(forPairingCodeHex: "pair42"))
        XCTAssertNil(ComparisonCode.digits(forPairingCodeHex: "00112233"))
        XCTAssertNil(ComparisonCode.digits(forPairingCodeHex: ""))
        XCTAssertNil(ComparisonCode.digits(codeBytes: Data(repeating: 0, count: 15)))
    }

    // MARK: Joiner side equals parent side

    func testPendingEntryCodeEqualsJoinerSideCode() throws {
        // Joiner side: this phone's own pending enrollment.
        let store = InMemoryEnrollmentStore()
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
            code: vectorHex,
            expiresAt: 4_102_444_800
        ))
        let client = stubClient { _ in (404, Data(#"{"error":"unexpected"}"#.utf8)) }
        let manager = EnrollmentManager(store: store, client: client, now: { self.fixedNow })

        // Parent side: the pending entry for the same enrollment.
        let pending = pendingJoiner(code: vectorHex)

        XCTAssertEqual(try manager.joinerComparisonCode(), "420702")
        XCTAssertEqual(pending.comparisonCode, "420702")
        XCTAssertEqual(pending.comparisonCode, try manager.joinerComparisonCode())
        XCTAssertEqual(
            ComparisonCode.digits(for: pending), try manager.joinerComparisonCode())
        let nearby = NearbyJoiner(
            pending: pending, peripheralId: UUID(), displayName: "Alex", rssi: -50)
        XCTAssertEqual(nearby.comparisonCode, "420702")
    }

    // MARK: Approval only fires from the button action

    @MainActor
    func testShowingCodeApprovesNobodyAndButtonFailureStaysOnRow() async throws {
        let store = InMemoryEnrollmentStore()
        let parentMember = try SodiumKit.generateSignKeyPair()
        let parentDevice = try SodiumKit.generateSignKeyPair()
        try store.saveMemberSeed(parentMember.seed)
        try store.saveDeviceSeed(parentDevice.seed)
        try store.saveMeta(EnrollmentMeta(
            displayName: "Parent",
            deviceLabel: "Parent iPhone",
            memberPubkey: parentMember.publicKey.twHex,
            devicePubkey: parentDevice.publicKey.twHex,
            phase: .enrolled
        ))
        var paths: [String] = []
        let client = stubClient { request in
            let path = request.url?.path ?? ""
            paths.append(path)
            if path.hasSuffix("/enroll/presence-challenge") {
                return (200, Data("""
                    {"nonce":"\(String(repeating: "ab", count: 32))","expires_at":4102444800}
                    """.utf8))
            }
            return (404, Data(#"{"error":"unexpected"}"#.utf8))
        }
        let manager = EnrollmentManager(store: store, client: client, now: { self.fixedNow })
        let sessions = GroupSessionManager(
            identityProvider: { try manager.identity() },
            stateFileURL: FileManager.default.temporaryDirectory
                .appendingPathComponent("tw-compare-\(UUID().uuidString).json")
        )
        let model = AppModel(
            enrollmentManager: manager,
            groupSessions: sessions,
            configuration: client.configuration
        )
        let pending = pendingJoiner(code: vectorHex)
        let nearby = NearbyJoiner(
            pending: pending, peripheralId: UUID(), displayName: "Alex", rssi: -50)

        // Remembering the joiner and deriving/showing both codes
        // must not run any presence exchange or approval.
        model.rememberPendingJoiner(pending)
        XCTAssertEqual(pending.comparisonCode, "420702")
        XCTAssertEqual(nearby.comparisonCode, "420702")
        XCTAssertFalse(paths.contains { $0.hasSuffix("/enroll/presence-challenge") })
        XCTAssertFalse(paths.contains { $0.hasSuffix("/enroll/approve") })
        XCTAssertNil(model.joinApprovalError(for: nearby))

        // The button action is the one approval path: it mints the
        // server challenge, then the exchange fails here (no
        // Bluetooth central in tests), so no approval is submitted
        // and the plain failure lands on this joiner's row with
        // the button left available to retry.
        await model.approveNearbyJoin(nearby)

        XCTAssertTrue(paths.contains { $0.hasSuffix("/enroll/presence-challenge") })
        XCTAssertFalse(paths.contains { $0.hasSuffix("/enroll/approve") })
        let rowError = try XCTUnwrap(model.joinApprovalError(for: nearby))
        XCTAssertFalse(rowError.isEmpty)
        XCTAssertFalse(model.isPresenceApproving)
        XCTAssertEqual(model.knownPendingJoiners.map(\.code), [vectorHex])
    }
}

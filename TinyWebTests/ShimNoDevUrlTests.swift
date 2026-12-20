import XCTest
@testable import TinyWeb

/// CB-7 (shim-no-dev-url-default, iOS slice): a blank/unset family
/// box URL is an unconfigured state that refuses wire/push
/// visibly — never a silent pointer at the dev box. Mirrors the
/// merged Android behavior (`NodeUrlGate`, main bd0c0c7): the
/// blank-build refusal itself is covered in
/// `SWP2Tests.testClientConfigurationFromInfoPlist`; here the
/// persisted-record reader, the client gate (transport never
/// called), and the AppModel visible refusal are proven.
final class ShimNoDevUrlTests: XCTestCase {

    override func setUp() {
        super.setUp()
        SodiumKit.initialize()
        TlsPinRejectionLog.shared.reset()
    }

    override func tearDown() {
        TlsPinRejectionLog.shared.reset()
        super.tearDown()
    }

    private final class CallCounter {
        var value = 0
    }

    private func identity(memberSeed: UInt8, deviceSeed: UInt8) throws -> TinyWebIdentity {
        TinyWebIdentity(
            member: try SodiumKit.signKeyPair(seed: twFill(memberSeed, 32)),
            device: try SodiumKit.signKeyPair(seed: twFill(deviceSeed, 32))
        )
    }

    private func countingClient(counter: CallCounter) -> TinyWebClient {
        TinyWebClient(
            configuration: TinyWebClientConfiguration(
                baseURL: URL(string: "https://node-a.test/api")!,
                apiKey: "unit-test-key"
            ),
            transport: { request in
                counter.value += 1
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 404,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"]
                )!
                return (Data(#"{"error":"unexpected"}"#.utf8), response)
            },
            now: { Date(timeIntervalSince1970: 1_700_000_000) }
        )
    }

    private func meta(
        phase: EnrollmentPhase, member: TWSignKeyPair, device: TWSignKeyPair
    ) -> EnrollmentMeta {
        EnrollmentMeta(
            displayName: "Ay Name", deviceLabel: "iPhone",
            memberPubkey: member.publicKey.twHex,
            devicePubkey: device.publicKey.twHex,
            phase: phase,
            code: phase == .pending ? "pair-x" : nil
        )
    }

    // MARK: Persisted URL reads unconfigured when blank/malformed

    func testBlankPersistedFamilyURLReadsUnconfigured() throws {
        let member = try SodiumKit.generateSignKeyPair()
        let device = try SodiumKit.generateSignKeyPair()
        let enrolledMeta = meta(phase: .enrolled, member: member, device: device)

        for blank in ["", "   ", "not a url", "ftp://box.example/api", "/api"] {
            let record = FamilyRecord(nodeURLString: blank, meta: enrolledMeta)
            XCTAssertNil(record.nodeURL, "stored URL \(blank.debugDescription) must read unconfigured")
        }

        let named = FamilyRecord(
            nodeURLString: "https://box.example/api", meta: enrolledMeta)
        XCTAssertEqual(named.nodeURL, URL(string: "https://box.example/api"))

        let lanNamed = FamilyRecord(
            nodeURLString: "http://192.168.1.20:8000/api", meta: enrolledMeta)
        XCTAssertEqual(lanNamed.nodeURL, URL(string: "http://192.168.1.20:8000/api"))
    }

    // MARK: Client gate refuses before transport

    func testClientWithMissingBaseURLRefusesBeforeTransport() async throws {
        let counter = CallCounter()
        let alice = try identity(memberSeed: 0xA1, deviceSeed: 0xA2)
        let client = TinyWebClient(
            configuration: TinyWebClientConfiguration(baseURL: nil, apiKey: "k"),
            identity: alice,
            transport: { request in
                counter.value += 1
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: nil
                )!
                return (Data(), response)
            }
        )

        do {
            _ = try await client.getUsers()
            XCTFail("expected missingBaseURL refusal")
        } catch let error as TinyWebClientError {
            XCTAssertEqual(error, .missingBaseURL)
        }
        XCTAssertEqual(counter.value, 0, "transport must never be called with no box named")
        XCTAssertEqual(
            FriendlyError.message(for: TinyWebClientError.missingBaseURL),
            TinyWebClientConfiguration.missingBaseURLMessage)
    }

    // MARK: AppModel refuses visibly (no signed client, no wire)

    @MainActor
    private func makeBlankURLModel(
        phase: EnrollmentPhase,
        parentInviteDefaults: UserDefaults = .standard
    ) throws -> (AppModel, CallCounter) {
        let families = FamilyStore.inMemory(
            legacyStore: InMemoryEnrollmentStore())
        let member = try SodiumKit.generateSignKeyPair()
        let device = try SodiumKit.generateSignKeyPair()
        let record = FamilyRecord(
            nodeURLString: "",
            meta: meta(phase: phase, member: member, device: device),
            memberSeed: member.seed, deviceSeed: device.seed)
        _ = try families.addFamily(record)

        let counter = CallCounter()
        let template = countingClient(counter: counter)
        let manager = templateManager(template: template)
        let scoped = manager.managerForFamily(
            store: families.store(for: record.id), nodeURL: record.nodeURL)
        let sessions = GroupSessionManager(
            identityProvider: { try scoped.identity() },
            stateFileURL: FileManager.default.temporaryDirectory
                .appendingPathComponent("tw-nodevurl-\(UUID().uuidString).json")
        )
        let model = AppModel(
            enrollmentManager: scoped,
            groupSessions: sessions,
            configuration: TinyWebClientConfiguration(baseURL: nil, apiKey: "unit-test-key"),
            familyStore: families,
            parentInviteDefaults: parentInviteDefaults
        )
        return (model, counter)
    }

    @MainActor
    private func templateManager(template: TinyWebClient) -> EnrollmentManager {
        EnrollmentManager(
            store: InMemoryEnrollmentStore(), client: template,
            now: { 1_700_000_000 })
    }

    @MainActor
    func testEnrolledModelWithBlankFamilyURLRefusesVisibly() async throws {
        let (model, counter) = try makeBlankURLModel(phase: .enrolled)
        await model.bootstrap()

        XCTAssertNil(model.configuration.baseURL)
        XCTAssertNil(model.signedClient)
        XCTAssertEqual(
            model.errorMessage,
            TinyWebClientConfiguration.missingBaseURLMessage)
        XCTAssertEqual(counter.value, 0, "no wire call may be attempted against an unnamed box")
    }

    @MainActor
    func testPendingModelWithBlankFamilyURLRefusesPollingVisibly() async throws {
        let (model, counter) = try makeBlankURLModel(phase: .pending)
        await model.bootstrap()

        XCTAssertNil(model.signedClient)
        XCTAssertEqual(
            model.errorMessage,
            TinyWebClientConfiguration.missingBaseURLMessage)
        XCTAssertEqual(counter.value, 0, "polling must never dial an unnamed box")
    }

    @MainActor
    func testStartParentInviteWithNoBoxNamedMintsAndPersistsNothing() async throws {
        let suite = "tw-nodevurl-invite-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        let (model, counter) = try makeBlankURLModel(
            phase: .enrolled, parentInviteDefaults: defaults)
        await model.bootstrap()

        model.lettingIn.startParentInvite()

        XCTAssertNil(
            model.lettingIn.parentInviteId,
            "no invite id may be minted with no box named")
        XCTAssertNil(model.lettingIn.parentInvitePayload)
        XCTAssertNil(model.lettingIn.parentInviteCreatedAt)
        XCTAssertEqual(
            model.errorMessage,
            TinyWebClientConfiguration.missingBaseURLMessage)
        XCTAssertTrue(
            defaults.dictionaryRepresentation().keys
                .allSatisfy { !$0.hasPrefix("parentInvite.v1") },
            "no invite state may be persisted with no box named")
        XCTAssertEqual(counter.value, 0, "no pending lookup may dial an unnamed box")
    }
}

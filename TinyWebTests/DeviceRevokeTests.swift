import XCTest
@testable import TinyWeb

/// Your devices (Settings): `loadMyDevices()` lists my own
/// devices through `GET /devices?member=`, and
/// `revokeMyDevice(_:)` revokes one of them through
/// `POST /devices/revoke` (member mode) and reloads. Both
/// "revoked" and "already_revoked" are success, failures are
/// plain words and never silent, and this phone's own device
/// can never be revoked from the app. All node calls go
/// through a stub transport, like SettingsTests.
final class DeviceRevokeTests: XCTestCase {

    override func setUp() {
        super.setUp()
        SodiumKit.initialize()
    }

    // MARK: Fixtures

    /// The stub box: founder setup plus a stateful devices list.
    private final class StubBox {
        var devices: [(pubkey: String, label: String, status: String)] = []
        var listStatus = 200
        var revokeStatus = 200
        var revokeResultStatus = "revoked"
        private(set) var listQueries: [String] = []
        private(set) var revokeBodies: [[String: Any]] = []

        func handle(_ request: URLRequest) -> (status: Int, body: Data) {
            let path = request.url?.path ?? ""
            if path.hasSuffix("/setup/status") {
                return (200, Data(#"{"fresh":true,"member_count":0}"#.utf8))
            }
            if path.hasSuffix("/setup/founder") {
                guard let body = request.httpBody,
                      let object = try? JSONSerialization.jsonObject(with: body),
                      let fields = object as? [String: Any],
                      let member = fields["member_pubkey"] as? String,
                      let device = fields["device_pubkey"] as? String else {
                    return (400, Data(#"{"error":"bad founder body"}"#.utf8))
                }
                return (200, Data("{\"member_pubkey\":\"\(member)\",\"device_pubkey\":\"\(device)\"}".utf8))
            }
            if path.hasSuffix("/devices/revoke") {
                guard let body = request.httpBody,
                      let object = try? JSONSerialization.jsonObject(with: body),
                      let fields = object as? [String: Any] else {
                    return (400, Data(#"{"error":"bad revoke body"}"#.utf8))
                }
                revokeBodies.append(fields)
                guard revokeStatus == 200 else {
                    return (revokeStatus, Data(#"{"error":"Internal Server Error"}"#.utf8))
                }
                let device = fields["device_pubkey"] as? String ?? ""
                let member = fields["member_pubkey"] as? String ?? ""
                if revokeResultStatus == "revoked" {
                    devices = devices.map {
                        $0.pubkey == device ? (pubkey: $0.pubkey, label: $0.label, status: "revoked") : $0
                    }
                }
                return (200, Data("{\"status\":\"\(revokeResultStatus)\",\"member_pubkey\":\"\(member)\",\"device_pubkey\":\"\(device)\"}".utf8))
            }
            if path.hasSuffix("/devices") {
                listQueries.append(request.url?.query ?? "")
                guard listStatus == 200 else {
                    return (listStatus, Data(#"{"error":"Internal Server Error"}"#.utf8))
                }
                let rows = devices.map {
                    "{\"device_pubkey\":\"\($0.pubkey)\",\"label\":\"\($0.label)\",\"status\":\"\($0.status)\",\"issued_at\":1,\"expires_at\":0,\"revoked_at\":null}"
                }.joined(separator: ",")
                return (200, Data("{\"devices\":[\(rows)]}".utf8))
            }
            return (404, Data(#"{"error":"unexpected"}"#.utf8))
        }
    }

    private func stubClient(box: StubBox) -> TinyWebClient {
        TinyWebClient(
            configuration: TinyWebClientConfiguration(
                baseURL: URL(string: "https://node.test/api")!,
                apiKey: "unit-test-key"
            ),
            transport: { request in
                let reply = box.handle(request)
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
    private func enrolledModel(box: StubBox) async -> AppModel {
        let store = InMemoryEnrollmentStore()
        let client = stubClient(box: box)
        let manager = EnrollmentManager(store: store, client: client, now: { 1_700_000_000 })
        let sessions = GroupSessionManager(
            identityProvider: { try manager.identity() },
            stateFileURL: FileManager.default.temporaryDirectory
                .appendingPathComponent("tw-devices-\(UUID().uuidString).json")
        )
        let model = AppModel(
            enrollmentManager: manager,
            groupSessions: sessions,
            configuration: client.configuration
        )
        model.displayNameDraft = "Founder Parent"
        model.deviceLabelDraft = "Parent iPhone"
        await model.submitFounderSetup()
        return model
    }

    private static let otherPubkey = String(repeating: "ab", count: 32)

    @MainActor
    private func enrolledModelWithTwoDevices(box: StubBox) async -> AppModel {
        let model = await enrolledModel(box: box)
        let mine = model.meta?.devicePubkey ?? ""
        box.devices = [
            (pubkey: mine, label: "Parent iPhone", status: "active"),
            (pubkey: Self.otherPubkey, label: "Old iPhone", status: "active"),
        ]
        return model
    }

    // MARK: Loading

    @MainActor
    func testLoadMyDevicesPublishesDevicesForMyMemberPubkey() async {
        let box = StubBox()
        let model = await enrolledModelWithTwoDevices(box: box)
        await model.loadMyDevices()
        XCTAssertNil(model.myDevicesError)
        XCTAssertFalse(model.isLoadingMyDevices)
        XCTAssertEqual(model.myDevices.map(\.device_pubkey),
                       [model.meta?.devicePubkey ?? "", Self.otherPubkey])
        XCTAssertEqual(box.listQueries, ["member=\(model.myPubkeyHex ?? "")"])
        let current = model.myDevices[0]
        let other = model.myDevices[1]
        XCTAssertTrue(model.isThisPhone(current))
        XCTAssertFalse(model.isThisPhone(other))
    }

    @MainActor
    func testLoadMyDevicesFailureIsAPlainErrorNotAnEmptyList() async {
        let box = StubBox()
        let model = await enrolledModelWithTwoDevices(box: box)
        box.listStatus = 500
        await model.loadMyDevices()
        XCTAssertEqual(model.myDevicesError, FriendlyError.boxNotAnswering)
        XCTAssertFalse(model.isLoadingMyDevices)
    }

    @MainActor
    func testLoadMyDevicesFailureKeepsTheLastGoodList() async {
        let box = StubBox()
        let model = await enrolledModelWithTwoDevices(box: box)
        await model.loadMyDevices()
        XCTAssertEqual(model.myDevices.count, 2)
        box.listStatus = 500
        await model.loadMyDevices()
        XCTAssertNotNil(model.myDevicesError)
        XCTAssertEqual(model.myDevices.count, 2,
                       "a failed reload must not masquerade as no devices")
    }

    // MARK: Revoking

    @MainActor
    func testRevokeMyDeviceRevokesAndReloadsTheList() async {
        let box = StubBox()
        let model = await enrolledModelWithTwoDevices(box: box)
        await model.loadMyDevices()
        let other = model.myDevices[1]
        await model.revokeMyDevice(other)
        XCTAssertNil(model.myDevicesError)
        XCTAssertEqual(box.revokeBodies.count, 1)
        XCTAssertEqual(box.revokeBodies.first?["member_pubkey"] as? String, model.myPubkeyHex)
        XCTAssertEqual(box.revokeBodies.first?["device_pubkey"] as? String, Self.otherPubkey)
        XCTAssertEqual(box.listQueries.count, 2, "the list reloads after a revoke")
        XCTAssertEqual(model.myDevices.first { $0.device_pubkey == Self.otherPubkey }?.status,
                       "revoked")
    }

    @MainActor
    func testRevokeMyDeviceTreatsAlreadyRevokedAsSuccess() async {
        let box = StubBox()
        let model = await enrolledModelWithTwoDevices(box: box)
        box.devices[1].status = "revoked"
        box.revokeResultStatus = "already_revoked"
        await model.loadMyDevices()
        let other = model.myDevices[1]
        await model.revokeMyDevice(other)
        XCTAssertNil(model.myDevicesError)
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(box.listQueries.count, 2, "the list reloads after a revoke")
    }

    @MainActor
    func testRevokeMyDeviceFailureSurfacesInPlainWords() async {
        let box = StubBox()
        let model = await enrolledModelWithTwoDevices(box: box)
        await model.loadMyDevices()
        let other = model.myDevices[1]
        box.revokeStatus = 500
        await model.revokeMyDevice(other)
        XCTAssertEqual(model.myDevicesError, FriendlyError.boxNotAnswering)
        XCTAssertEqual(model.errorMessage, FriendlyError.boxNotAnswering)
        XCTAssertEqual(box.listQueries.count, 1, "a refused revoke does not reload")
        XCTAssertEqual(model.myDevices.first { $0.device_pubkey == Self.otherPubkey }?.status,
                       "active")
    }

    @MainActor
    func testRevokingThisPhoneIsRefusedWithoutCallingTheBox() async {
        let box = StubBox()
        let model = await enrolledModelWithTwoDevices(box: box)
        await model.loadMyDevices()
        let current = model.myDevices[0]
        await model.revokeMyDevice(current)
        XCTAssertTrue(box.revokeBodies.isEmpty,
                      "the phone in your hand must never be revoked from the app")
        XCTAssertNotNil(model.myDevicesError)
    }
}

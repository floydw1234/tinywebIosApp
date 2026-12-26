import XCTest
@testable import TinyWeb

/// Device revocation (settled founder-only rule, Dec 2 2026):
/// the founder is the ONLY person who can revoke a member's
/// device. No self-revocation, no parent/super-user revocation,
/// and the founder is never a valid target, including by
/// themself. `loadMyDevices()` still lists my own devices
/// read-only through `GET /devices?member=`; revoking goes
/// through `AppModel.deviceList.revokeDevice(memberPubkey:device:)`
/// (`POST /devices/revoke`, founder mode) and reloads. Both
/// "revoked" and "already_revoked" are success, and every
/// refusal — local gating or the box's — is plain words and
/// never silent. All node calls go through a stub transport,
/// like SettingsTests.
final class DeviceRevokeTests: XCTestCase {

    override func setUp() {
        super.setUp()
        SodiumKit.initialize()
    }

    // MARK: Fixtures

    private static let otherMember = String(repeating: "cd", count: 32)
    private static let otherDevice = String(repeating: "ab", count: 32)

    /// The stub box: founder setup plus stateful device lists,
    /// family roles, and the permissions trio.
    private final class StubBox {
        var founderMember = ""
        var founderDevice = ""
        var myDevicesList: [(pubkey: String, label: String, status: String)] = []
        var otherDevicesList: [(pubkey: String, label: String, status: String)] = []
        var listStatus = 200
        var revokeStatus = 200
        var revokeError = "Internal Server Error"
        var revokeResultStatus = "revoked"
        private(set) var listQueries: [String] = []
        private(set) var householdLoads = 0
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
                founderMember = member
                founderDevice = device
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
                    return (revokeStatus, Data("{\"error\":\"\(revokeError)\"}".utf8))
                }
                let device = fields["device_pubkey"] as? String ?? ""
                let member = fields["member_pubkey"] as? String ?? ""
                if revokeResultStatus == "revoked" {
                    otherDevicesList = otherDevicesList.map {
                        $0.pubkey == device ? (pubkey: $0.pubkey, label: $0.label, status: "revoked") : $0
                    }
                    myDevicesList = myDevicesList.map {
                        $0.pubkey == device ? (pubkey: $0.pubkey, label: $0.label, status: "revoked") : $0
                    }
                }
                return (200, Data("{\"status\":\"\(revokeResultStatus)\",\"member_pubkey\":\"\(member)\",\"device_pubkey\":\"\(device)\"}".utf8))
            }
            if path.hasSuffix("/household/devices") {
                householdLoads += 1
                let founderRows = deviceRows(myDevicesList)
                let otherRows = deviceRows(otherDevicesList)
                let json = "{\"members\":["
                    + "{\"member\":\"\(founderMember)\",\"devices\":[\(founderRows)]},"
                    + "{\"member\":\"\(DeviceRevokeTests.otherMember)\",\"devices\":[\(otherRows)]}]}"
                return (200, Data(json.utf8))
            }
            if path.hasSuffix("/family/roles") {
                let json = "{\"members\":["
                    + "{\"member_pubkey\":\"\(founderMember)\",\"username\":\"Founder\",\"role\":\"founder\"},"
                    + "{\"member_pubkey\":\"\(DeviceRevokeTests.otherMember)\",\"username\":\"Kid\",\"role\":\"user\",\"capabilities\":{\"can_revoke_devices\":true}}]}"
                return (200, Data(json.utf8))
            }
            if path.hasSuffix("/family/visibility") {
                return (200, Data(#"{"settings":[],"monitoring_enabled":false}"#.utf8))
            }
            if path.hasSuffix("/family/monitoring") {
                return (200, Data("{\"enabled\":false,\"set_by\":\"\(founderMember)\",\"updated_at\":1}".utf8))
            }
            if path.hasSuffix("/devices") {
                listQueries.append(request.url?.query ?? "")
                guard listStatus == 200 else {
                    return (listStatus, Data(#"{"error":"Internal Server Error"}"#.utf8))
                }
                return (200, Data("{\"devices\":[\(deviceRows(myDevicesList))]}".utf8))
            }
            return (404, Data(#"{"error":"unexpected"}"#.utf8))
        }

        private func deviceRows(
            _ devices: [(pubkey: String, label: String, status: String)]
        ) -> String {
            devices.map {
                "{\"device_pubkey\":\"\($0.pubkey)\",\"label\":\"\($0.label)\",\"status\":\"\($0.status)\",\"issued_at\":1,\"expires_at\":0,\"revoked_at\":null}"
            }.joined(separator: ",")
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
        model.joining.displayNameDraft = "Founder Parent"
        model.joining.deviceLabelDraft = "Parent iPhone"
        await model.joining.submitFounderSetup()
        return model
    }

    @MainActor
    private func founderModelWithDevices(box: StubBox) async -> AppModel {
        let model = await enrolledModel(box: box)
        let mine = model.meta?.devicePubkey ?? ""
        box.myDevicesList = [
            (pubkey: mine, label: "Parent iPhone", status: "active"),
        ]
        box.otherDevicesList = [
            (pubkey: Self.otherDevice, label: "Kid iPhone", status: "active"),
        ]
        await model.people.loadFamilyPermissions()
        await model.loadHouseholdMembers()
        return model
    }

    // MARK: Loading my own devices (read-only)

    @MainActor
    func testLoadMyDevicesPublishesDevicesForMyMemberPubkey() async {
        let box = StubBox()
        let model = await founderModelWithDevices(box: box)
        await model.deviceList.loadMyDevices()
        XCTAssertNil(model.deviceList.myDevicesError)
        XCTAssertFalse(model.deviceList.isLoadingMyDevices)
        XCTAssertEqual(model.deviceList.myDevices.map(\.device_pubkey),
                       [model.meta?.devicePubkey ?? ""])
        XCTAssertEqual(box.listQueries, ["member=\(model.myPubkeyHex ?? "")"])
        XCTAssertTrue(model.isThisPhone(model.deviceList.myDevices[0]))
    }

    @MainActor
    func testLoadMyDevicesFailureIsAPlainErrorNotAnEmptyList() async {
        let box = StubBox()
        let model = await founderModelWithDevices(box: box)
        box.listStatus = 500
        await model.deviceList.loadMyDevices()
        XCTAssertEqual(model.deviceList.myDevicesError, FriendlyError.boxNotAnswering)
        XCTAssertFalse(model.deviceList.isLoadingMyDevices)
    }

    @MainActor
    func testLoadMyDevicesFailureKeepsTheLastGoodList() async {
        let box = StubBox()
        let model = await founderModelWithDevices(box: box)
        await model.deviceList.loadMyDevices()
        XCTAssertEqual(model.deviceList.myDevices.count, 1)
        box.listStatus = 500
        await model.deviceList.loadMyDevices()
        XCTAssertNotNil(model.deviceList.myDevicesError)
        XCTAssertEqual(model.deviceList.myDevices.count, 1,
                       "a failed reload must not masquerade as no devices")
    }

    // MARK: Founder revoking another member's device

    @MainActor
    func testFounderRevokesAnotherMembersDeviceAndReloads() async {
        let box = StubBox()
        let model = await founderModelWithDevices(box: box)
        XCTAssertEqual(model.myFamilyRole, .founder)
        let target = model.people.familyRoles.first { $0.member == Self.otherMember }!
        XCTAssertTrue(target.may(.revokeDevices))
        let device = model.householdDevices(forMember: Self.otherMember)[0]
        let loadsBefore = box.householdLoads
        let ok = await model.deviceList.revokeDevice(memberPubkey: Self.otherMember, device: device)
        XCTAssertTrue(ok)
        XCTAssertNil(model.deviceList.deviceRevokeError)
        XCTAssertEqual(box.revokeBodies.count, 1)
        XCTAssertEqual(box.revokeBodies.first?["member_pubkey"] as? String, Self.otherMember)
        XCTAssertEqual(box.revokeBodies.first?["device_pubkey"] as? String, Self.otherDevice)
        XCTAssertNil(box.revokeBodies.first?["parent_member_pubkey"],
                     "founder mode sends no parent authorization")
        XCTAssertGreaterThan(box.householdLoads, loadsBefore,
                             "the device list reloads after a revoke")
        XCTAssertEqual(
            model.householdDevices(forMember: Self.otherMember).first?.status, "revoked")
    }

    @MainActor
    func testFounderRevokeTreatsAlreadyRevokedAsSuccess() async {
        let box = StubBox()
        let model = await founderModelWithDevices(box: box)
        box.otherDevicesList[0].status = "revoked"
        box.revokeResultStatus = "already_revoked"
        await model.loadHouseholdMembers()
        let device = model.householdDevices(forMember: Self.otherMember)[0]
        let ok = await model.deviceList.revokeDevice(memberPubkey: Self.otherMember, device: device)
        XCTAssertTrue(ok)
        XCTAssertNil(model.deviceList.deviceRevokeError)
        XCTAssertNil(model.errorMessage)
    }

    @MainActor
    func testFounderRevokeRefusalSurfacesTheServerMessage() async {
        let box = StubBox()
        let model = await founderModelWithDevices(box: box)
        let device = model.householdDevices(forMember: Self.otherMember)[0]
        box.revokeStatus = 403
        box.revokeError = "Only the founder can revoke a device"
        let loadsBefore = box.householdLoads
        let ok = await model.deviceList.revokeDevice(memberPubkey: Self.otherMember, device: device)
        XCTAssertFalse(ok)
        XCTAssertEqual(model.deviceList.deviceRevokeError, "Only the founder can revoke a device")
        XCTAssertEqual(model.errorMessage, "Only the founder can revoke a device")
        XCTAssertEqual(box.householdLoads, loadsBefore,
                       "a refused revoke does not reload")
        XCTAssertEqual(
            model.householdDevices(forMember: Self.otherMember).first?.status, "active")
    }

    /// The box sends no yes for the founder's own devices.
    @MainActor
    func testNoYesFromTheBoxMeansNoRevoke() async {
        let box = StubBox()
        let model = await founderModelWithDevices(box: box)
        let founder = model.people.familyRoles.first { $0.role == .founder }!
        XCTAssertFalse(founder.may(.revokeDevices))
        XCTAssertTrue(founder.can.isEmpty, "nothing to open for this person")
    }

    // MARK: Client wire shape

    func testClientRevokeDevicePostsTargetMemberAndDeviceSigned() async throws {
        var seenPath: String?
        var seenMethod: String?
        var seenFields: [String: Any] = [:]
        var sawSignature = false
        let client = TinyWebClient(
            configuration: TinyWebClientConfiguration(
                baseURL: URL(string: "https://node.test/api")!,
                apiKey: "unit-test-key"
            ),
            identity: try identity(),
            transport: { request in
                seenPath = request.url?.path
                seenMethod = request.httpMethod
                sawSignature = request.value(forHTTPHeaderField: "X-Signature") != nil
                if let body = request.httpBody,
                   let object = try? JSONSerialization.jsonObject(with: body),
                   let fields = object as? [String: Any] {
                    seenFields = fields
                }
                let response = HTTPURLResponse(
                    url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"])!
                return (Data("{\"status\":\"revoked\",\"member_pubkey\":\"cc\",\"device_pubkey\":\"ab\"}".utf8), response)
            },
            now: { Date(timeIntervalSince1970: 1_700_000_000) }
        )
        let result = try await client.revokeDevice(
            memberPubkey: Self.otherMember, devicePubkey: Self.otherDevice)
        XCTAssertEqual(result.status, "revoked")
        XCTAssertEqual(seenPath, "/api/devices/revoke")
        XCTAssertEqual(seenMethod, "POST")
        XCTAssertTrue(sawSignature)
        XCTAssertEqual(seenFields["member_pubkey"] as? String, Self.otherMember)
        XCTAssertEqual(seenFields["device_pubkey"] as? String, Self.otherDevice)
        XCTAssertNil(seenFields["parent_member_pubkey"])
        // The box refuses without the founder's own authorization:
        // "Founder authorization required".
        let founder = try identity()
        XCTAssertEqual(seenFields["founder_member_pubkey"] as? String, founder.member.publicKey.twHex)
        XCTAssertEqual(seenFields["founder_device_pubkey"] as? String, founder.device.publicKey.twHex)
        XCTAssertEqual(seenFields["timestamp"] as? UInt64, 1_700_000_000)
        let digest = try Digests.deviceRevocationDigest(
            memberPubkey: TinyWebHex.decode(Self.otherMember),
            devicePubkey: TinyWebHex.decode(Self.otherDevice),
            revokedAt: 1_700_000_000, reason: XCTUnwrap(seenFields["reason"] as? String))
        XCTAssertTrue(SodiumKit.verifyDetached(
            signature: try TinyWebHex.decode(XCTUnwrap(seenFields["signature"] as? String)),
            message: digest, publicKey: founder.device.publicKey))
    }

    /// Worked out apart from the app, from the box's layout.
    func testTheRevocationDigestIsTheBoxs() throws {
        XCTAssertEqual(
            try Digests.deviceRevocationDigest(
                memberPubkey: twFill(0x11, 32), devicePubkey: twFill(0x22, 32),
                revokedAt: 1_700_000_000, reason: "lost").twHex,
            "848a989a31f30fb1cf6dd90c94356c71491c011294722d2216bada41050a151b")
    }

    private func identity() throws -> TinyWebIdentity {
        let member = try SodiumKit.signKeyPair(seed: twFill(0x71, 32))
        let device = try SodiumKit.signKeyPair(seed: twFill(0x72, 32))
        return TinyWebIdentity(member: member, device: device)
    }
}

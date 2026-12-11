import XCTest
@testable import TinyWeb

/// Device revocation (settled founder-only rule, Dec 2 2026):
/// the founder is the ONLY person who can revoke a member's
/// device. No self-revocation, no parent/super-user revocation,
/// and the founder is never a valid target, including by
/// themself. `loadMyDevices()` still lists my own devices
/// read-only through `GET /devices?member=`; revoking goes
/// through `AppModel.revokeDevice(memberPubkey:device:)`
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
                    + "{\"member_pubkey\":\"\(DeviceRevokeTests.otherMember)\",\"username\":\"Kid\",\"role\":\"user\"}]}"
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
        model.displayNameDraft = "Founder Parent"
        model.deviceLabelDraft = "Parent iPhone"
        await model.submitFounderSetup()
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
        await model.loadFamilyPermissions()
        await model.loadHouseholdMembers()
        return model
    }

    // MARK: Loading my own devices (read-only)

    @MainActor
    func testLoadMyDevicesPublishesDevicesForMyMemberPubkey() async {
        let box = StubBox()
        let model = await founderModelWithDevices(box: box)
        await model.loadMyDevices()
        XCTAssertNil(model.myDevicesError)
        XCTAssertFalse(model.isLoadingMyDevices)
        XCTAssertEqual(model.myDevices.map(\.device_pubkey),
                       [model.meta?.devicePubkey ?? ""])
        XCTAssertEqual(box.listQueries, ["member=\(model.myPubkeyHex ?? "")"])
        XCTAssertTrue(model.isThisPhone(model.myDevices[0]))
    }

    @MainActor
    func testLoadMyDevicesFailureIsAPlainErrorNotAnEmptyList() async {
        let box = StubBox()
        let model = await founderModelWithDevices(box: box)
        box.listStatus = 500
        await model.loadMyDevices()
        XCTAssertEqual(model.myDevicesError, FriendlyError.boxNotAnswering)
        XCTAssertFalse(model.isLoadingMyDevices)
    }

    @MainActor
    func testLoadMyDevicesFailureKeepsTheLastGoodList() async {
        let box = StubBox()
        let model = await founderModelWithDevices(box: box)
        await model.loadMyDevices()
        XCTAssertEqual(model.myDevices.count, 1)
        box.listStatus = 500
        await model.loadMyDevices()
        XCTAssertNotNil(model.myDevicesError)
        XCTAssertEqual(model.myDevices.count, 1,
                       "a failed reload must not masquerade as no devices")
    }

    // MARK: Gating (mirrors the monitoring master switch)

    func testOnlyTheFounderCanRevokeAndNeverTheFounder() {
        let founder = FamilyMemberRole(member: "aa", role: .founder)
        let superUser = FamilyMemberRole(member: "bb", role: .superUser)
        let member = FamilyMemberRole(member: "cc", role: .user)
        let fledgling = FamilyMemberRole(member: "dd", role: .fledgling)
        XCTAssertTrue(FamilyPermissions.canRevokeDevices(viewerRole: .founder))
        XCTAssertFalse(FamilyPermissions.canRevokeDevices(viewerRole: .superUser))
        XCTAssertFalse(FamilyPermissions.canRevokeDevices(viewerRole: .user))
        XCTAssertFalse(FamilyPermissions.canRevokeDevices(viewerRole: .fledgling))
        XCTAssertFalse(FamilyPermissions.canRevokeDevices(viewerRole: nil))
        XCTAssertTrue(FamilyPermissions.canRevokeDevice(
            viewerRole: .founder, viewerMember: "aa", target: superUser))
        XCTAssertTrue(FamilyPermissions.canRevokeDevice(
            viewerRole: .founder, viewerMember: "aa", target: member))
        XCTAssertTrue(FamilyPermissions.canRevokeDevice(
            viewerRole: .founder, viewerMember: "aa", target: fledgling))
        XCTAssertFalse(FamilyPermissions.canRevokeDevice(
            viewerRole: .founder, viewerMember: "aa", target: founder),
            "the founder is never a revoke target, even by themself")
        XCTAssertFalse(FamilyPermissions.canRevokeDevice(
            viewerRole: .superUser, viewerMember: "bb", target: member),
            "no parent/super-user revocation")
        XCTAssertFalse(FamilyPermissions.canRevokeDevice(
            viewerRole: .user, viewerMember: "cc", target: member),
            "no self-revocation")
        XCTAssertFalse(FamilyPermissions.canRevokeDevice(
            viewerRole: nil, viewerMember: nil, target: member))
    }

    // MARK: Founder revoking another member's device

    @MainActor
    func testFounderRevokesAnotherMembersDeviceAndReloads() async {
        let box = StubBox()
        let model = await founderModelWithDevices(box: box)
        XCTAssertTrue(model.isFamilyFounder)
        let target = model.familyRoles.first { $0.member == Self.otherMember }!
        XCTAssertTrue(model.canRevokeDevice(target: target))
        let device = model.householdDevices(forMember: Self.otherMember)[0]
        let loadsBefore = box.householdLoads
        let ok = await model.revokeDevice(memberPubkey: Self.otherMember, device: device)
        XCTAssertTrue(ok)
        XCTAssertNil(model.deviceRevokeError)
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
        let ok = await model.revokeDevice(memberPubkey: Self.otherMember, device: device)
        XCTAssertTrue(ok)
        XCTAssertNil(model.deviceRevokeError)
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
        let ok = await model.revokeDevice(memberPubkey: Self.otherMember, device: device)
        XCTAssertFalse(ok)
        XCTAssertEqual(model.deviceRevokeError, "Only the founder can revoke a device")
        XCTAssertEqual(model.errorMessage, "Only the founder can revoke a device")
        XCTAssertEqual(box.householdLoads, loadsBefore,
                       "a refused revoke does not reload")
        XCTAssertEqual(
            model.householdDevices(forMember: Self.otherMember).first?.status, "active")
    }

    @MainActor
    func testFounderIsNeverARevokeTargetEvenByThemself() async {
        let box = StubBox()
        let model = await founderModelWithDevices(box: box)
        let founder = model.familyRoles.first { $0.role == .founder }!
        XCTAssertFalse(model.canRevokeDevice(target: founder))
        let ownDevice = model.householdDevices(forMember: founder.member)[0]
        let ok = await model.revokeDevice(memberPubkey: founder.member, device: ownDevice)
        XCTAssertFalse(ok)
        XCTAssertTrue(box.revokeBodies.isEmpty,
                      "the founder's own device must never be revoked from the app")
        XCTAssertNotNil(model.deviceRevokeError)
        XCTAssertNotNil(model.errorMessage)
    }

    @MainActor
    func testRevokeWithoutLoadedFounderRoleIsRefusedLocally() async {
        let box = StubBox()
        let model = await enrolledModel(box: box)
        // Roles were never loaded, so the viewer is not known to
        // be the founder: the gate stays closed, like the
        // monitoring master switch with no role loaded.
        let device = NodeDevice(
            device_pubkey: Self.otherDevice, label: "Kid iPhone", status: "active",
            issued_at: 1, expires_at: 0, revoked_at: nil)
        let ok = await model.revokeDevice(memberPubkey: Self.otherMember, device: device)
        XCTAssertFalse(ok)
        XCTAssertTrue(box.revokeBodies.isEmpty)
        XCTAssertEqual(model.deviceRevokeError, "Only the founder can revoke a device.")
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
        XCTAssertNil(seenFields["signature"])
    }

    private func identity() throws -> TinyWebIdentity {
        let member = try SodiumKit.signKeyPair(seed: twFill(0x71, 32))
        let device = try SodiumKit.signKeyPair(seed: twFill(0x72, 32))
        return TinyWebIdentity(member: member, device: device)
    }
}

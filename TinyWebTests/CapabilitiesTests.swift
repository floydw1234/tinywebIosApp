import Foundation
import XCTest
@testable import TinyWeb

/// Screens show what the box says each person may do (Dec 18, 2026).
/// The phone never works it out from roles.
final class CapabilitiesTests: XCTestCase {
    override func setUp() { super.setUp(); SodiumKit.initialize() }

    // MARK: Reading the flags

    func testMissingFlagsMeanNotAllowed() throws {
        let bare = try JSONDecoder().decode(
            FamilyMonitoring.self, from: Data(#"{"enabled":true}"#.utf8))
        XCTAssertNil(bare.capabilities)
        XCTAssertFalse(bare.may(.change))
        let some = try JSONDecoder().decode(
            FamilyMonitoring.self,
            from: Data(#"{"enabled":true,"capabilities":{"can_use":true,"can_change":false,"can_fly":true}}"#.utf8))
        XCTAssertEqual(some.can, Capabilities([.use]))
    }

    func testAMembersFlagsAreTheirsAlone() throws {
        let reply = try JSONDecoder().decode(FamilyRolesResponse.self, from: Data(#"""
            {"members":[
              {"member_pubkey":"aa","role":"founder","capabilities":{"assignable_roles":[],"can_remove":false}},
              {"member_pubkey":"bb","role":"user","capabilities":{"assignable_roles":["user","fledgling"],"can_remove":true}}
            ]}
            """#.utf8))
        XCTAssertTrue(reply.members[0].can.isEmpty)
        XCTAssertEqual(reply.members[1].can, Capabilities([.remove], assignableRoles: [.user, .fledgling]))
    }

    // MARK: Asking again

    private final class Box: @unchecked Sendable {
        var me = ""
        var myRole = "user"
        /// What the box says now, to everything.
        var yes = false
        var asked: [String] = []
        /// The TV as the box last had it; a posted state is accepted.
        var tv: String?

        func handle(_ request: URLRequest) -> (Int, String) {
            let path = String((request.url?.path ?? "").dropFirst("/api".count))
            asked.append("\(request.httpMethod ?? "") \(path)")
            switch path {
            case "/family/roles":
                return (200, #"{"members":[{"member_pubkey":"\#(me)","role":"\#(myRole)"}]}"#)
            case "/family/visibility": return (200, #"{"visibility":[],"monitoring_enabled":false}"#)
            case "/family/monitoring":
                return (200, #"{"enabled":false,"capabilities":{"can_use":\#(yes),"can_change":\#(yes)}}"#)
            case "/family/remote-add":
                return (200, #"{"enabled":false,"capabilities":{"can_change":\#(yes),"can_invite":\#(yes)}}"#)
            case "/household/config":
                return (200, #"{"household_name":"Mine","capabilities":{"can_represent_family":\#(yes)}}"#)
            case "/announcements": return (200, #"{"announcements":[],"capabilities":{"can_post":\#(yes)}}"#)
            case "/chores":
                return (200, #"{"chores":[{"chore_id":"1","title":"Tidy","kid_pubkey":"ab","repeat":"none","state":"open","created_at":1,"creator_pubkey":"cd","capabilities":{"can_mark_done":\#(yes)}}],"capabilities":{"can_manage":\#(yes)}}"#)
            case "/watch/tv": return tv.map { (200, $0) } ?? (404, #"{"error":"unexpected"}"#)
            case "/content/submit" where tv != nil: return (200, #"{"ok":true,"blob_id":"ab"}"#)
            case "/content/submit":
                return (403, #"{"error":"Only a parent may post a house announcement","code":"parent_only"}"#)
            default: return (404, #"{"error":"unexpected"}"#)
            }
        }
    }

    @MainActor
    private func makeModel(_ box: Box) async throws -> AppModel {
        let member = try SodiumKit.generateSignKeyPair()
        let device = try SodiumKit.generateSignKeyPair()
        box.me = member.publicKey.twHex
        let client = TinyWebClient(
            configuration: TinyWebClientConfiguration(
                baseURL: URL(string: "https://home.test/api")!, apiKey: "k"),
            transport: { request in
                let reply = box.handle(request)
                return (Data(reply.1.utf8), HTTPURLResponse(
                    url: request.url!, statusCode: reply.0, httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"])!)
            },
            now: { Date(timeIntervalSince1970: 1_700_000_000) })
        let families = FamilyStore.inMemory(legacyStore: nil)
        let record = FamilyRecord(
            nodeURLString: "https://home.test/api",
            meta: EnrollmentMeta(
                displayName: "Me", deviceLabel: "Phone", memberPubkey: box.me,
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
                    .appendingPathComponent("tw-can-\(UUID().uuidString).json")),
            configuration: client.configuration, familyStore: families)
        await model.bootstrap()
        await model.people.loadFamilyPermissions()
        await model.choreChart.loadChores()
        await model.intercom.loadAnnouncements()
        return model
    }

    /// Waits for work the model started on its own.
    @MainActor
    private func eventually(
        _ what: String, file: StaticString = #filePath, line: UInt = #line, _ holds: () -> Bool
    ) async {
        for _ in 0..<500 where !holds() { try? await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(holds(), what, file: file, line: line)
    }

    @MainActor
    private func everythingIsAllowed(_ model: AppModel) -> Bool {
        model.intercom.announcementsCan.may(.post) && model.choreChart.choresCan.may(.manage)
            && model.choreChart.chores.first?.may(.markDone) == true
            && model.houseCan.may(.representFamily) && model.remoteInvites.remoteAddCan.may(.invite)
            && model.people.familyMonitoring?.may(.use) == true
    }

    @MainActor
    func testARefusalShowsTheBoxsWordsAndAsksAgain() async throws {
        let box = Box()
        let model = try await makeModel(box)
        XCTAssertFalse(everythingIsAllowed(model))
        box.yes = true
        await model.intercom.postAnnouncement(text: "dinner")
        await eventually("asked again") { everythingIsAllowed(model) }
        XCTAssertEqual(model.intercom.intercomNotice, "Only a parent may post a house announcement",
                       "asking again must not wipe the reason")
    }

    @MainActor
    func testANewRoleAsksAgainAndTheSameRoleDoesNot() async throws {
        let box = Box()
        let model = try await makeModel(box)
        box.asked = []
        await model.people.loadFamilyPermissions()
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertFalse(box.asked.contains("GET /chores"), "\(box.asked)")
        box.myRole = "super_user"
        box.yes = true
        await model.people.loadFamilyPermissions()
        await eventually("asked again") { everythingIsAllowed(model) }
    }

    @MainActor
    func testComingBackToTheAppAsksAgain() async throws {
        let box = Box()
        let model = try await makeModel(box)
        let phone = PhoneModel(first: model)
        box.asked = []
        box.yes = true
        phone.setAppActive(false)
        phone.setAppActive(true)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertFalse(box.asked.contains("GET /chores"), "a pulled-down notification is not leaving")
        phone.setAppActive(false)
        phone.enteredBackground()
        phone.setAppActive(true)
        await eventually("asked again") { everythingIsAllowed(model) }
    }

    /// Taking the remote puts it on this phone, and what this person
    /// may do survives until the next poll.
    @MainActor
    func testTakingTheRemotePutsItOnThisPhone() async throws {
        let box = Box()
        let model = try await makeModel(box)
        let kid = String(repeating: "ab", count: 32)
        box.tv = #"{"capabilities":{"can_take_remote":true},"item_id":"\#(String(repeating: "07", count: 16))","status":"paused","position_seconds":42,"playback_rate":1.5,"stamped_at":1,"remote_member_pubkey":"\#(kid)","remote_device_pubkey":"\#(kid)","session_id":"\#(String(repeating: "22", count: 16))","updated_at":1}"#
        await model.tv.loadTV()
        XCTAssertEqual(model.tv.tvState?.may(.takeRemote), true)
        XCTAssertFalse(model.tv.iHoldTVRemote)
        await model.tv.takeTVRemote()
        XCTAssertNil(model.tv.tvNotice)
        XCTAssertEqual(model.tv.tvState?.remote_member_pubkey, box.me)
        XCTAssertEqual(model.tv.tvState?.remote_device_pubkey, model.meta?.devicePubkey)
        XCTAssertTrue(model.tv.iHoldTVRemote)
        XCTAssertEqual(model.tv.tvState?.status, "paused", "playback is left as it was")
        XCTAssertEqual(model.tv.tvState?.position_seconds, 42)
        XCTAssertEqual(model.tv.tvState?.playback_rate, 1.5)
        XCTAssertEqual(model.tv.tvState?.may(.takeRemote), true)
    }

    // MARK: No local rules

    /// Who may do what is read from the box. The one role check left in
    /// the model decides whose key signs the neighborhood roster.
    func testNoScreenWorksOutWhoMayDoWhat() throws {
        let ui = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("TinyWeb/UI")
        let files = try FileManager.default.contentsOfDirectory(at: ui, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
        XCTAssertGreaterThan(files.count, 30)
        for file in files {
            let source = try String(contentsOf: file, encoding: .utf8)
            let uses = source.components(separatedBy: "isFamilyFounder").count - 1
            let allowed = ["AppModel.swift": 1, "RosterPushModel.swift": 2][file.lastPathComponent] ?? 0
            XCTAssertEqual(uses, allowed, file.lastPathComponent)
            XCTAssertFalse(source.contains(".isAdmin"), file.lastPathComponent)
        }
    }
}

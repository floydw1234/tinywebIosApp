import XCTest
@testable import TinyWeb

/// Roles, monitoring and remote invites on this phone: what they send
/// to the box and show, whichever class holds the code.
final class PeopleAndInvitesModelTests: XCTestCase {
    private let kid = String(repeating: "bb", count: 32)

    private func sent(_ box: PretendBox, _ what: String) throws -> [[String: Any]] {
        try box.sent.filter { $0.what == what }.map {
            try XCTUnwrap(JSONSerialization.jsonObject(with: $0.body) as? [String: Any])
        }
    }

    // MARK: People

    /// A founder with one kid, monitoring switched on.
    @MainActor
    private func founder(_ box: PretendBox) async throws -> AppModel {
        let (model, me) = try await box.phone()
        box.answer("/family/roles", #"""
        {"members":[{"member":"\#(me)","role":"founder"},
        {"member":"\#(kid)","role":"user","capabilities":{"can_monitor":true}}]}
        """#)
        box.answer("/family/monitoring", #"{"enabled":true,"capabilities":{"can_use":true}}"#)
        box.answer("/family/visibility", #"""
        {"monitoring_enabled":true,"settings":[
        {"member":"\#(kid)","level":"none","effective_level":"none","monitored":false}]}
        """#)
        await model.loadFamilyPermissions()
        XCTAssertNil(model.familyPermissionsError)
        XCTAssertEqual(model.familyRoles.count, 2)
        return model
    }

    @MainActor
    func testRolesAndSettingsChangeTogetherOrNotAtAll() async throws {
        let box = PretendBox()
        let model = try await founder(box)
        XCTAssertEqual(model.familyVisibility.map(\.member), [kid])
        XCTAssertTrue(model.visibilityMonitoringEnabled)
        box.answer("/family/roles", #"{"members":[]}"#)
        box.broken = ["/family/visibility"]
        await model.loadFamilyPermissions()
        XCTAssertNotNil(model.familyPermissionsError)
        XCTAssertEqual(model.familyRoles.count, 2)
        XCTAssertEqual(model.familyVisibility.count, 1)
        XCTAssertFalse(model.isLoadingFamilyPermissions)
    }

    @MainActor
    func testTheMonitoredSwitchCarriesTheLevelItHas() async throws {
        let box = PretendBox()
        let model = try await founder(box)
        box.reply(to: "PUT /family/visibility", 200, #"{"member_pubkey":"\#(kid)","level":"none","monitored":true}"#)
        await model.setFamilyMonitored(member: kid, monitored: true)
        let body = try XCTUnwrap(sent(box, "PUT /family/visibility").first)
        XCTAssertEqual(body["member_pubkey"] as? String, kid)
        XCTAssertEqual(body["level"] as? String, "none")
        XCTAssertEqual(body["monitored"] as? Bool, true)
        XCTAssertNil(model.familyPermissionsError)

        let stranger = String(repeating: "cc", count: 32)
        await model.setFamilyMonitored(member: stranger, monitored: true)
        XCTAssertEqual(model.familyPermissionsError, "That person's settings have not loaded yet.")
        XCTAssertEqual(try sent(box, "PUT /family/visibility").count, 1)
    }

    @MainActor
    func testMonitoringBeingOffIsANoteNotAnError() async throws {
        let box = PretendBox()
        let model = try await founder(box)
        box.reply(to: "PUT /family/visibility", 403, #"{"error":"Monitoring is disabled"}"#)
        await model.setFamilyVisibility(member: kid, level: .none)
        XCTAssertEqual(model.familyVisibilityNotice, FamilyVisibilityPresentation.dormantNote)
        XCTAssertNil(model.familyPermissionsError)
    }

    @MainActor
    func testMonitoringIsOnlySentWhenItChanges() async throws {
        let box = PretendBox()
        let model = try await founder(box)
        await model.setFamilyMonitoring(enabled: true)
        XCTAssertTrue(box.sent.isEmpty)
        await model.setFamilyMonitoring(enabled: false)
        XCTAssertEqual(try sent(box, "PUT /family/monitoring").count, 1)
        XCTAssertFalse(model.isChangingFamilyMonitoring)
    }

    @MainActor
    func testFlagsAreCountedOnlyForPeopleThisPersonMayMonitor() async throws {
        let box = PretendBox()
        let model = try await founder(box)
        box.answer("/monitoring/flags", #"{"member_pubkey":"\#(kid)","level":"full","flags":[]}"#)
        await model.loadMonitoringFlagCounts()
        XCTAssertEqual(model.monitoringFlagCounts, [kid: 0])
        XCTAssertEqual(box.asked.filter { $0.hasPrefix("/monitoring") }, ["/monitoring/flags?member=\(kid)"])
    }

    // MARK: Remote invites

    @MainActor
    func testAnInviteGivesALinkAndThreeWords() async throws {
        let box = PretendBox()
        let model = try await box.phone().model
        await model.createRemoteInvite(role: .fledgling, kind: .resident, sponsorHex: nil)
        XCTAssertEqual(model.remoteInviteError, "Pick a sponsor for the fledgling first.")
        XCTAssertTrue(box.sent.isEmpty)

        await model.createRemoteInvite(role: .user, kind: .resident, sponsorHex: nil)
        XCTAssertNil(model.remoteInviteError)
        let body = try XCTUnwrap(sent(box, "POST /enroll/remote-invite").first)
        XCTAssertEqual(body["role"] as? String, "user")
        XCTAssertEqual(body["household_id"] as? String, model.activeFamilyId)
        let words = try XCTUnwrap(model.remoteInviteWords)
        XCTAssertEqual(words.count, 3)
        XCTAssertNotNil(model.remoteInviteLink)
        let id = try XCTUnwrap(model.remoteInviteStatus?.invite_id)
        XCTAssertEqual(body["invite_id"] as? String, id)
        XCTAssertFalse(box.sent.contains { sent in
            words.contains { String(decoding: sent.body, as: UTF8.self).contains("\"\($0)\"") }
        }, "the words never go to the box")

        model.hideRemoteInviteWords()
        XCTAssertNil(model.remoteInviteWords)
        await model.cancelRemoteInvite()
        XCTAssertEqual(try sent(box, "POST /enroll/remote-invite/cancel").first?["invite_id"] as? String, id)
        XCTAssertNil(model.remoteInviteStatus)
        XCTAssertNil(model.remoteInviteLink)
        await model.cancelRemoteInvite()
        XCTAssertEqual(model.remoteInviteError, "There is no open invite to cancel.")
    }

    @MainActor
    func testAnInviteAlreadyOpenIsShownInstead() async throws {
        let box = PretendBox()
        let model = try await box.phone().model
        box.reply(to: "POST /enroll/remote-invite", 409, #"{"error":"An invite is already open"}"#)
        box.answer("/enroll/remote-invite", #"""
        {"invite_id":"000102030405060708090a0b0c0d0e0f","role":"user","sealed_payload":"abcd",
        "failed_attempts":0,"failed_attempts_max":5}
        """#)
        await model.createRemoteInvite(role: .user, kind: .resident, sponsorHex: nil)
        XCTAssertEqual(model.remoteInviteError, "An invite is already open")
        XCTAssertNil(model.remoteInviteWords)
        XCTAssertEqual(model.remoteInviteStatus?.invite_id, "000102030405060708090a0b0c0d0e0f")
        XCTAssertNotNil(model.remoteInviteLink)
    }

    @MainActor
    func testTheOpenInviteIsReadOnlyByWhoMayInvite() async throws {
        let box = PretendBox()
        let model = try await box.phone().model
        box.answer("/family/remote-add", #"{"enabled":true}"#)
        await model.loadRemoteInviteState()
        XCTAssertEqual(model.remoteAddEnabled, true)
        XCTAssertFalse(box.asked.contains("/enroll/remote-invite"))
        box.answer("/family/remote-add", #"{"enabled":true,"capabilities":{"can_invite":true}}"#)
        await model.loadRemoteInviteState()
        XCTAssertTrue(model.remoteAddCan.may(.invite))
        XCTAssertTrue(box.asked.contains("/enroll/remote-invite"))
        XCTAssertNil(model.remoteInviteStatus)
        XCTAssertNil(model.remoteInviteError)
    }
}

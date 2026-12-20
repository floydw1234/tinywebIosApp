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
        await model.people.loadFamilyPermissions()
        XCTAssertNil(model.people.familyPermissionsError)
        XCTAssertEqual(model.people.familyRoles.count, 2)
        return model
    }

    @MainActor
    func testRolesAndSettingsChangeTogetherOrNotAtAll() async throws {
        let box = PretendBox()
        let model = try await founder(box)
        XCTAssertEqual(model.people.familyVisibility.map(\.member), [kid])
        XCTAssertTrue(model.people.visibilityMonitoringEnabled)
        box.answer("/family/roles", #"{"members":[]}"#)
        box.broken = ["/family/visibility"]
        await model.people.loadFamilyPermissions()
        XCTAssertNotNil(model.people.familyPermissionsError)
        XCTAssertEqual(model.people.familyRoles.count, 2)
        XCTAssertEqual(model.people.familyVisibility.count, 1)
        XCTAssertFalse(model.people.isLoadingFamilyPermissions)
    }

    @MainActor
    func testTheMonitoredSwitchCarriesTheLevelItHas() async throws {
        let box = PretendBox()
        let model = try await founder(box)
        box.reply(to: "PUT /family/visibility", 200, #"{"member_pubkey":"\#(kid)","level":"none","monitored":true}"#)
        await model.people.setFamilyMonitored(member: kid, monitored: true)
        let body = try XCTUnwrap(sent(box, "PUT /family/visibility").first)
        XCTAssertEqual(body["member_pubkey"] as? String, kid)
        XCTAssertEqual(body["level"] as? String, "none")
        XCTAssertEqual(body["monitored"] as? Bool, true)
        XCTAssertNil(model.people.familyPermissionsError)

        let stranger = String(repeating: "cc", count: 32)
        await model.people.setFamilyMonitored(member: stranger, monitored: true)
        XCTAssertEqual(model.people.familyPermissionsError, "That person's settings have not loaded yet.")
        XCTAssertEqual(try sent(box, "PUT /family/visibility").count, 1)
    }

    @MainActor
    func testMonitoringBeingOffIsANoteNotAnError() async throws {
        let box = PretendBox()
        let model = try await founder(box)
        box.reply(to: "PUT /family/visibility", 403, #"{"error":"Monitoring is disabled"}"#)
        await model.people.setFamilyVisibility(member: kid, level: .none)
        XCTAssertEqual(model.people.familyVisibilityNotice, FamilyVisibilityPresentation.dormantNote)
        XCTAssertNil(model.people.familyPermissionsError)
    }

    @MainActor
    func testMonitoringIsOnlySentWhenItChanges() async throws {
        let box = PretendBox()
        let model = try await founder(box)
        await model.people.setFamilyMonitoring(enabled: true)
        XCTAssertTrue(box.sent.isEmpty)
        await model.people.setFamilyMonitoring(enabled: false)
        XCTAssertEqual(try sent(box, "PUT /family/monitoring").count, 1)
        XCTAssertFalse(model.people.isChangingFamilyMonitoring)
    }

    @MainActor
    func testFlagsAreCountedOnlyForPeopleThisPersonMayMonitor() async throws {
        let box = PretendBox()
        let model = try await founder(box)
        box.answer("/monitoring/flags", #"{"member_pubkey":"\#(kid)","level":"full","flags":[]}"#)
        await model.people.loadMonitoringFlagCounts()
        XCTAssertEqual(model.people.monitoringFlagCounts, [kid: 0])
        XCTAssertEqual(box.asked.filter { $0.hasPrefix("/monitoring") }, ["/monitoring/flags?member=\(kid)"])
    }

    // MARK: Remote invites

    @MainActor
    func testAnInviteGivesALinkAndThreeWords() async throws {
        let box = PretendBox()
        let model = try await box.phone().model
        await model.remoteInvites.createRemoteInvite(role: .fledgling, kind: .resident, sponsorHex: nil)
        XCTAssertEqual(model.remoteInvites.remoteInviteError, "Pick a sponsor for the fledgling first.")
        XCTAssertTrue(box.sent.isEmpty)

        await model.remoteInvites.createRemoteInvite(role: .user, kind: .resident, sponsorHex: nil)
        XCTAssertNil(model.remoteInvites.remoteInviteError)
        let body = try XCTUnwrap(sent(box, "POST /enroll/remote-invite").first)
        XCTAssertEqual(body["role"] as? String, "user")
        XCTAssertEqual(body["household_id"] as? String, model.activeFamilyId)
        let words = try XCTUnwrap(model.remoteInvites.remoteInviteWords)
        XCTAssertEqual(words.count, 3)
        XCTAssertNotNil(model.remoteInvites.remoteInviteLink)
        let id = try XCTUnwrap(model.remoteInvites.remoteInviteStatus?.invite_id)
        XCTAssertEqual(body["invite_id"] as? String, id)
        XCTAssertFalse(box.sent.contains { sent in
            words.contains { String(decoding: sent.body, as: UTF8.self).contains("\"\($0)\"") }
        }, "the words never go to the box")

        model.remoteInvites.hideRemoteInviteWords()
        XCTAssertNil(model.remoteInvites.remoteInviteWords)
        await model.remoteInvites.cancelRemoteInvite()
        XCTAssertEqual(try sent(box, "POST /enroll/remote-invite/cancel").first?["invite_id"] as? String, id)
        XCTAssertNil(model.remoteInvites.remoteInviteStatus)
        XCTAssertNil(model.remoteInvites.remoteInviteLink)
        await model.remoteInvites.cancelRemoteInvite()
        XCTAssertEqual(model.remoteInvites.remoteInviteError, "There is no open invite to cancel.")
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
        await model.remoteInvites.createRemoteInvite(role: .user, kind: .resident, sponsorHex: nil)
        XCTAssertEqual(model.remoteInvites.remoteInviteError, "An invite is already open")
        XCTAssertNil(model.remoteInvites.remoteInviteWords)
        XCTAssertEqual(model.remoteInvites.remoteInviteStatus?.invite_id, "000102030405060708090a0b0c0d0e0f")
        XCTAssertNotNil(model.remoteInvites.remoteInviteLink)
    }

    @MainActor
    func testTheOpenInviteIsReadOnlyByWhoMayInvite() async throws {
        let box = PretendBox()
        let model = try await box.phone().model
        box.answer("/family/remote-add", #"{"enabled":true}"#)
        await model.remoteInvites.loadRemoteInviteState()
        XCTAssertEqual(model.remoteInvites.remoteAddEnabled, true)
        XCTAssertFalse(box.asked.contains("/enroll/remote-invite"))
        box.answer("/family/remote-add", #"{"enabled":true,"capabilities":{"can_invite":true}}"#)
        await model.remoteInvites.loadRemoteInviteState()
        XCTAssertTrue(model.remoteInvites.remoteAddCan.may(.invite))
        XCTAssertTrue(box.asked.contains("/enroll/remote-invite"))
        XCTAssertNil(model.remoteInvites.remoteInviteStatus)
        XCTAssertNil(model.remoteInvites.remoteInviteError)
    }
}

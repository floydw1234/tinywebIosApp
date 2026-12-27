import Foundation
import XCTest
@testable import TinyWeb

/// The one request runner (Dec 18, 2026): an action that cannot
/// reach the box says so on screen. It never returns quietly.
final class BoxRequestTests: XCTestCase {

    /// A phone with no signed connection to any box.
    @MainActor
    private func unconnectedModel() -> AppModel {
        let client = TinyWebClient(
            configuration: TinyWebClientConfiguration(
                baseURL: URL(string: "https://node.test/api")!,
                apiKey: "unit-test-key"),
            transport: { request in
                XCTFail("nothing may be sent without a signed client: \(request)")
                throw URLError(.badURL)
            },
            now: { Date(timeIntervalSince1970: 1_700_000_000) })
        let manager = EnrollmentManager(
            store: InMemoryEnrollmentStore(), client: client, now: { 1_700_000_000 })
        let sessions = GroupSessionManager(
            identityProvider: { try manager.identity() },
            stateFileURL: FileManager.default.temporaryDirectory
                .appendingPathComponent("tw-boxrequest-\(UUID().uuidString).json"))
        let model = AppModel(
            enrollmentManager: manager, groupSessions: sessions,
            configuration: client.configuration)
        XCTAssertNil(model.signedClient)
        model.errorMessage = nil
        return model
    }

    @MainActor
    func testMissingConnectionIsAFailureAndTheWorkNeverRuns() async {
        let model = unconnectedModel()
        var ran = false
        let sent = await model.request { _ in ran = true }
        XCTAssertFalse(sent)
        XCTAssertFalse(ran)
        XCTAssertEqual(model.errorMessage, "Not connected to the family box.")
    }

    @MainActor
    func testFailureGoesToTheScreensOwnSpotWhenItHasOne() async {
        let model = unconnectedModel()
        var shown: Error?
        let sent = await model.request(failing: { shown = $0 }) { _ in }
        XCTAssertFalse(sent)
        XCTAssertEqual(shown as? BoxRequestError, .notConnected)
        XCTAssertNil(model.errorMessage)
    }

    /// A silent stop here used to lose the message.
    @MainActor
    func testSendingAMessageWithoutAConnectionSaysSo() async {
        let model = unconnectedModel()
        let member = String(repeating: "ab", count: 32)
        let sent = await model.messages.sendDirectMessage(to: member, text: "hello").value
        XCTAssertFalse(sent)
        XCTAssertEqual(model.messages.directThread(with: member).map(\.text), ["hello"])
        XCTAssertEqual(
            Array(model.messages.sendStatuses(inChatWith: member).values), [.notDelivered(FriendlyError.notConnected)])
    }

    @MainActor
    func testActionsWithoutAConnectionSaySo() async {
        let member = String(repeating: "ab", count: 32)
        let model = unconnectedModel()

        await model.messages.createGroup(name: "Cousins", memberPubkeys: [member])
        XCTAssertEqual(model.errorMessage, FriendlyError.notConnected)
        model.errorMessage = nil
        await model.messages.addGroupMember(groupId: "g", memberPubkey: member)
        XCTAssertEqual(model.errorMessage, FriendlyError.notConnected)
        model.errorMessage = nil
        await model.messages.toggleReaction(targetId: "t", context: "c", emoji: "👍")
        XCTAssertEqual(model.errorMessage, FriendlyError.notConnected)

        await model.people.setFamilyRole(member: member, role: .user)
        XCTAssertEqual(model.people.familyPermissionsError, FriendlyError.notConnected)
        let removed = await model.people.removeFamilyMember(member: member)
        XCTAssertFalse(removed)
        await model.remoteInvites.setRemoteAdd(enabled: true)
        XCTAssertEqual(model.remoteInvites.remoteInviteError, FriendlyError.notConnected)
        await model.intercom.postAnnouncement(text: "dinner")
        XCTAssertEqual(model.intercom.intercomNotice, FriendlyError.notConnected)
        await model.choreChart.createChore(title: "Tidy", kidPubkeyHex: member, repeatKind: .none)
        XCTAssertEqual(model.choreChart.choreNotice, FriendlyError.notConnected)
        model.choreChart.choreNotice = nil
        await model.choreChart.markChoreDone(NodeChore(
            chore_id: "1", title: "Tidy", kid_pubkey: member, repeatValue: "none", state: "open"))
        XCTAssertEqual(model.choreChart.choreNotice, FriendlyError.notConnected)
        let revoked = await model.deviceList.revokeDevice(memberPubkey: member, device: NodeDevice(
            device_pubkey: member, label: "Phone", status: "active",
            issued_at: 1, expires_at: 0, revoked_at: nil))
        XCTAssertFalse(revoked)
        XCTAssertEqual(model.deviceList.deviceRevokeError, FriendlyError.notConnected)
        await model.backup.removeBackupKey()
        XCTAssertEqual(model.backup.backupKeyError, FriendlyError.notConnected)
        // The composer clears on true, so a failure must say false.
        let commented = await model.photoWall.sendFeedComment(blobIdHex: member, text: "nice")
        XCTAssertFalse(commented)
        XCTAssertEqual(model.photoWall.feedCommentErrors[member], FriendlyError.notConnected)
    }

    /// Typed text goes only after the box has it (Dec 18, 2026).
    func testNoComposerClearsItsTextBeforeTheBoxAnswers() throws {
        let ui = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("TinyWeb/UI")
        let composers = [
            ("PhotoWallViews.swift", "photoWall.sendFeedComment(", "commentText"),
            ("GameViews.swift", "gameRoom.sendGameChat(", "chatText"),
            ("PromptGameBoardView.swift", "gameRoom.postPromptGuess(", "guess"),
            ("TelephoneBoardView.swift", "gameRoom.postTelephonePhrase(", "phrase"),
            ("WatchViews.swift", "tv.sendCouchChat(", "draft"),
        ]
        for (file, call, field) in composers {
            let source = try String(contentsOf: ui.appendingPathComponent(file), encoding: .utf8)
            XCTAssertTrue(source.contains("if await model.\(call)"), "\(file) must wait for the answer")
            XCTAssertTrue(source.contains("\(field) == sent"), "\(file) must keep newer typing")
        }
    }

    /// Background loads still stop quietly without a client; they are
    /// the next slice. Nothing new may join this list, and no action
    /// a person taps may be on it.
    func testNoNewSilentStopWithoutAClient() throws {
        let stillQuiet: Set<String> = [
            "fetchPromptDrawing", "fetchTelephoneDrawing",
            "fetchWallPhotoImage", "loadAnnouncements", "loadBackupKeyStatus",
            "loadChores", "loadConversations", "loadCouchChat",
            "loadDirectThread", "loadEvents", "loadFamilyPermissions",
            "loadFeedComments", "loadGroups",
            "loadHouseRecentMessages", "loadHouseholdMembers", "loadLocations",
            "loadMonitoringFlagCounts", "loadMyDevices", "loadReactions",
            "loadRemoteInviteState", "loadRsvps", "loadSyncStatus",
            "loadTV", "loadUsers", "loadWatch",
            "mergeFeedCommentsFromRecent", "performRefreshAll", "pollCallSignalsOnce",
            "postCallStatsIfNeeded", "posterData", "publishCurrentLocation",
            "pushTokenInvalidated", "refreshFamilyConfig", "refreshGameRoomLobbyPresence",
            "refreshGroupCallNotes", "refreshMissedNotes", "refreshPhotoPosts",
            "refreshRemoteInviteStatus", "registerPendingPushToken", "reloadGames",
            "rereadPermissions",
            "saveWatchProgress", "setCouchSeat",
        ]
        let ui = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("TinyWeb/UI")
        let models = try FileManager.default.contentsOfDirectory(at: ui, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasSuffix("Model.swift") }
        XCTAssertGreaterThan(models.count, 4)
        let lines = try models.flatMap {
            try String(contentsOf: $0, encoding: .utf8).components(separatedBy: "\n")
        }
        let name = try NSRegularExpression(pattern: #"\bfunc (\w+)"#)
        var function = ""
        var quiet: Set<String> = []
        for (index, line) in lines.enumerated() {
            let whole = NSRange(line.startIndex..., in: line)
            if let match = name.firstMatch(in: line, range: whole),
               let range = Range(match.range(at: 1), in: line) {
                function = String(line[range])
            }
            guard line.contains("guard"), line.contains("signedClient"), !line.contains("===") else { continue }
            // The guard's else may sit a few lines further down.
            let statement = lines[index..<min(index + 5, lines.count)].joined(separator: " ")
            guard let stop = statement.range(of: "else {") else { continue }
            let body = statement[stop.upperBound...].trimmingCharacters(in: .whitespaces)
            if body.hasPrefix("return }") || body.hasPrefix("return nil }") || body.hasPrefix("return false }") {
                quiet.insert(function)
            }
        }
        XCTAssertEqual(quiet.subtracting(stillQuiet), [], "use request { client in … } instead")
        XCTAssertEqual(stillQuiet.subtracting(quiet), [], "already converted: take it off the list")
    }
}

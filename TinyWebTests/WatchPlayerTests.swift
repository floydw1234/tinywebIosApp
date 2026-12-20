import XCTest
@testable import TinyWeb

/// Watch player slice 1 (Jellyfin chrome): pure helpers — skip
/// clamping, track-menu model, chrome auto-hide/lock reducer —
/// plus the AppModel resume seam for turnOnTV/changeTVItem.
final class WatchPlayerTests: XCTestCase {

    override func setUp() {
        super.setUp()
        SodiumKit.initialize()
    }

    // MARK: Skip clamping

    func testSkipClampingDouble() {
        XCTAssertEqual(PlayerSeekMath.clampedSkip(current: 100.0, delta: -10, runtime: 3600), 90)
        XCTAssertEqual(PlayerSeekMath.clampedSkip(current: 100.0, delta: 30, runtime: 3600), 130)
        XCTAssertEqual(PlayerSeekMath.clampedSkip(current: 5.0, delta: -10, runtime: 3600), 0)
        XCTAssertEqual(PlayerSeekMath.clampedSkip(current: 3590.0, delta: 30, runtime: 3600), 3600)
        XCTAssertEqual(PlayerSeekMath.clampedSkip(current: 3600.0, delta: 30, runtime: 3600), 3600)
        // Unknown runtime clamps only at 0.
        XCTAssertEqual(PlayerSeekMath.clampedSkip(current: 5.0, delta: -10, runtime: 0), 0)
        XCTAssertEqual(PlayerSeekMath.clampedSkip(current: 5.0, delta: 30, runtime: 0), 35)
    }

    func testSkipClampingSeconds() {
        XCTAssertEqual(PlayerSeekMath.clampedSkip(current: UInt64(100), delta: -10, runtime: 3600), 90)
        XCTAssertEqual(PlayerSeekMath.clampedSkip(current: UInt64(100), delta: 30, runtime: 3600), 130)
        XCTAssertEqual(PlayerSeekMath.clampedSkip(current: UInt64(5), delta: -10, runtime: 3600), 0)
        XCTAssertEqual(PlayerSeekMath.clampedSkip(current: UInt64(3595), delta: 30, runtime: 3600), 3600)
    }

    // MARK: Track menu model

    func testCaptionsMenuHasOffPlusOptions() {
        let entries = TrackMenuModel.entries(kind: .captions, optionNames: ["English", "Spanish"], selectedIndex: nil)
        XCTAssertEqual(entries.map(\.title), ["Off", "English", "Spanish"])
        XCTAssertEqual(entries.map(\.isSelected), [true, false, false])
        XCTAssertNil(TrackMenuModel.selection(for: entries[0]))
        XCTAssertEqual(TrackMenuModel.selection(for: entries[1]), 0)
        XCTAssertEqual(TrackMenuModel.selection(for: entries[2]), 1)
    }

    func testCaptionsMenuMarksSelectedOption() {
        let entries = TrackMenuModel.entries(kind: .captions, optionNames: ["English", "Spanish"], selectedIndex: 1)
        XCTAssertEqual(entries.map(\.isSelected), [false, false, true])
    }

    func testAudioMenuHasNoOff() {
        let entries = TrackMenuModel.entries(kind: .audio, optionNames: ["English", "French"], selectedIndex: 0)
        XCTAssertEqual(entries.map(\.title), ["English", "French"])
        XCTAssertEqual(entries.map(\.isSelected), [true, false])
        XCTAssertEqual(TrackMenuModel.selection(for: entries[1]), 1)
        XCTAssertTrue(TrackMenuModel.entries(kind: .audio, optionNames: [], selectedIndex: nil).isEmpty)
        // Captions with no options still offers Off alone.
        XCTAssertEqual(TrackMenuModel.entries(kind: .captions, optionNames: [], selectedIndex: nil).map(\.title), ["Off"])
    }

    // MARK: Chrome state reducer

    func testAutoHideOnlyWhilePlayingUnlockedAfterDelay() {
        let t0 = Date(timeIntervalSince1970: 1_000)
        var chrome = PlayerChromeState(now: t0)
        XCTAssertFalse(chrome.shouldAutoHide(isPlaying: true, isSeeking: false, now: t0.addingTimeInterval(3.9)))
        XCTAssertTrue(chrome.shouldAutoHide(isPlaying: true, isSeeking: false, now: t0.addingTimeInterval(4)))
        // Paused / standing by never auto-hides.
        XCTAssertFalse(chrome.shouldAutoHide(isPlaying: false, isSeeking: false, now: t0.addingTimeInterval(60)))
        // Scrubbing holds the chrome.
        XCTAssertFalse(chrome.shouldAutoHide(isPlaying: true, isSeeking: true, now: t0.addingTimeInterval(60)))
        // Interaction restarts the clock.
        chrome.noteInteraction(now: t0.addingTimeInterval(50))
        XCTAssertFalse(chrome.shouldAutoHide(isPlaying: true, isSeeking: false, now: t0.addingTimeInterval(53)))
        XCTAssertTrue(chrome.shouldAutoHide(isPlaying: true, isSeeking: false, now: t0.addingTimeInterval(54)))
        // Chat open holds the chrome.
        chrome.isChatOpen = true
        XCTAssertFalse(chrome.shouldAutoHide(isPlaying: true, isSeeking: false, now: t0.addingTimeInterval(500)))
    }

    func testTapToggleShowsChromeAndRestartsAutoHideClock() {
        let t0 = Date(timeIntervalSince1970: 3_000)
        var chrome = PlayerChromeState(now: t0)
        // Chrome auto-hides after 4s of playback; the clock is now stale.
        chrome.isChromeVisible = false
        let tapAt = t0.addingTimeInterval(100)
        XCTAssertFalse(chrome.shouldAutoHide(isPlaying: true, isSeeking: false, now: tapAt)) // already hidden
        chrome.toggleChrome(now: tapAt) // single tap on the video
        XCTAssertTrue(chrome.isChromeVisible)
        // The tap must restart the clock, or the auto-hide loop
        // re-hides the chrome immediately (William's Dec 9 verdict).
        XCTAssertEqual(chrome.lastInteraction, tapAt)
        XCTAssertFalse(chrome.shouldAutoHide(isPlaying: true, isSeeking: false, now: tapAt.addingTimeInterval(3.9)))
        XCTAssertTrue(chrome.shouldAutoHide(isPlaying: true, isSeeking: false, now: tapAt.addingTimeInterval(4)))
        // Tap again hides; while locked a tap is a no-op (see lock test).
        chrome.toggleChrome(now: tapAt.addingTimeInterval(1))
        XCTAssertFalse(chrome.isChromeVisible)
    }

    func testLockHidesChromeAndBlocksToggleUntilUnlock() {
        let t0 = Date(timeIntervalSince1970: 2_000)
        var chrome = PlayerChromeState(now: t0)
        chrome.setLocked(true, now: t0)
        XCTAssertTrue(chrome.isLocked)
        XCTAssertFalse(chrome.isChromeVisible)
        XCTAssertFalse(chrome.shouldAutoHide(isPlaying: true, isSeeking: false, now: t0.addingTimeInterval(500)))
        chrome.toggleChrome() // no-op while locked
        XCTAssertFalse(chrome.isChromeVisible)
        chrome.noteInteraction(now: t0.addingTimeInterval(10)) // locked: stays hidden
        XCTAssertFalse(chrome.isChromeVisible)
        chrome.setLocked(false, now: t0.addingTimeInterval(20))
        XCTAssertFalse(chrome.isLocked)
        XCTAssertTrue(chrome.isChromeVisible)
        chrome.toggleChrome()
        XCTAssertFalse(chrome.isChromeVisible)
    }

    // MARK: Not-ready watchdog (dead stream must not be silent)

    func testNotReadyWatchdogUsesFiveSecondTimeoutAndExactMessage() {
        XCTAssertEqual(PlayerStartWatchdog.timeout, 5)
        XCTAssertEqual(PlayerStartWatchdog.notReadyMessage,
                       "Playback never started — the stream did not answer")
    }

    func testNotReadyWatchdogFiresOnlyForStuckUnknownAtOrPastTimeout() {
        // Just before the deadline: still waiting, no error.
        XCTAssertFalse(PlayerStartWatchdog.shouldReportNotReady(readiness: .unknown, elapsed: 4.9))
        XCTAssertFalse(PlayerStartWatchdog.shouldReportNotReady(readiness: .unknown, elapsed: 0))
        // At and past the deadline, stuck in .unknown: report.
        XCTAssertTrue(PlayerStartWatchdog.shouldReportNotReady(readiness: .unknown, elapsed: 5))
        XCTAssertTrue(PlayerStartWatchdog.shouldReportNotReady(readiness: .unknown, elapsed: 30))
        // A healthy stream that became ready never reports.
        XCTAssertFalse(PlayerStartWatchdog.shouldReportNotReady(readiness: .readyToPlay, elapsed: 30))
        // A failed item already reports via the .failed path.
        XCTAssertFalse(PlayerStartWatchdog.shouldReportNotReady(readiness: .failed, elapsed: 30))
    }

    func testNotReadyWatchdogStartedAtNowForm() {
        let t0 = Date(timeIntervalSince1970: 4_000)
        XCTAssertFalse(PlayerStartWatchdog.shouldReportNotReady(
            readiness: .unknown, startedAt: t0, now: t0.addingTimeInterval(4.9)))
        XCTAssertTrue(PlayerStartWatchdog.shouldReportNotReady(
            readiness: .unknown, startedAt: t0, now: t0.addingTimeInterval(5)))
        XCTAssertFalse(PlayerStartWatchdog.shouldReportNotReady(
            readiness: .readyToPlay, startedAt: t0, now: t0.addingTimeInterval(60)))
    }

    func testPlayerFailureLogNamesDomainCodeAndURLPath() {
        let line = PlayerStartWatchdog.failureLog(
            domain: "AVFoundationErrorDomain", code: -11800, urlPath: "/api/watch/stream/abc")
        XCTAssertTrue(line.contains("domain=AVFoundationErrorDomain"))
        XCTAssertTrue(line.contains("code=-11800"))
        XCTAssertTrue(line.contains("path=/api/watch/stream/abc"))
        // Empty path still names a hop, never a blank.
        XCTAssertTrue(PlayerStartWatchdog.failureLog(domain: "D", code: 1, urlPath: "").contains("path=/"))
    }

    // MARK: Resume seam (AppModel, stub transport)

    private final class ResumeCapture {
        var submitBodies: [Data] = []
        var progressJSON = #"{"progress":[],"count":0}"#
    }

    private let itemIdHex = "00112233445566778899aabbccddeeff"
    private var movieItem: NodeWatchItem {
        NodeWatchItem(item_id: itemIdHex, title: "Film", kind: "movie",
                      runtime_seconds: 3600, media_blob_id: "aa", poster_blob_id: "", format: "mp4")
    }

    private func stubClient(capture: ResumeCapture) -> TinyWebClient {
        TinyWebClient(
            configuration: TinyWebClientConfiguration(
                baseURL: URL(string: "https://node.test/api")!, apiKey: "unit-test-key"),
            transport: { request in
                let path = request.url?.path ?? ""
                let reply: (Int, Data)
                if path.hasSuffix("/setup/status") {
                    reply = (200, Data(#"{"fresh":true,"member_count":0}"#.utf8))
                } else if path.hasSuffix("/setup/founder") {
                    guard let body = request.httpBody,
                          let object = try? JSONSerialization.jsonObject(with: body),
                          let fields = object as? [String: Any],
                          let member = fields["member_pubkey"] as? String,
                          let device = fields["device_pubkey"] as? String else {
                        reply = (400, Data(#"{"error":"bad founder body"}"#.utf8))
                        let response = HTTPURLResponse(url: request.url!, statusCode: reply.0, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
                        return (reply.1, response)
                    }
                    reply = (200, Data("{\"member_pubkey\":\"\(member)\",\"device_pubkey\":\"\(device)\"}".utf8))
                } else if path.hasSuffix("/watch/items") {
                    reply = (200, Data("{\"items\":[{\"item_id\":\"\(self.itemIdHex)\",\"title\":\"Film\",\"kind\":\"movie\",\"show_title\":\"\",\"season\":0,\"episode\":0,\"runtime_seconds\":3600,\"media_blob_id\":\"aa\",\"poster_blob_id\":\"\",\"format\":\"mp4\",\"added_by_member_pubkey\":\"mm\",\"added_by_device_pubkey\":\"dd\",\"created_at\":1,\"updated_at\":2}],\"count\":1}".utf8))
                } else if path.hasSuffix("/watch/progress") {
                    reply = (200, Data(capture.progressJSON.utf8))
                } else if path.hasSuffix("/content/submit") {
                    capture.submitBodies.append(request.httpBody ?? Data())
                    reply = (200, Data("ok".utf8))
                } else {
                    reply = (404, Data(#"{"error":"unexpected"}"#.utf8))
                }
                let response = HTTPURLResponse(url: request.url!, statusCode: reply.0, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
                return (reply.1, response)
            },
            now: { Date(timeIntervalSince1970: 1_700_000_000) }
        )
    }

    @MainActor
    private func enrolledModel(capture: ResumeCapture) async -> AppModel {
        let store = InMemoryEnrollmentStore()
        let client = stubClient(capture: capture)
        let manager = EnrollmentManager(store: store, client: client, now: { 1_700_000_000 })
        let sessions = GroupSessionManager(
            identityProvider: { try manager.identity() },
            stateFileURL: FileManager.default.temporaryDirectory
                .appendingPathComponent("tw-player-\(UUID().uuidString).json"))
        let model = AppModel(enrollmentManager: manager, groupSessions: sessions, configuration: client.configuration)
        model.joining.displayNameDraft = "Founder Parent"
        model.joining.deviceLabelDraft = "Parent iPhone"
        await model.joining.submitFounderSetup()
        return model
    }

    @MainActor
    func testTurnOnTVResumesAtSavedPosition() async throws {
        let capture = ResumeCapture()
        capture.progressJSON = "{\"progress\":[{\"item_id\":\"\(itemIdHex)\",\"member_pubkey\":\"me\",\"position_seconds\":300,\"watched\":false,\"updated_at\":99}],\"count\":1}"
        let model = await enrolledModel(capture: capture)
        await model.tv.loadWatch()
        XCTAssertEqual(model.tv.tvStartPositionSeconds(for: movieItem), 300)
        await model.tv.turnOnTV(item: movieItem)
        let record = try XCTUnwrap(capture.submitBodies.last.map { try TV.state(inEnvelopeBytes: $0) })
        XCTAssertEqual(record.status, "playing")
        XCTAssertEqual(record.positionSeconds, 300)
        XCTAssertEqual(model.tv.tvState?.position_seconds, 300)
    }

    @MainActor
    func testTurnOnTVStartsAtZeroWhenWatchedOrNoProgress() async throws {
        // Watched rows resume at 0 (Watch.resumePositionSeconds rule).
        let watched = ResumeCapture()
        watched.progressJSON = "{\"progress\":[{\"item_id\":\"\(itemIdHex)\",\"member_pubkey\":\"me\",\"position_seconds\":300,\"watched\":true,\"updated_at\":99}],\"count\":1}"
        let watchedModel = await enrolledModel(capture: watched)
        await watchedModel.tv.loadWatch()
        XCTAssertEqual(watchedModel.tv.tvStartPositionSeconds(for: movieItem), 0)
        await watchedModel.tv.turnOnTV(item: movieItem)
        let watchedRecord = try XCTUnwrap(watched.submitBodies.last.map { try TV.state(inEnvelopeBytes: $0) })
        XCTAssertEqual(watchedRecord.positionSeconds, 0)

        // No progress row at all also starts at 0.
        let fresh = ResumeCapture()
        let freshModel = await enrolledModel(capture: fresh)
        await freshModel.tv.loadWatch()
        XCTAssertEqual(freshModel.tv.tvStartPositionSeconds(for: movieItem), 0)
    }

    @MainActor
    func testChangeTVItemResumesAtSavedPosition() async throws {
        let capture = ResumeCapture()
        capture.progressJSON = "{\"progress\":[{\"item_id\":\"\(itemIdHex)\",\"member_pubkey\":\"me\",\"position_seconds\":450,\"watched\":false,\"updated_at\":99}],\"count\":1}"
        let model = await enrolledModel(capture: capture)
        await model.tv.loadWatch()
        await model.tv.changeTVItem(item: movieItem)
        let record = try XCTUnwrap(capture.submitBodies.last.map { try TV.state(inEnvelopeBytes: $0) })
        XCTAssertEqual(record.status, "playing")
        XCTAssertEqual(record.positionSeconds, 450)
    }
}

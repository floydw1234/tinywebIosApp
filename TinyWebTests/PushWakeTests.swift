import XCTest
@testable import TinyWeb

/// VoIP push wake-ups: token hex coding, the registration
/// request shape, and the wake decision (invite found vs none,
/// no double-ring). Stub transport only — no live node, no
/// PushKit delivery (that needs a physical phone).
final class PushWakeTests: XCTestCase {

    override func setUp() {
        super.setUp()
        SodiumKit.initialize()
    }

    private static let fingerprint = "SHA-256 D2:FA:0E:C3:22:59:5E:14:95:69:92:3D:13:B4:84:24:2C:C2:19:C4:8F:36:E6:2F:28:FE:DB:BB:7E:32:81:25"

    private var audioSDP: String {
        "v=0\r\no=- 461 2 IN IP4 127.0.0.1\r\ns=-\r\nt=0 0\r\n"
            + "a=fingerprint:\(Self.fingerprint.lowercased())\r\n"
            + "m=audio 9 UDP/TLS/RTP/SAVPF 111\r\na=mid:0\r\n"
    }

    private var videoSDP: String {
        audioSDP + "m=video 9 UDP/TLS/RTP/SAVPF 96\r\na=mid:1\r\n"
    }

    private func invite(
        callId: String = "00112233445566778899aabbccddeeff",
        fromMember: String = "aa",
        payload: String? = nil,
        createdAt: UInt64 = 1_700_000_000
    ) -> NodeCallSignal {
        NodeCallSignal(
            call_id: callId, kind: "invite",
            from_member_pubkey: fromMember, from_device_pubkey: "bb",
            media_fingerprint: Self.fingerprint,
            payload: payload ?? audioSDP, created_at: createdAt
        )
    }

    private func followUp(
        kind: String,
        callId: String = "00112233445566778899aabbccddeeff",
        fromMember: String = "aa",
        createdAt: UInt64 = 1_700_000_005
    ) -> NodeCallSignal {
        NodeCallSignal(
            call_id: callId, kind: kind,
            from_member_pubkey: fromMember, from_device_pubkey: "bb",
            created_at: createdAt
        )
    }

    // MARK: Token hex encoding

    func testTokenHexIsLowercase() {
        XCTAssertEqual(
            PushWake.tokenHex(Data([0x00, 0xAB, 0xFF, 0x10, 0x5C])),
            "00abff105c"
        )
        XCTAssertEqual(PushWake.tokenHex(Data()), "")
        XCTAssertEqual(
            PushWake.tokenHex(Data([0xDE, 0xAD, 0xBE, 0xEF])),
            "deadbeef"
        )
    }

    func testTokenPrefixIsEightHexDigitsOnly() {
        XCTAssertEqual(PushWake.tokenPrefix("0123456789abcdef"), "01234567")
        XCTAssertEqual(PushWake.tokenPrefix("abc"), "abc")
        XCTAssertEqual(PushWake.tokenPrefix(""), "")
    }

    func testRegistrationConstantsMatchDevBuilds() {
        XCTAssertEqual(PushPlatform.calls.rawValue, "apns")
        XCTAssertEqual(PushPlatform.notices.rawValue, "apns-alert")
        // Dev builds: aps-environment is development, so the box
        // must be told "sandbox".
        XCTAssertEqual(PushWake.apnsEnvironment, "sandbox")
    }

    // MARK: Registration request shape (stub transport)

    private func identity() throws -> TinyWebIdentity {
        let member = try SodiumKit.signKeyPair(seed: twFill(0x71, 32))
        let device = try SodiumKit.signKeyPair(seed: twFill(0x72, 32))
        return TinyWebIdentity(member: member, device: device)
    }

    private func stubClient(
        handler: @escaping (URLRequest) -> (status: Int, body: Data)
    ) -> TinyWebClient {
        TinyWebClient(
            configuration: TinyWebClientConfiguration(
                baseURL: URL(string: "https://node.test/api")!,
                apiKey: "unit-test-key"
            ),
            transport: { request in
                let reply = stubTurn.withLock { handler(request) }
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

    private func jsonFields(_ request: URLRequest) -> [String: Any] {
        guard let body = request.httpBody,
              let object = try? JSONSerialization.jsonObject(with: body),
              let fields = object as? [String: Any] else { return [:] }
        return fields
    }

    func testRegisterPushTokenRequestShape() async throws {
        var seen: URLRequest?
        let client = stubClient { request in
            seen = request
            return (200, Data("{}".utf8))
        }.withIdentity(try identity())
        let id = try identity()
        try await client.registerPushToken(tokenHex: "00abff105c")
        let request = try XCTUnwrap(seen)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.path, "/api/push/register")
        let fields = jsonFields(request)
        XCTAssertEqual(fields["platform"] as? String, "apns")
        XCTAssertEqual(fields["token"] as? String, "00abff105c")
        XCTAssertEqual(fields["environment"] as? String, "sandbox")
        // Box resolve_push_device: the registering device names itself.
        XCTAssertEqual(fields["device_pubkey"] as? String, id.devicePubkeyHex)
        XCTAssertEqual(Set(fields.keys), ["platform", "token", "environment", "device_pubkey"])
        // Signed like the other member endpoints.
        XCTAssertNotNil(request.value(forHTTPHeaderField: "X-User-Pubkey"))
        XCTAssertNotNil(request.value(forHTTPHeaderField: "X-Signature"))
        XCTAssertNotNil(request.value(forHTTPHeaderField: "X-Timestamp"))
    }

    func testUnregisterPushTokenRequestShape() async throws {
        var seen: URLRequest?
        let client = stubClient { request in
            seen = request
            return (200, Data("{}".utf8))
        }.withIdentity(try identity())
        let id = try identity()
        try await client.unregisterPushToken()
        let request = try XCTUnwrap(seen)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.path, "/api/push/unregister")
        let fields = jsonFields(request)
        XCTAssertEqual(fields["platform"] as? String, "apns")
        XCTAssertEqual(fields["device_pubkey"] as? String, id.devicePubkeyHex)
        XCTAssertEqual(Set(fields.keys), ["platform", "device_pubkey"])
    }

    func testRegisterBodyBuilders() {
        let register = PushWake.registerBody(tokenHex: "cafe", devicePubkeyHex: "dd33")
        XCTAssertEqual(register["platform"] as? String, "apns")
        XCTAssertEqual(register["token"] as? String, "cafe")
        XCTAssertEqual(register["environment"] as? String, "sandbox")
        XCTAssertEqual(register["device_pubkey"] as? String, "dd33")
        let notices = PushWake.registerBody(tokenHex: "cafe", platform: .notices)
        XCTAssertEqual(notices["platform"] as? String, "apns-alert")
        let unregister = PushWake.unregisterBody(devicePubkeyHex: "dd33")
        XCTAssertEqual(unregister["platform"] as? String, "apns")
        XCTAssertEqual(unregister["device_pubkey"] as? String, "dd33")
        XCTAssertEqual(Set(unregister.keys), ["platform", "device_pubkey"])
    }

    // MARK: Wake decision

    func testWakeWithLiveVoiceInviteReportsCaller() {
        let users = [NodeUser(pubkey: "aa", username: "Mum")]
        let decision = PushWake.decide(
            signals: [invite()], users: users,
            now: 1_700_000_010, ringingCallId: nil
        )
        XCTAssertEqual(decision, .reportInvite(
            callId: "00112233445566778899aabbccddeeff",
            callerName: "Mum", hasVideo: false
        ))
    }

    func testWakeWithLiveVideoInviteReportsVideo() {
        let decision = PushWake.decide(
            signals: [invite(payload: videoSDP)], users: [],
            now: 1_700_000_010, ringingCallId: nil
        )
        XCTAssertEqual(decision, .reportInvite(
            callId: "00112233445566778899aabbccddeeff",
            callerName: "TinyWeb call", hasVideo: true
        ))
    }

    func testWakeWithNoSignalsReportsPlaceholder() {
        XCTAssertEqual(
            PushWake.decide(signals: [], users: [], now: 100, ringingCallId: nil),
            .reportPlaceholder
        )
    }

    func testWakeWithOnlyNonInviteSignalsReportsPlaceholder() {
        let end = NodeCallSignal(
            call_id: "00112233445566778899aabbccddeeff", kind: "end",
            from_member_pubkey: "aa", from_device_pubkey: "bb",
            created_at: 1_700_000_000
        )
        XCTAssertEqual(
            PushWake.decide(signals: [end], users: [], now: 1_700_000_010, ringingCallId: nil),
            .reportPlaceholder
        )
    }

    func testOnlyTheCallerCanTakeTheirCallBack() {
        for kind in ["accept", "decline", "end"] {
            for (who, rings) in [("aa", false), ("zz", true)] {
                let decision = PushWake.decide(
                    signals: [invite(), followUp(kind: kind, fromMember: who)],
                    users: [], now: 1_700_000_010, ringingCallId: nil)
                XCTAssertEqual(decision != .reportPlaceholder, rings, "\(kind) from \(who)")
            }
        }
    }

    func testWakeWithStaleInviteReportsPlaceholder() {
        let stale = invite(createdAt: 1_700_000_000 - 3600)
        XCTAssertEqual(
            PushWake.decide(signals: [stale], users: [], now: 1_700_000_000, ringingCallId: nil),
            .reportPlaceholder
        )
    }

    func testWakeWithEmptyPayloadInviteStillRings() {
        // Ringing needs no media: SDP/fingerprint are checked
        // when the call is answered, not before it may ring.
        XCTAssertEqual(
            PushWake.decide(signals: [invite(payload: "")], users: [], now: 1_700_000_010, ringingCallId: nil),
            .reportInvite(
                callId: "00112233445566778899aabbccddeeff",
                callerName: "TinyWeb call", hasVideo: false
            )
        )
    }

    func testWakeInviteWithLaterDeclineReportsPlaceholder() {
        let users = [NodeUser(pubkey: "aa", username: "Mum")]
        XCTAssertEqual(
            PushWake.decide(
                signals: [invite(), followUp(kind: "decline")],
                users: users, now: 1_700_000_010, ringingCallId: nil
            ),
            .reportPlaceholder
        )
    }

    func testWakeInviteAlreadyAnsweredReportsPlaceholder() {
        let users = [NodeUser(pubkey: "aa", username: "Mum")]
        XCTAssertEqual(
            PushWake.decide(
                signals: [invite(), followUp(kind: "accept")],
                users: users, now: 1_700_000_010, ringingCallId: nil
            ),
            .reportPlaceholder
        )
    }

    func testWakeInviteWithLaterEndReportsPlaceholder() {
        XCTAssertEqual(
            PushWake.decide(
                signals: [invite(), followUp(kind: "end")],
                users: [], now: 1_700_000_010, ringingCallId: nil
            ),
            .reportPlaceholder
        )
    }

    func testWakeResolvedNewestFallsBackToOlderLiveInvite() {
        let older = invite(callId: "11111111111111111111111111111111", createdAt: 1_700_000_000)
        let newer = invite(callId: "22222222222222222222222222222222", createdAt: 1_700_000_005)
        let end = followUp(kind: "end", callId: "22222222222222222222222222222222", createdAt: 1_700_000_006)
        let decision = PushWake.decide(
            signals: [older, newer, end], users: [], now: 1_700_000_010, ringingCallId: nil
        )
        XCTAssertEqual(decision, .reportInvite(
            callId: "11111111111111111111111111111111",
            callerName: "TinyWeb call", hasVideo: false
        ))
    }

    func testWakeWrongMemberInviteReportsPlaceholder() {
        let users = [NodeUser(pubkey: "aa", username: "Mum")]
        XCTAssertEqual(
            PushWake.decide(
                signals: [invite(fromMember: "zz")],
                users: users, now: 1_700_000_010, ringingCallId: nil
            ),
            .reportPlaceholder
        )
    }

    func testWakeSelfInviteReportsPlaceholder() {
        XCTAssertEqual(
            PushWake.decide(
                signals: [invite(fromMember: "aa")],
                users: [], now: 1_700_000_010, ringingCallId: nil,
                myMemberHex: "aa"
            ),
            .reportPlaceholder
        )
    }

    func testWakeMismatchedFingerprintStillRingsRealCall() {
        var signal = invite()
        signal.media_fingerprint = "SHA-256 00:11:22:33:44:55:66:77:88:99:AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99:AA:BB:CC:DD:EE:FF"
        let users = [NodeUser(pubkey: "aa", username: "Mum")]
        XCTAssertEqual(
            PushWake.decide(
                signals: [signal], users: users,
                now: 1_700_000_010, ringingCallId: nil
            ),
            .reportInvite(
                callId: "00112233445566778899aabbccddeeff",
                callerName: "Mum", hasVideo: false
            )
        )
    }

    func testWakePicksNewestLiveInvite() {
        let older = invite(callId: "11111111111111111111111111111111", createdAt: 1_700_000_000)
        let newer = invite(callId: "22222222222222222222222222222222", createdAt: 1_700_000_005)
        let decision = PushWake.decide(
            signals: [older, newer], users: [], now: 1_700_000_010, ringingCallId: nil
        )
        XCTAssertEqual(decision, .reportInvite(
            callId: "22222222222222222222222222222222",
            callerName: "TinyWeb call", hasVideo: false
        ))
    }

    // MARK: No-double-ring guard

    func testWakeForAlreadyRingingCallIsSuppressed() {
        let decision = PushWake.decide(
            signals: [invite()], users: [],
            now: 1_700_000_010,
            ringingCallId: "00112233445566778899aabbccddeeff"
        )
        XCTAssertEqual(decision, .suppressDuplicate(
            callId: "00112233445566778899aabbccddeeff"))
    }

    func testWakeForDifferentCallStillReports() {
        let decision = PushWake.decide(
            signals: [invite()], users: [],
            now: 1_700_000_010,
            ringingCallId: "ffffffffffffffffffffffffffffffff"
        )
        guard case .reportInvite = decision else {
            return XCTFail("a different call must still report, got \(decision)")
        }
    }

    // MARK: CallKit UUID mapping

    func testCallUUIDFromCallIdHex() {
        XCTAssertEqual(
            PushWake.callUUID(fromCallIdHex: "00112233445566778899aabbccddeeff")?.uuidString,
            "00112233-4455-6677-8899-AABBCCDDEEFF"
        )
        XCTAssertNil(PushWake.callUUID(fromCallIdHex: "0011"))
        XCTAssertNil(PushWake.callUUID(fromCallIdHex: "not-hex-at-all-here!"))
        XCTAssertNil(PushWake.callUUID(fromCallIdHex: ""))
    }

    // MARK: AppModel wake handling (stub transport)

    private final class WakeCapture {
        var signalCalls = 0
        var signalQueries: [String] = []
        var honorSince = false
        var inviteCreatedAt: UInt64 = 0
    }

    @MainActor
    private func enrolledWakeModel(
        capture: WakeCapture, signalsJSON: String
    ) async -> AppModel {
        let client = stubClient { request in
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
            if path.hasSuffix("/content/submit") {
                return (200, Data("ok".utf8))
            }
            if path.hasSuffix("/calls/signals") {
                capture.signalCalls += 1
                capture.signalQueries.append(request.url?.query ?? "")
                if capture.honorSince {
                    let query = request.url?.query ?? ""
                    let since = query.split(separator: "&")
                        .first { $0.hasPrefix("since=") }
                        .flatMap { UInt64($0.dropFirst("since=".count)) } ?? 0
                    if since > capture.inviteCreatedAt {
                        return (200, Data(#"{"signals":[],"count":0}"#.utf8))
                    }
                }
                return (200, Data(signalsJSON.utf8))
            }
            if path.hasSuffix("/users") || path.hasSuffix("/household/users") {
                return (200, Data(#"{"users":[]}"#.utf8))
            }
            return (404, Data(#"{"error":"unexpected"}"#.utf8))
        }
        let store = InMemoryEnrollmentStore()
        let manager = EnrollmentManager(store: store, client: client, now: { 1_700_000_000 })
        let sessions = GroupSessionManager(
            identityProvider: { try manager.identity() },
            stateFileURL: FileManager.default.temporaryDirectory
                .appendingPathComponent("tw-push-\(UUID().uuidString).json")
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

    private func inviteJSON(createdAt: UInt64, fingerprint: String? = nil) -> String {
        let callId = twFill(0x51, 16).twHex
        let member = twFill(0x61, 32).twHex
        let device = twFill(0x62, 32).twHex
        let payload = audioSDP.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\r", with: "\\r")
            .replacingOccurrences(of: "\n", with: "\\n")
        return "{\"signals\":[{\"call_id\":\"\(callId)\",\"kind\":\"invite\","
            + "\"from_member_pubkey\":\"\(member)\",\"from_device_pubkey\":\"\(device)\","
            + "\"media_fingerprint\":\"\(fingerprint ?? Self.fingerprint)\",\"payload\":\"\(payload)\","
            + "\"created_at\":\(createdAt)}],\"count\":1}"
    }

    @MainActor
    func testModelWakeWithInviteReportsAndRingsEngine() async {
        let capture = WakeCapture()
        let now = UInt64(Date().timeIntervalSince1970)
        let model = await enrolledWakeModel(
            capture: capture, signalsJSON: inviteJSON(createdAt: now))
        // The wake gets there before the app's own call check.
        model.calls.stopCallPolling()
        let decision = await model.wakes.handleVoIPWake()
        guard case .reportInvite(let callId, _, let hasVideo) = decision else {
            return XCTFail("expected reportInvite, got \(decision)")
        }
        XCTAssertEqual(callId, twFill(0x51, 16).twHex)
        XCTAssertFalse(hasVideo)
        // The engine now rings for that call, so a CallKit
        // answer has an incoming call to accept.
        guard case .incoming(let ringing, _, _) = model.calls.callPhase else {
            return XCTFail("expected incoming phase, got \(model.calls.callPhase)")
        }
        XCTAssertEqual(ringing, callId)
        // A second wake for the same call must not double-ring.
        let again = await model.wakes.handleVoIPWake()
        XCTAssertEqual(again, .suppressDuplicate(callId: callId))
    }

    @MainActor
    func testModelWakeWithMismatchedFingerprintStillRingsRealCall() async {
        // The live bug: a real invite whose fingerprint does not
        // validate in this build's format must still ring; the
        // fingerprint check runs when the call is answered.
        let capture = WakeCapture()
        let now = UInt64(Date().timeIntervalSince1970)
        let bad = "SHA-256 00:11:22:33:44:55:66:77:88:99:AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99:AA:BB:CC:DD:EE:FF"
        let model = await enrolledWakeModel(
            capture: capture, signalsJSON: inviteJSON(createdAt: now, fingerprint: bad))
        // The wake gets there before the app's own call check.
        model.calls.stopCallPolling()
        let decision = await model.wakes.handleVoIPWake()
        guard case .reportInvite(let callId, _, _) = decision else {
            return XCTFail("expected reportInvite, got \(decision)")
        }
        guard case .incoming(let ringing, _, _) = model.calls.callPhase else {
            return XCTFail("expected incoming phase, got \(model.calls.callPhase)")
        }
        XCTAssertEqual(ringing, callId)
    }

    @MainActor
    func testModelWakeStillRingsWhenPollCursorAdvancedPastInvite() async {
        // Cold start: the invite arrived 10s before launch. The
        // first poll now looks back over the ring window (it
        // used to start its cursor at launch time and skip the
        // invite entirely), so the poll itself rings it; the
        // wake then attaches as a duplicate — it must neither
        // re-ring nor decline the ringing call.
        let capture = WakeCapture()
        capture.honorSince = true
        let now = UInt64(Date().timeIntervalSince1970)
        capture.inviteCreatedAt = now - 10
        let model = await enrolledWakeModel(
            capture: capture, signalsJSON: inviteJSON(createdAt: now - 10))
        await model.calls.pollCallSignalsOnce()
        guard case .incoming(let ringing, _, _) = model.calls.callPhase else {
            return XCTFail("cold-start poll must ring the recent invite, got \(model.calls.callPhase)")
        }
        XCTAssertEqual(ringing, twFill(0x51, 16).twHex)
        let decision = await model.wakes.handleVoIPWake()
        XCTAssertEqual(decision, .suppressDuplicate(callId: ringing))
        guard case .incoming = model.calls.callPhase else {
            return XCTFail("the ringing call must survive the wake, got \(model.calls.callPhase)")
        }
        XCTAssertTrue(
            capture.signalQueries.contains { query in
                guard let value = UInt64(query.dropFirst("since=".count)) else { return false }
                return value > 0 && value >= now - 60 && value <= now
            },
            "wake must fetch only the ring window, not since=0, saw \(capture.signalQueries)"
        )
    }

    // MARK: One call, one identity (CallKit binding state)

    func testManagerBindsSingleCallAndFirstAnswerWins() {
        // The CallKit report and the in-app ring share one call
        // id: a duplicate report for the same call changes
        // nothing, and answering by one presentation marks the
        // other answered instead of answering twice.
        let manager = VoIPPushManager()
        let callA = twFill(0x51, 16).twHex
        manager.reportIncomingCall(callId: callA, callerName: "Mum", hasVideo: false)
        XCTAssertEqual(manager.reportedCallIdHex, callA)
        XCTAssertEqual(manager.reportedCallUUID, PushWake.callUUID(fromCallIdHex: callA))
        manager.reportIncomingCall(callId: callA, callerName: "Mum", hasVideo: false)
        XCTAssertEqual(manager.reportedCallIdHex, callA)
        XCTAssertTrue(manager.markAnswered(callId: callA, via: .app))
        XCTAssertEqual(manager.answeredCallIdHex, callA)
        XCTAssertEqual(manager.answeredVia, .app)
        XCTAssertFalse(manager.markAnswered(callId: callA, via: .callKit),
                       "the second presentation is synced, never re-answered")
        XCTAssertEqual(manager.answeredVia, .app)
    }

    func testManagerEndClearsBindingSoNextCallBindsFresh() {
        // Full per-call cleanup: after a call ends, its UUID
        // mapping and answered record are gone, and the next
        // call — even from the same caller — binds as new.
        let manager = VoIPPushManager()
        let callA = twFill(0x51, 16).twHex
        let callB = twFill(0x52, 16).twHex
        manager.reportIncomingCall(callId: callA, callerName: "Mum", hasVideo: false)
        XCTAssertTrue(manager.markAnswered(callId: callA, via: .callKit))
        manager.endReportedCall(reason: "ended")
        XCTAssertNil(manager.reportedCallIdHex)
        XCTAssertNil(manager.reportedCallUUID)
        XCTAssertNil(manager.answeredCallIdHex)
        XCTAssertNil(manager.answeredVia)
        manager.reportIncomingCall(callId: callB, callerName: "Mum", hasVideo: false)
        XCTAssertEqual(manager.reportedCallIdHex, callB)
        XCTAssertNil(manager.answeredCallIdHex)
        XCTAssertTrue(manager.markAnswered(callId: callB, via: .app))
    }

    func testManagerForegroundBindingStaysUnpresentedWithoutProvider() {
        // No provider in unit tests, so nothing can be
        // presented; the call still binds by id. (On device the
        // provider exists and every call — foreground included —
        // is reported, which is what lets an in-app answer
        // activate audio through CallKit.)
        let manager = VoIPPushManager()
        manager.isAppActive = true
        let callA = twFill(0x51, 16).twHex
        manager.reportIncomingCall(callId: callA, callerName: "Mum", hasVideo: false)
        XCTAssertEqual(manager.reportedCallIdHex, callA)
        XCTAssertFalse(manager.reportedCallPresented)
    }

    func testInAppAnswerAlwaysRequestsCallKitAnswerAction() {
        // Regression (silent in-app answer): answering in the
        // app must perform CXAnswerCallAction even when the
        // call was never presented as a system ring — the
        // action is what makes CallKit activate audio. Before
        // this, a silently bound foreground call skipped the
        // action and connected with no sound.
        let manager = VoIPPushManager()
        var requested: [UUID] = []
        manager.answerActionRequester = { requested.append($0) }
        manager.isAppActive = true
        let callA = twFill(0x51, 16).twHex
        manager.reportIncomingCall(callId: callA, callerName: "Mum", hasVideo: false)
        XCTAssertFalse(manager.reportedCallPresented)
        XCTAssertTrue(manager.markAnswered(callId: callA, via: .app))
        let uuid = PushWake.callUUID(fromCallIdHex: callA)
        XCTAssertEqual(requested, uuid.map { [$0] } ?? [])
        XCTAssertEqual(manager.answeredVia, .app)
    }

    func testOutgoingCallStartsThroughCallKitStartAction() {
        // Outgoing calls must be placed with a real
        // CXStartCallAction: it is what makes CallKit activate
        // the audio session (didActivate) for the caller.
        // Before this, outgoing calls kept only local state
        // and connected silently.
        let manager = VoIPPushManager()
        var started: [(UUID, String, Bool)] = []
        manager.startActionRequester = { started.append(($0, $1, $2)) }
        var ended: [UUID] = []
        manager.endActionRequester = { ended.append($0) }
        let callA = twFill(0x51, 16).twHex
        manager.startOutgoingCall(callId: callA, handle: "Mum", hasVideo: true)
        let uuid = PushWake.callUUID(fromCallIdHex: callA)
        XCTAssertEqual(started.count, 1)
        XCTAssertEqual(started.first?.0, uuid)
        XCTAssertEqual(started.first?.1, "Mum")
        XCTAssertEqual(started.first?.2, true)
        XCTAssertEqual(manager.requestedStartUUIDs, uuid.map { [$0] } ?? [])
        XCTAssertEqual(manager.reportedCallIdHex, callA)
        XCTAssertTrue(manager.boundCallIsOutgoing)
        // Ending the outgoing call ends it in CallKit too.
        manager.endReportedCall(reason: "ended")
        XCTAssertEqual(ended, uuid.map { [$0] } ?? [])
        XCTAssertNil(manager.reportedCallIdHex)
        XCTAssertFalse(manager.boundCallIsOutgoing)
    }

    func testInAppAnswerForPresentedCallRequestsCallKitAnswerAction() {
        // Regression (double ring): answering in the app for a
        // call CallKit is presenting must perform the CallKit
        // answer action for that call's UUID, so the system
        // banner stops. Previously the in-app path only marked
        // the call answered locally, late, after media setup.
        let manager = VoIPPushManager()
        var requested: [UUID] = []
        manager.answerActionRequester = { requested.append($0) }
        let callA = twFill(0x51, 16).twHex
        manager.reportIncomingCall(callId: callA, callerName: "Mum", hasVideo: false)
        manager.noteBoundCallPresented()
        XCTAssertTrue(manager.reportedCallPresented)
        XCTAssertTrue(manager.markAnswered(callId: callA, via: .app))
        let uuid = PushWake.callUUID(fromCallIdHex: callA)
        XCTAssertEqual(requested, uuid.map { [$0] } ?? [])
        XCTAssertEqual(manager.requestedAnswerUUIDs, uuid.map { [$0] } ?? [])
        XCTAssertEqual(manager.answeredVia, .app)
    }

    func testAnsweredCallIsNeverPresentedToCallKit() {
        // Regression (ring during the call): a call answered
        // in the app while bound silently in the foreground
        // must never be presented as a fresh incoming call
        // when the app later leaves the foreground.
        let manager = VoIPPushManager()
        manager.isAppActive = true
        let callA = twFill(0x51, 16).twHex
        manager.reportIncomingCall(callId: callA, callerName: "Mum", hasVideo: false)
        XCTAssertTrue(manager.shouldPresentBoundCall,
                      "a bound, unanswered call is owed a CallKit presentation so its answer can activate audio")
        XCTAssertTrue(manager.markAnswered(callId: callA, via: .app))
        manager.appDidEnterBackground()
        XCTAssertFalse(manager.reportedCallPresented,
                       "an answered call must never be presented as ringing")
        XCTAssertFalse(manager.shouldPresentBoundCall)
    }

    func testInAppEndForPresentedCallRequestsCallKitEndAction() {
        // Ending (or declining) in the app for a presented
        // call must end it in CallKit too, keyed by UUID.
        let manager = VoIPPushManager()
        var ended: [UUID] = []
        manager.endActionRequester = { ended.append($0) }
        let callA = twFill(0x51, 16).twHex
        manager.reportIncomingCall(callId: callA, callerName: "Mum", hasVideo: false)
        manager.noteBoundCallPresented()
        manager.endReportedCall(reason: "declined")
        let uuid = PushWake.callUUID(fromCallIdHex: callA)
        XCTAssertEqual(ended, uuid.map { [$0] } ?? [])
        XCTAssertEqual(manager.requestedEndUUIDs, uuid.map { [$0] } ?? [])
        XCTAssertNil(manager.reportedCallIdHex)
        XCTAssertNil(manager.answeredCallIdHex)
    }

    @MainActor
    func testModelWakeWithNoCallReportsPlaceholder() async {
        let capture = WakeCapture()
        let model = await enrolledWakeModel(
            capture: capture, signalsJSON: #"{"signals":[],"count":0}"#)
        let decision = await model.wakes.handleVoIPWake()
        XCTAssertEqual(decision, .reportPlaceholder)
        XCTAssertEqual(model.calls.callPhase, .idle)
        XCTAssertGreaterThan(capture.signalCalls, 0)
    }
}

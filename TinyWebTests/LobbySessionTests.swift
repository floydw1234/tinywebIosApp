import Foundation
import XCTest
@testable import TinyWeb

/// The voice lobby never shows someone as in it when they aren't, and
/// finds its way back after the app or the connection restarts.
@MainActor
final class LobbySessionTests: XCTestCase {

    /// The box's lobby: what it was sent, and what it hands out.
    private final class LobbyBox: @unchecked Sendable {
        private let lock = NSLock()
        private var _sent: [Data] = []
        private var _signals: [NodeLobbySignal] = []
        private var _failures: [URLError.Code] = []
        private var _refuses = false
        private var _whenSent: (() async -> Void)?

        private func locked<T>(_ work: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return work() }
        var signals: [NodeLobbySignal] { get { locked { _signals } } set { locked { _signals = newValue } } }
        /// How the next requests fail, in turn, before reaching the box.
        var failures: [URLError.Code] { get { locked { _failures } } set { locked { _failures = newValue } } }
        /// Answers everything it is sent with an error.
        var refuses: Bool { get { locked { _refuses } } set { locked { _refuses = newValue } } }
        /// Runs once, while the box is taking a record.
        var whenSent: (() async -> Void)? { get { locked { _whenSent } } set { locked { _whenSent = newValue } } }

        func actions() throws -> [String] {
            try locked { _sent }
                .filter { try Envelope(decoding: $0).header.contentType == TinyWebContentType.lobbyPresence }
                .map { try LobbyRecords.presencePayload(inEnvelopeBytes: $0).action }
        }

        func signalsSent(_ kind: String) throws -> [LobbySignalPayload] {
            try locked { _sent }
                .filter { try Envelope(decoding: $0).header.contentType == TinyWebContentType.lobbySignal }
                .map { try LobbyRecords.signalPayload(inEnvelopeBytes: $0) }
                .filter { $0.kind == kind }
        }

        func answer(_ request: URLRequest) async throws -> (Data, URLResponse) {
            let failure = locked { _failures.isEmpty ? nil : _failures.removeFirst() }
            if let failure { throw URLError(failure) }
            var (status, body) = (200, Data(#"{"ok":true}"#.utf8))
            if request.httpMethod == "POST" {
                if refuses {
                    (status, body) = (500, Data(#"{"error":"broken"}"#.utf8))
                } else {
                    locked { _sent.append(request.httpBody ?? Data()) }
                }
                let meanwhile = whenSent
                whenSent = nil
                await meanwhile?()
            } else {
                body = try JSONEncoder().encode(["signals": signals])
            }
            return (body, HTTPURLResponse(
                url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"])!)
        }
    }

    private final class PretendVoice: LobbyVoice {
        var onLocalCandidate: ((String) -> Void)?
        var onConnectionState: ((CallConnectionState) -> Void)?
        var remote: String?
        var isClosed = false
        var hasRemoteDescription: Bool { remote != nil }
        func prepare(iceServers: [IceServerConfig]) {}
        func setMuted(_ muted: Bool) {}
        func makeOffer() async throws -> String { "my offer" }
        func makeAnswer() async throws -> String { "my answer" }
        func setRemoteOffer(_ sdp: String) async throws { remote = sdp }
        func setRemoteAnswer(_ sdp: String) async throws { remote = sdp }
        func addCandidate(json: String) async {}
        func close() { isClosed = true }
    }

    private final class Clock { var now = Date(timeIntervalSince1970: 1_700_000_000) }

    private let box = LobbyBox()
    private let clock = Clock()
    private var voices: [PretendVoice] = []
    private var errors: [String] = []
    private var dropped: [String] = []
    private var audioHeld = false
    private var audioFails = false
    private var me: TinyWebIdentity!
    private var session: LobbySession!

    override func setUp() async throws {
        SodiumKit.initialize()
        me = TinyWebIdentity(
            member: try SodiumKit.generateSignKeyPair(), device: try SodiumKit.generateSignKeyPair())
        let client = TinyWebClient(
            configuration: TinyWebClientConfiguration(
                baseURL: URL(string: "https://home.test/api")!, apiKey: "k"),
            identity: me,
            transport: { [box] request in try await box.answer(request) })
        session = LobbySession(
            client: { client }, identity: { [me] in me }, iceServers: { [] },
            onError: { [weak self] in self?.errors.append($0) },
            onDropped: { [weak self] in self?.dropped.append($0) },
            audio: LobbyAudio(
                claim: { [weak self] in
                    if self?.audioFails == true { throw LobbySessionError.audioFailed }
                    self?.audioHeld = true
                },
                release: { [weak self] in self?.audioHeld = false }),
            makeVoice: { [weak self] in
                let voice = PretendVoice()
                self?.voices.append(voice)
                return voice
            },
            now: { [clock] in clock.now }, retryDelay: .zero)
    }

    override func tearDown() async throws { await session.leave() }

    // Device keys are compared to decide who offers.
    private let offersToMe = String(repeating: "0", count: 64)
    private let waitsForMe = String(repeating: "f", count: 64)

    private func person(_ device: String, _ action: String = "heartbeat", at: UInt64 = 100) -> NodeLobbyOccupant {
        NodeLobbyOccupant(
            member_pubkey: String(repeating: "a", count: 64), device_pubkey: device,
            action: action, last_seen: at)
    }

    private func here(_ others: NodeLobbyOccupant...) -> [NodeLobbyOccupant] {
        [person(me.devicePubkeyHex)] + others
    }

    private func signal(_ kind: String, _ data: String, from device: String, at: UInt64 = 1) -> NodeLobbySignal {
        NodeLobbySignal(from_device_pubkey: device, kind: kind, data: data, created_at: at)
    }

    private func poll(_ occupants: [NodeLobbyOccupant]) async {
        await session.poll(occupants: occupants, visit: session.visit)
    }

    // MARK: Stepping in

    func testADeadConnectionIsTriedAgain() async throws {
        box.failures = [.networkConnectionLost]
        try await session.join()
        XCTAssertTrue(session.isJoined)
        XCTAssertTrue(audioHeld)
        XCTAssertEqual(try box.actions(), ["join"])
    }

    func testABoxThatCannotBeReachedMeansNotJoined() async throws {
        box.failures = [.networkConnectionLost, .cannotConnectToHost]
        do {
            try await session.join()
            XCTFail("joined a lobby the box never heard about")
        } catch {}
        XCTAssertFalse(session.isJoined)
        XCTAssertFalse(audioHeld)
        XCTAssertEqual(try box.actions(), [])

        // And nothing is left behind to stop the next try.
        try await session.join()
        XCTAssertTrue(session.isJoined)
    }

    func testARefusalIsNotTriedAgain() async throws {
        box.refuses = true
        do {
            try await session.join()
            XCTFail("joined though the box said no")
        } catch {}
        XCTAssertFalse(session.isJoined)
        XCTAssertFalse(audioHeld)
    }

    func testNoSoundMeansNotJoined() async throws {
        audioFails = true
        do {
            try await session.join()
            XCTFail("joined without sound")
        } catch {
            XCTAssertEqual(error as? LobbySessionError, .audioFailed)
        }
        XCTAssertFalse(session.isJoined)
        XCTAssertEqual(try box.actions(), [])
    }

    func testACallDuringJoiningWins() async throws {
        box.whenSent = { [session] in
            await MainActor.run { XCTAssertNotNil(session?.stepOut()) }
        }
        do {
            try await session.join()
            XCTFail("joined over a call")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertFalse(session.isJoined)
        XCTAssertFalse(audioHeld)
        XCTAssertEqual(try box.actions(), ["join", "leave"])
    }

    func testSignalsFromBeforeThisVisitAreIgnored() async throws {
        box.signals = [signal("offer", "old offer", from: offersToMe)]
        try await session.join()
        await poll(here(person(offersToMe)))
        XCTAssertEqual(voices.map(\.remote), [nil])
        XCTAssertEqual(try box.signalsSent("answer").count, 0)

        box.signals.append(signal("offer", "new offer", from: offersToMe, at: 2))
        await poll(here(person(offersToMe)))
        XCTAssertEqual(voices.map(\.remote), ["new offer"])
        XCTAssertEqual(try box.signalsSent("answer").count, 1)
    }

    // MARK: Staying in

    func testDroppedByTheBoxStepsBackIn() async throws {
        try await session.join()
        await poll(here(person(waitsForMe)))
        XCTAssertEqual(voices.count, 1)

        await poll([person(waitsForMe)])
        XCTAssertTrue(session.isJoined)
        XCTAssertTrue(voices[0].isClosed)
        XCTAssertEqual(try box.actions(), ["join", "join"])

        await poll(here(person(waitsForMe)))
        XCTAssertEqual(voices.count, 2)
        XCTAssertEqual(try box.signalsSent("offer").count, 2)
        XCTAssertEqual(dropped, [])
    }

    func testNotLetBackInSaysSo() async throws {
        try await session.join()
        await poll([])
        await poll([])
        XCTAssertFalse(session.isJoined)
        XCTAssertFalse(audioHeld)
        XCTAssertEqual(dropped, [LobbySession.droppedMessage])
    }

    func testAListAskedForBeforeSteppingInIsIgnored() async throws {
        let before = session.visit
        try await session.join()
        await session.poll(occupants: [], visit: before)
        XCTAssertEqual(try box.actions(), ["join"])
        XCTAssertTrue(session.isJoined)
    }

    func testAMinuteUnheardIsOut() async throws {
        try await session.join()
        box.failures = [.notConnectedToInternet, .notConnectedToInternet]
        clock.now += 20
        await session.sendHeartbeat()
        XCTAssertTrue(session.isJoined)
        XCTAssertEqual(errors.count, 1)

        clock.now += 40
        await session.sendHeartbeat()
        XCTAssertFalse(session.isJoined)
        XCTAssertFalse(audioHeld)
        XCTAssertEqual(dropped, [LobbySession.droppedMessage])
    }

    // MARK: Other people's phones

    func testSomeoneWhoseAppRestartedGetsANewOffer() async throws {
        try await session.join()
        await poll(here(person(waitsForMe, "join", at: 100)))
        await poll(here(person(waitsForMe, "join", at: 100)))
        await poll(here(person(waitsForMe, "heartbeat", at: 120)))
        XCTAssertEqual(voices.count, 1)

        await poll(here(person(waitsForMe, "join", at: 130)))
        XCTAssertTrue(voices[0].isClosed)
        XCTAssertEqual(voices.count, 2)
        XCTAssertEqual(try box.signalsSent("offer").map(\.to), [waitsForMe, waitsForMe])
    }

    func testTheOneWhoWaitsKeepsTheVoiceUntilANewOfferComes() async throws {
        try await session.join()
        box.signals = [signal("offer", "first", from: offersToMe)]
        await poll(here(person(offersToMe)))
        await poll(here(person(offersToMe, "join", at: 130)))
        XCTAssertFalse(voices[0].isClosed)

        box.signals.append(signal("offer", "second", from: offersToMe, at: 2))
        await poll(here(person(offersToMe, "join", at: 130)))
        XCTAssertTrue(voices[0].isClosed)
        XCTAssertEqual(voices.last?.remote, "second")
        XCTAssertEqual(try box.signalsSent("answer").count, 2)
        // Both are still being handed out; neither is dealt with twice.
        await poll(here(person(offersToMe)))
        XCTAssertEqual(voices.count, 2)
    }

    func testASecondAnswerStartsOver() async throws {
        try await session.join()
        await poll(here(person(waitsForMe)))
        box.signals = [signal("answer", "one", from: waitsForMe)]
        await poll(here(person(waitsForMe)))
        XCTAssertEqual(voices[0].remote, "one")

        box.signals.append(signal("answer", "two", from: waitsForMe, at: 2))
        await poll(here(person(waitsForMe)))
        XCTAssertTrue(voices[0].isClosed)
        await poll(here(person(waitsForMe)))
        XCTAssertEqual(voices.count, 2)
        XCTAssertEqual(try box.signalsSent("offer").count, 2)
    }

    func testAFailedVoiceIsConnectedAgain() async throws {
        try await session.join()
        await poll(here(person(waitsForMe)))
        voices[0].onConnectionState?(.disconnected)
        voices[0].onConnectionState?(.failed)
        for _ in 0..<100 where !voices[0].isClosed {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(voices[0].isClosed)
        XCTAssertEqual(errors.count, 1)
        await poll(here(person(waitsForMe)))
        XCTAssertEqual(voices.count, 2)
        XCTAssertFalse(voices[1].isClosed)
    }

    func testAnOfferThatNeverLeftIsMadeAgain() async throws {
        try await session.join()
        box.refuses = true
        await poll(here(person(waitsForMe)))
        XCTAssertTrue(voices[0].isClosed)
        box.refuses = false
        await poll(here(person(waitsForMe)))
        XCTAssertEqual(try box.signalsSent("offer").count, 1)
    }

    // MARK: What the screen shows

    /// The app was closed in the lobby: the box lists this phone for
    /// another minute, but it isn't in the lobby.
    func testThisPhonesOldPlaceIsNotShown() async throws {
        let pretend = PretendBox()
        let (model, mine) = try await pretend.phone()
        let device = try XCTUnwrap(model.signedClient?.identity?.devicePubkeyHex)
        pretend.answer("/lobby/presence", """
        {"members":[{"member_pubkey":"\(mine)","device_pubkey":"\(device)","action":"heartbeat","ts":1}]}
        """)
        await model.lobby.refreshGameRoomLobbyPresence()
        XCTAssertNil(model.errorMessage)
        XCTAssertTrue(model.lobby.gameRoomLobbyOccupants.isEmpty)
        XCTAssertFalse(model.lobby.isGameRoomLobbyLive)
    }
}

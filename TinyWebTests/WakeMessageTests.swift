import Foundation
import XCTest
@testable import TinyWeb

/// "Can't reach the family box" came up on phones that had only been put
/// down (Will, Dec 28, 2026). What a sleeping phone failed to hear is not
/// news about the box; a box that is gone still is.

/// A phone whose hours pass only when a test says so.
private final class Night: @unchecked Sendable {
    private let lock = NSLock()
    private var _now = Date(timeIntervalSince1970: 1_798_490_000)
    private var _waits = 0
    private var _whileWaiting: [Int: () -> Void] = [:]

    private func locked<T>(_ work: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return work() }
    var now: Date { get { locked { _now } } set { locked { _now = newValue } } }
    var waits: Int { locked { _waits } }
    /// Happens during the wait with this number, the first being 1.
    func during(wait: Int, _ what: @escaping () -> Void) { locked { _whileWaiting[wait] = what } }

    lazy var phone = PhoneAwake(
        clock: { [unowned self] in self.now }, pause: { [unowned self] in try self.wait() })

    private func wait() throws {
        try Task.checkCancellation()
        let what = locked { () -> (() -> Void)? in
            _waits += 1
            _now += 2
            return _whileWaiting[_waits]
        }
        what?()
    }
}

final class PhoneAwakeTests: XCTestCase {
    private let night = Night()

    private func isLost(_ error: Error) -> Bool { TransportRetry.isRetryable(error) }

    func testAReadCutOffBySleepIsAskedAgainAndSaysNothing() async throws {
        var asked: [Bool] = []
        let answer = try await night.phone.reading(isLost: isLost) { again -> String in
            asked.append(again)
            if asked.count == 1 {
                night.phone.set(false)
                night.now += 3600
                night.phone.set(true)
                throw URLError(.networkConnectionLost)
            }
            // The Wi-Fi isn't back at once either.
            if asked.count == 2 { throw URLError(.notConnectedToInternet) }
            return "hello"
        }
        XCTAssertEqual(answer, "hello")
        XCTAssertEqual(asked, [false, true, true])
    }

    /// The app hears of the failure before it hears that it is back.
    func testAFailureHeardWhileStillAsleepWaitsForTheWaking() async throws {
        var asked = 0
        night.during(wait: 3) { [night] in night.phone.set(true) }
        try await night.phone.reading(isLost: isLost) { _ -> Void in
            asked += 1
            night.phone.set(asked > 3)
            if asked <= 3 { throw URLError(.networkConnectionLost) }
        }
        XCTAssertEqual(asked, 4)
    }

    func testABoxThatIsGoneIsSaidAMomentAfterWaking() async {
        night.phone.set(false)
        night.phone.set(true)
        let woke = night.now
        do {
            try await night.phone.reading(isLost: isLost) { _ -> Void in throw URLError(.cannotConnectToHost) }
            XCTFail("nobody answered")
        } catch { XCTAssertEqual((error as? URLError)?.code, .cannotConnectToHost) }
        XCTAssertEqual(night.now.timeIntervalSince(woke), PhoneAwake.settling)
    }

    func testAPhoneLongAwakeSaysSoAtOnce() async {
        do {
            try await night.phone.reading(isLost: isLost) { _ -> Void in throw URLError(.timedOut) }
            XCTFail("nobody answered")
        } catch {}
        XCTAssertEqual(night.waits, 0)
    }

    /// A push has little time, and nobody is looking.
    func testWhatBeginsAsleepNeverWaits() async {
        night.phone.set(false)
        do {
            try await night.phone.reading(isLost: isLost) { _ -> Void in throw URLError(.timedOut) }
            XCTFail("nobody answered")
        } catch {}
        XCTAssertEqual(night.waits, 0)
    }

    func testARefusedCertificateIsNeverWaitedOut() async {
        night.phone.set(false)
        night.phone.set(true)
        let refused = TinyWebClientError.transport(TlsPinning.mismatchPlainMessage)
        do {
            try await night.phone.reading(isLost: isLost) { _ -> Void in throw refused }
            XCTFail("a stranger was believed")
        } catch { XCTAssertEqual(error as? TinyWebClientError, refused) }
        XCTAssertEqual(night.waits, 0)
        XCTAssertFalse(FriendlyError.boxIsAway(refused))
        XCTAssertFalse(FriendlyError.boxIsAway(URLError(.serverCertificateUntrusted)))
        XCTAssertFalse(FriendlyError.boxIsAway(URLError(.secureConnectionFailed)))
    }

    func testLeavingTheScreenEndsTheAsking() async {
        night.phone.set(false)
        night.phone.set(true)
        let read = Task { [night] in
            try await night.phone.reading(isLost: { _ in true }) { _ -> Void in
                withUnsafeCurrentTask { $0?.cancel() }
                throw URLError(.networkConnectionLost)
            }
        }
        let result = await read.result
        XCTAssertThrowsError(try result.get()) { XCTAssertEqual(($0 as? URLError)?.code, .networkConnectionLost) }
        XCTAssertEqual(night.waits, 0)
    }

    // MARK: The app's one client

    private final class Wire: @unchecked Sendable {
        private let lock = NSLock()
        private var _seen: [URLRequest] = []
        var seen: [URLRequest] { lock.lock(); defer { lock.unlock() }; return _seen }
        /// The first request is lost on the way, the phone asleep.
        func answer(_ request: URLRequest, _ night: Night) throws -> (Data, URLResponse) {
            lock.lock(); _seen.append(request); let isFirst = _seen.count == 1; lock.unlock()
            if isFirst {
                night.phone.set(false)
                night.now += 3600
                night.phone.set(true)
                throw URLError(.networkConnectionLost)
            }
            return (Data(#"{"games":[],"records":[]}"#.utf8), HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
    }

    private func client(_ wire: Wire) throws -> TinyWebClient {
        SodiumKit.initialize()
        let night = night
        return TinyWebClient(
            configuration: TinyWebClientConfiguration(baseURL: URL(string: "https://home.test/api")),
            identity: TinyWebIdentity(
                member: try SodiumKit.generateSignKeyPair(), device: try SodiumKit.generateSignKeyPair()),
            transport: { try wire.answer($0, night) }, now: { night.now }, routes: BoxRoutes(), awake: night.phone)
    }

    /// The box takes a signature once, and only for a few minutes.
    func testAReadGoesAgainSignedAfresh() async throws {
        let wire = Wire()
        _ = try await client(wire).getGames()
        XCTAssertEqual(wire.seen.map(\.httpMethod), ["GET", "GET"])
        XCTAssertEqual(Set(wire.seen.map(\.url)).count, 1)
        XCTAssertEqual(Set(wire.seen.map { $0.value(forHTTPHeaderField: "X-Signature") }).count, 2)
        XCTAssertEqual(Set(wire.seen.map { $0.value(forHTTPHeaderField: "X-Nonce") }).count, 2)
    }

    func testWhatAPersonSendsGoesOnceAndSaysThatItFailed() async throws {
        let wire = Wire()
        do {
            _ = try await client(wire).submitContent(Data([1]))
            XCTFail("it was lost")
        } catch { XCTAssertEqual(FriendlyError.message(for: error), FriendlyError.cantReachBox) }
        XCTAssertEqual(wire.seen.map(\.httpMethod), ["POST"])
    }
}

/// What a family's screens say about it.
final class BoxAwayTests: XCTestCase {
    private let friend = String(repeating: "0b", count: 32)

    /// Waits for what the box's answer sets off.
    @MainActor
    private func eventually(_ what: String, _ isSo: () -> Bool) async {
        for _ in 0..<200 where !isSo() { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(isSo(), what)
    }

    @MainActor
    private func phone(_ box: PretendBox, _ awake: PhoneAwake? = nil) async throws -> AppModel {
        box.answer("/messages/conversations", Data())
        box.answer("/messages/conversation", MessageList(messages: []).encoded())
        box.answer("/reactions", #"{"context":"c","reactions":[]}"#)
        let model = try await box.phone(awake: awake).model
        // Its own two-second asking would answer in the tests' stead.
        model.calls.stopCallPolling()
        // What launching set off on the side has had its answers.
        var answers = -1
        while answers != model.boxAnswers {
            answers = model.boxAnswers
            try await Task.sleep(for: .milliseconds(100))
        }
        model.warningMessage = nil
        return model
    }

    @MainActor
    func testAnOpenChatSaysNothingOfOneLostAnswer() async throws {
        let box = PretendBox()
        let model = try await phone(box)
        box.unreachable = { _ in true }
        await model.messages.loadDirectThread(partnerHex: friend)
        XCTAssertNil(model.boxAway)
        box.unreachable = nil
        await model.messages.loadDirectThread(partnerHex: friend)
        box.unreachable = { _ in true }
        await model.messages.loadDirectThread(partnerHex: friend)
        XCTAssertNil(model.boxAway, "it had answered in between")

        await model.messages.loadDirectThread(partnerHex: friend)
        XCTAssertEqual(model.boxAway, FriendlyError.cantReachBox)
        XCTAssertNil(model.errorMessage)
        box.unreachable = nil
        await model.messages.loadDirectThread(partnerHex: friend)
        await eventually("gone by itself") { model.boxAway == nil }
    }

    @MainActor
    func testTheGameRoomSaysNothingOfOneLostAnswerEither() async throws {
        let box = PretendBox()
        let model = try await phone(box)
        box.unreachable = { _ in true }
        await model.lobby.refreshGameRoomLobbyPresence()
        XCTAssertNil(model.boxAway)
        XCTAssertNil(model.errorMessage)
        await model.lobby.refreshGameRoomLobbyPresence()
        XCTAssertEqual(model.boxAway, FriendlyError.cantReachBox)
    }

    @MainActor
    func testAsleepOrJustAwakeNothingIsSaid() async throws {
        let box = PretendBox()
        let night = Night()
        let model = try await phone(box, night.phone)
        night.phone.set(false)
        box.unreachable = { _ in true }
        for _ in 0..<3 {
            await model.messages.loadConversations()
            await model.messages.loadDirectThread(partnerHex: friend)
            await model.tv.loadWatch()
        }
        XCTAssertNil(model.boxAway)
        XCTAssertNil(model.errorMessage)
        XCTAssertNil(model.warningMessage)

        // Awake, and the box really is gone.
        night.phone.set(true)
        await model.messages.loadConversations()
        XCTAssertEqual(model.boxAway, FriendlyError.cantReachBox)
    }

    /// A list that couldn't be read is read by itself when the box is back,
    /// and what the person did meanwhile still says that it failed.
    @MainActor
    func testWhenTheBoxIsBackTheMessageGoesAndTheListComes() async throws {
        let box = PretendBox()
        let model = try await phone(box)
        box.unreachable = { _ in true }
        await model.messages.loadGroups()
        XCTAssertEqual(model.boxAway, FriendlyError.cantReachBox)
        await model.messages.createGroup(name: "Cousins", memberPubkeys: [friend])
        XCTAssertEqual(model.errorMessage, FriendlyError.cantReachBox)

        box.unreachable = nil
        box.answer("/groups", #"""
        {"groups":[{"group_id":"\#(String(repeating: "0a", count: 16))","name":"Cousins","creator":"\#(friend)",
        "created_at":1,"members":["\#(friend)"]}]}
        """#)
        await model.messages.loadConversations()
        await eventually("read again") { model.messages.groups.count == 1 }
        XCTAssertNil(model.boxAway)
        XCTAssertEqual(model.errorMessage, FriendlyError.cantReachBox)
        XCTAssertTrue(box.sent.isEmpty, "nothing a person does goes again by itself")
    }

    private final class Tally: @unchecked Sendable {
        private let lock = NSLock()
        private var _count = 0
        var count: Int { lock.lock(); defer { lock.unlock() }; return _count }
        func add() { lock.lock(); _count += 1; lock.unlock() }
    }

    /// Only one read fails, and goes on failing: said once more, for good,
    /// instead of asked for ever.
    @MainActor
    func testAReadThatFailsAloneIsNotAskedForEver() async throws {
        let box = PretendBox()
        let model = try await phone(box)
        let tries = Tally()
        box.unreachable = { path in
            if path == "/groups" { tries.add() }
            return path == "/groups"
        }
        await model.messages.loadGroups()
        XCTAssertEqual(model.boxAway, FriendlyError.cantReachBox)
        await model.messages.loadConversations()
        await eventually("said") { model.errorMessage == FriendlyError.cantReachBox }
        XCTAssertNil(model.boxAway)
        await model.messages.loadConversations()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(tries.count, 2)
    }

    @MainActor
    func testARefreshThatReachesNothingSaysOneThing() async throws {
        let box = PretendBox()
        let model = try await phone(box)
        model.refreshStepSleep = { _ in }
        box.unreachable = { _ in true }
        await model.refreshAll()
        XCTAssertEqual(model.boxAway, FriendlyError.cantReachBox)
        XCTAssertNil(model.errorMessage)
        XCTAssertNil(model.warningMessage)

        // Back, it reads everything again.
        box.unreachable = nil
        let before = box.asked.count
        await model.messages.loadConversations()
        await eventually("all read again") { box.asked.dropFirst(before).contains { $0.hasPrefix("/events?") } }
        XCTAssertNil(model.boxAway)
    }

    @MainActor
    func testARefusedCertificateIsSaidAtOnce() async throws {
        let night = Night()
        let model = try await phone(PretendBox(), night.phone)
        night.phone.set(false)
        model.couldNotLoad(TinyWebClientError.transport(TlsPinning.mismatchPlainMessage), "Chat", again: nil)
        XCTAssertEqual(model.errorMessage, TlsPinning.mismatchPlainMessage)
    }

    func testWhatTheBoxSaysItselfIsNotItsAbsence() {
        XCTAssertTrue(FriendlyError.boxIsAway(TinyWebClientError.http(status: 530, body: "error code: 1033")))
        XCTAssertTrue(FriendlyError.boxIsAway(TinyWebClientError.http(status: 502, body: "<html>")))
        XCTAssertFalse(FriendlyError.boxIsAway(TinyWebClientError.http(status: 500, body: "")))
        XCTAssertFalse(FriendlyError.boxIsAway(TinyWebClientError.node(status: 503, message: "Another family's box cannot be reached.")))
        XCTAssertFalse(FriendlyError.boxIsAway(TinyWebClientError.missingIdentity))
    }
}

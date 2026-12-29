import Foundation
import XCTest
@testable import TinyWeb

/// The app asks a box several things at once. A test's handler, which
/// notes what it saw in plain arrays, takes them one at a time.
let stubTurn = NSLock()

/// A box that answers each path with whatever a test gives it and
/// keeps what the phone sent.
final class PretendBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _answers: [String: Data] = [:]
    private var _broken: Set<String> = []
    private var _unreachable: ((String) -> Bool)?
    private var _sent: [(what: String, body: Data)] = []
    private var _asked: [String] = []
    private var _replies: [String: (Int, Data)] = [:]
    private var _holds: [String: Hold] = [:]

    /// One read whose answer, already decided, is kept back.
    final class Hold: @unchecked Sendable {
        private let started = AsyncStream<Void>.makeStream()
        private let released = AsyncStream<Void>.makeStream()
        func reached() async { for await _ in started.stream { return } }
        func letGo() { released.continuation.yield() }
        fileprivate func wait() async {
            started.continuation.yield()
            for await _ in released.stream { return }
        }
    }

    /// Keeps back the answer to the next read of `path`.
    func hold(_ path: String) -> Hold {
        let hold = Hold()
        locked { _holds[path] = hold }
        return hold
    }

    private func held(_ request: URLRequest) -> Hold? {
        let path = String((request.url?.path ?? "").dropFirst("/api".count))
        return locked { _holds.removeValue(forKey: path) }
    }

    /// The family's id this box keeps unless answered otherwise.
    static let familyId = String(repeating: "55", count: 32)

    private func locked<T>(_ work: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return work() }
    /// Paths that answer 500.
    var broken: Set<String> { get { locked { _broken } } set { locked { _broken = newValue } } }
    /// Whether a request for a path gets no further than the network.
    var unreachable: ((String) -> Bool)? {
        get { locked { _unreachable } } set { locked { _unreachable = newValue } }
    }
    /// Everything the phone sent, as "METHOD /path".
    var sent: [(what: String, body: Data)] { locked { _sent } }
    /// Every read, with its query.
    var asked: [String] { locked { _asked } }

    func answer(_ path: String, _ data: Data) { locked { _answers[path] = data } }
    func answer(_ path: String, _ json: String) { answer(path, Data(json.utf8)) }
    func answer<Row: Encodable>(_ path: String, _ name: String, _ rows: [Row]) throws {
        answer(path, try JSONEncoder().encode([name: rows]))
    }

    /// What "METHOD /path" answers when the phone sends it something;
    /// otherwise a plain ok.
    func reply(to what: String, _ status: Int, _ json: String) {
        locked { _replies[what] = (status, Data(json.utf8)) }
    }

    private func handle(_ request: URLRequest) -> (Int, Data) {
        let path = String((request.url?.path ?? "").dropFirst("/api".count))
        let method = request.httpMethod ?? "GET"
        return locked {
            if method == "GET" { _asked.append(path + (request.url?.query.map { "?\($0)" } ?? "")) }
            if _broken.contains(path) { return (500, Data(#"{"error":"broken"}"#.utf8)) }
            if method != "GET" {
                _sent.append(("\(method) \(path)", request.httpBody ?? Data()))
                return _replies["\(method) \(path)"] ?? (200, Data(#"{"ok":true}"#.utf8))
            }
            if let reply = _replies["GET \(path)"] { return reply }
            if let answer = _answers["\(path)?\(request.url?.query ?? "")"] ?? _answers[path] { return (200, answer) }
            // Every family has its id unless a test says otherwise.
            if path == "/family/id" { return (200, Data(#"{"family_id":"\#(PretendBox.familyId)"}"#.utf8)) }
            return (404, Data(#"{"error":"unexpected"}"#.utf8))
        }
    }

    /// A phone already in one family on this box.
    @MainActor
    /// `beforeLaunch` sees the app as its first screen does, drawn
    /// before anything has been read.
    func phone(
        exchange: LettingInModel.PresenceExchangeHandler? = nil,
        neighborhoods: [NeighborhoodMembership] = [],
        awake: PhoneAwake? = nil,
        beforeLaunch: @MainActor (AppModel) -> Void = { _ in }
    ) async throws -> (model: AppModel, me: String) {
        SodiumKit.initialize()
        let member = try SodiumKit.generateSignKeyPair()
        let device = try SodiumKit.generateSignKeyPair()
        let me = member.publicKey.twHex
        let client = TinyWebClient(
            configuration: TinyWebClientConfiguration(
                baseURL: URL(string: "https://home.test/api")!, apiKey: "k"),
            transport: { request in
                let path = String((request.url?.path ?? "").dropFirst("/api".count))
                if self.unreachable?(path) == true { throw URLError(.networkConnectionLost) }
                let reply = self.handle(request)
                if let hold = self.held(request) { await hold.wait() }
                return (reply.1, HTTPURLResponse(
                    url: request.url!, statusCode: reply.0, httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"])!)
            },
            now: { Date(timeIntervalSince1970: 1_700_000_000) }, routes: .shared, awake: awake)
        let families = FamilyStore.inMemory(legacyStore: nil)
        let record = FamilyRecord(
            nodeURLString: "https://home.test/api",
            meta: EnrollmentMeta(
                displayName: "Me", deviceLabel: "Phone", memberPubkey: me,
                devicePubkey: device.publicKey.twHex, phase: .enrolled),
            memberSeed: member.seed, deviceSeed: device.seed, kind: .home,
            neighborhoodMemberships: neighborhoods)
        _ = try families.addFamily(record)
        let manager = EnrollmentManager(
            store: families.store(for: record.id), client: client, now: { 1_700_000_000 })
        let model = AppModel(
            enrollmentManager: manager,
            groupSessions: GroupSessionManager(
                identityProvider: { try manager.identity() },
                stateFileURL: FileManager.default.temporaryDirectory
                    .appendingPathComponent("tw-box-\(UUID().uuidString).json")),
            configuration: client.configuration, familyStore: families,
            parentInviteDefaults: try XCTUnwrap(UserDefaults(suiteName: "tw-box-\(UUID().uuidString)")),
            presenceExchangeHandler: exchange)
        beforeLaunch(model)
        await model.bootstrap()
        XCTAssertNotNil(model.signedClient)
        model.errorMessage = nil
        return (model, me)
    }
}

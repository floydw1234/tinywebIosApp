import XCTest
@testable import TinyWeb

/// Where the box says it is. The known answers are the server's own
/// (boxaddress.rs) and the Android app's.
final class BoxPlacesTests: XCTestCase {
    private let key = "ea4a6c63e29c520abef5507b132ec5f9954776aebebe7b92421eea691446d22c"
    private let signature =
        "e427ace7158a4a4d33a740bd5af0529d7684ace5f670df2f0a47be9e4ed766646976da168ff7d99427725b9f8b8a0841033ade55ecec16f13d3264a200436201"
    private lazy var places = BoxPlaces(
        boxKeyHex: key, address: "https://johnsons.example", local: "https://tinyweb-1a2b3c4d5e6f.local:8000",
        tlsCertSha256: String(repeating: "09", count: 32), updatedAt: 1_798_490_000)

    override func setUp() { SodiumKit.initialize() }

    private func said(address: String? = "https://johnsons.example", at: UInt64 = 1_798_490_000, key: String? = nil) -> Data {
        let address = address.map { "\"\($0)\"" } ?? "null"
        return Data("""
        {"box_key":"\(key ?? self.key)","address":\(address),"local":"https://tinyweb-1a2b3c4d5e6f.local:8000",\
        "tls_cert_sha256":"\(places.tlsCertSha256)","updated_at":\(at),"signature":"\(signature)"}
        """.utf8)
    }

    func testTheDigestIsTheOneTheBoxSigns() {
        XCTAssertEqual(places.digest()?.twHex, "7119fba784eca536ec0437632f321bfcf6264f065ae57e7c0c2d7344056c79ab")
        var bare = places
        bare.address = nil
        bare.local = nil
        XCTAssertEqual(bare.digest()?.twHex, "87930e48128c42a107d550c2ae7ba10880319ff7fdce9eb2bc5bff04c0208499")
    }

    func testOnlyWhatTheBoxSignedIsBelieved() {
        XCTAssertEqual(BoxPlaces.verified(said()), places)
        XCTAssertNil(BoxPlaces.verified(said(address: "https://someone-else.example")))
        XCTAssertNil(BoxPlaces.verified(said(address: nil)))
        XCTAssertNil(BoxPlaces.verified(said(at: 1_798_490_001)))
        XCTAssertNil(BoxPlaces.verified(said(key: String(repeating: "ab", count: 32))))
        XCTAssertNil(BoxPlaces.verified(Data("<html>This name is for sale</html>".utf8)))
    }

    func testOnlyTheSameBoxSpeakingLaterReplacesWhatIsKnown() {
        var later = places
        later.updatedAt += 1
        XCTAssertEqual(places.after(later), later)
        XCTAssertNil(later.after(places))
        XCTAssertNil(places.after(places))
        later.boxKeyHex = String(repeating: "ab", count: 32)
        XCTAssertNil(places.after(later))
    }

    func testAnAddressIsTakenApartIntoBoxAndFamily() {
        XCTAssertEqual(BoxBase.box("https://johnsons.example/api/d/oak-street/"), "https://johnsons.example")
        XCTAssertEqual(BoxBase.box(" https://johnsons.example/api "), "https://johnsons.example")
        XCTAssertEqual(BoxBase.box("https://johnsons.example:8443"), "https://johnsons.example:8443")
        XCTAssertEqual(BoxBase.dataset("https://johnsons.example/api/d/oak-street"), "/d/oak-street")
        XCTAssertEqual(BoxBase.dataset("https://johnsons.example"), "")
        for good in ["https://johnsons.example", "https://box.home.arpa:8443", "https://192.168.1.20:8000"] {
            XCTAssertTrue(BoxBase.isUsable(good), good)
        }
        for bad in ["http://a.example", "https://", "https://a.example/d/x", "https://me@a.example", "https://a.example?x=1", "https://a|b.example", "a.example"] {
            XCTAssertFalse(BoxBase.isUsable(bad), bad)
        }
    }

    func testTheFamilyRecordKeepsItAndAnOlderRecordStillLoads() throws {
        var record = FamilyRecord(
            nodeURLString: "https://old.example/api",
            meta: EnrollmentMeta(displayName: "Pat", deviceLabel: "Phone", memberPubkey: "aa", devicePubkey: "bb", phase: .enrolled),
            memberSeed: Data([1]), deviceSeed: Data([2]),
            neighborhoodMemberships: [NeighborhoodMembership(hoodBaseURLString: "https://old.example/api/d/oak", neighborhoodName: "Oak")])
        let before = try JSONEncoder().encode(record)
        XCTAssertFalse(String(decoding: before, as: UTF8.self).contains("boxPlaces"))
        XCTAssertNil(try JSONDecoder().decode(FamilyRecord.self, from: before).boxPlaces)
        record.boxPlaces = places
        XCTAssertEqual(try JSONDecoder().decode(FamilyRecord.self, from: JSONEncoder().encode(record)), record)

        // At a new address it is the same family: keys, name and neighborhoods stay.
        let pin = String(repeating: "cd", count: 32)
        let moved = record.moved(to: "https://new.example", pin: pin)
        XCTAssertEqual(moved.nodeURLString, "https://new.example")
        XCTAssertEqual(moved.meta.tlsCertSha256, pin)
        XCTAssertEqual(moved.neighborhoodMemberships.map(\.hoodBaseURLString), ["https://new.example/d/oak"])
        XCTAssertEqual(moved.memberSeed, record.memberSeed)
        XCTAssertEqual(moved.deviceSeed, record.deviceSeed)
        XCTAssertEqual(moved.id, record.id)
    }
}

/// A phone and its box: the paid address stops, something else answers
/// there, it comes back, or the family moves (Android's BoxRoutesTest runs
/// the same stories over real connections).
final class BoxRoutesTests: XCTestCase {
    private static let old = "https://old.example"
    private static let new = "https://new.example"
    private static let home = "https://tinyweb-1.local:8000"
    private static let frontPin = String(repeating: "0f", count: 32)
    private static let boxPin = String(repeating: "0b", count: 32)
    private static let boxKey = String(repeating: "11", count: 32)
    private static let strangerKey = String(repeating: "22", count: 32)

    /// Who answers where.
    private final class World: @unchecked Sendable {
        enum Host { case box(key: String, pin: String), page(status: Int), nobody }
        private let lock = NSLock()
        private var _hosts: [String: Host]
        private var _places = BoxPlaces(
            boxKeyHex: BoxRoutesTests.boxKey, address: BoxRoutesTests.old, local: BoxRoutesTests.home, tlsCertSha256: BoxRoutesTests.boxPin, updatedAt: 1)
        private var _seen: [String] = []
        private var _signatures: [String] = []
        private var _now = Date(timeIntervalSince1970: 1_798_490_000)
        private var _moves: [String] = []

        init() { _hosts = [BoxRoutesTests.old: .box(key: BoxRoutesTests.boxKey, pin: BoxRoutesTests.frontPin), BoxRoutesTests.home: .box(key: BoxRoutesTests.boxKey, pin: BoxRoutesTests.boxPin)] }

        private func locked<T>(_ work: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return work() }
        var places: BoxPlaces { get { locked { _places } } set { locked { _places = newValue } } }
        var now: Date { get { locked { _now } } set { locked { _now = newValue } } }
        var seen: [String] { get { locked { _seen } } set { locked { _seen = newValue } } }
        var signatures: [String] { locked { _signatures } }
        var moves: [String] { locked { _moves } }
        func moved(_ to: String) { locked { _moves.append(to) } }
        func put(_ host: Host, at base: String) { locked { _hosts[base] = host } }
        func host(_ base: String) -> Host { locked { _hosts[base] ?? .nobody } }

        /// Public trust only covers the address's own certificate.
        func prove(_ place: BoxPlace) -> BoxRoutes.Proof? {
            guard case .box(let key, let pin) = host(place.base), place.pin == pin else { return nil }
            var said = places
            said.boxKeyHex = key
            return BoxRoutes.Proof(places: said, shown: pin)
        }

        func answer(_ request: URLRequest) throws -> (Data, URLResponse) {
            let url = request.url!
            let base = "https://\(url.host!)" + (url.port.map { ":\($0)" } ?? "")
            let path = "\(request.httpMethod!) \(base)\(url.path)"
            switch host(base) {
            case .nobody: throw URLError(.cannotFindHost)
            case .page(let status):
                return (Data("page".utf8), HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
            case .box(let key, _):
                locked {
                    _seen.append(path)
                    request.value(forHTTPHeaderField: "X-Signature").map { _signatures.append($0) }
                }
                return (Data("{}".utf8), HTTPURLResponse(
                    url: url, statusCode: 200, httpVersion: nil, headerFields: [BoxPlaces.header: key])!)
            }
        }
    }

    private let world = World()
    private lazy var routes: BoxRoutes = {
        let world = world
        let routes = BoxRoutes(clock: { world.now }, ask: { world.prove($0) })
        routes.keep(learned: { _, _ in }, moved: { _, to, pin in world.moved("\(to) \(pin)") })
        return routes
    }()

    override func setUp() { SodiumKit.initialize() }

    private func client(_ base: String = BoxRoutesTests.old) throws -> TinyWebClient {
        let world = world
        return TinyWebClient(
            configuration: TinyWebClientConfiguration(baseURL: URL(string: base), tlsCertSha256: Self.frontPin),
            identity: TinyWebIdentity(member: try SodiumKit.generateSignKeyPair(), device: try SodiumKit.generateSignKeyPair()),
            transport: { try world.answer($0) }, routes: routes)
    }

    /// The phone has opened the app while the address worked.
    private func known() async throws -> TinyWebClient {
        let client = try client()
        _ = try await client.health()
        await routes.settled()
        XCTAssertEqual(routes.places(of: Self.old), world.places)
        world.seen = []
        return client
    }

    func testABoxTooOldToSayWhereItIsWorksAsBefore() async throws {
        world.put(.page(status: 200), at: Self.old)
        let client = try client()
        _ = try await client.health()
        await routes.settled()
        XCTAssertNil(routes.places(of: Self.old))
        world.put(.nobody, at: Self.old)
        do { _ = try await client.health(); XCTFail("no box, no answer") } catch {}
        XCTAssertEqual(world.seen, [])
    }

    func testWhenTheAddressIsGoneReadsAndWritesGoToTheBoxAtHome() async throws {
        let client = try await known()
        world.put(.nobody, at: Self.old)
        try await client.login()
        _ = try await client.health()
        XCTAssertEqual(world.seen, ["POST \(Self.home)/auth/login", "GET \(Self.home)/health"])
        XCTAssertTrue(routes.isLocal(Self.old))
        XCTAssertEqual(client.configurationNow.baseURL?.absoluteString, Self.home)
        XCTAssertEqual(client.configurationNow.tlsCertSha256, Self.boxPin)
    }

    func testATunnelWithNoBoxBehindItCountsAsGone() async throws {
        let client = try await known()
        world.put(.page(status: 530), at: Self.old)
        try await client.login()
        XCTAssertEqual(world.seen, ["POST \(Self.home)/auth/login"])
    }

    func testSomeoneElsesPageAtTheOldAddressIsNotTheBox() async throws {
        let client = try await known()
        world.put(.page(status: 200), at: Self.old)
        let answer = try await client.health()
        XCTAssertEqual(answer, "{}")
    }

    func testAWriteThatMayHaveArrivedIsNotSentTwice() async throws {
        let client = try await known()
        world.put(.page(status: 502), at: Self.old)
        do { try await client.login(); XCTFail("must be reported") } catch let error as TinyWebClientError {
            XCTAssertEqual(error.status, 502)
        }
        XCTAssertEqual(world.seen, [])
        try await client.login()
        XCTAssertEqual(world.seen, ["POST \(Self.home)/auth/login"])
    }

    func testAnotherBoxAtTheAddressOrOnTheHomeNetworkGetsNothing() async throws {
        let client = try await known()
        world.put(.box(key: Self.strangerKey, pin: Self.frontPin), at: Self.old)
        world.put(.box(key: Self.strangerKey, pin: Self.boxPin), at: Self.home)
        do { _ = try await client.health(); XCTFail("a stranger's answer was taken") } catch let error as TinyWebClientError {
            XCTAssertEqual(error, .transport(TlsPinning.mismatchPlainMessage))
        }
        XCTAssertFalse(world.seen.contains { $0.contains(Self.home) })
    }

    func testAtHomeOnlyTheBoxsOwnCertificateWillDo() async throws {
        let client = try await known()
        world.put(.nobody, at: Self.old)
        world.put(.box(key: Self.boxKey, pin: Self.frontPin), at: Self.home)
        do { _ = try await client.health(); XCTFail("a copy of the box was believed") } catch {}
        XCTAssertEqual(world.seen, [])
        XCTAssertFalse(routes.isLocal(Self.old))
    }

    func testBackToTheAddressOnceItWorksAgain() async throws {
        let client = try await known()
        world.put(.nobody, at: Self.old)
        _ = try await client.health()
        world.put(.box(key: Self.boxKey, pin: Self.frontPin), at: Self.old)
        world.now += 61
        _ = try await client.health()
        await routes.settled()
        XCTAssertFalse(routes.isLocal(Self.old))
        world.seen = []
        _ = try await client.health()
        XCTAssertEqual(world.seen, ["GET \(Self.old)/health"])
    }

    func testANewAddressIsFollowedOnceTheBoxProvesItselfThere() async throws {
        let client = try await known()
        world.places.address = Self.new
        world.places.updatedAt = 2
        world.now += 11 * 60
        _ = try await client.health()
        await routes.settled()
        XCTAssertEqual(world.moves, [], "nothing answers there yet")

        world.put(.box(key: Self.boxKey, pin: Self.boxPin), at: Self.new)
        world.now += 11 * 60
        _ = try await client.health()
        await routes.settled()
        XCTAssertEqual(world.moves, ["\(Self.new) \(Self.boxPin)"])

        // Whoever still holds the old address gets there too.
        world.put(.nobody, at: Self.old)
        world.seen = []
        try await client.login()
        XCTAssertEqual(world.seen, ["POST \(Self.new)/auth/login"])
    }

    func testANeighborhoodOnTheBoxGoesWithItAndEverythingIsSignedAfresh() async throws {
        _ = try await known()
        world.put(.nobody, at: Self.old)
        let hood = try client(Self.old + "/api/d/oak")
        try await hood.login()
        try await hood.login()
        XCTAssertEqual(world.seen, Array(repeating: "POST \(Self.home)/d/oak/auth/login", count: 2))
        XCTAssertEqual(Set(world.signatures).count, world.signatures.count)
    }

    func testAnAddressWithoutTheBoxIsRefusedBeforeAnythingChanges() async throws {
        let client = try await known()
        world.put(.box(key: Self.strangerKey, pin: Self.boxPin), at: Self.new)
        let refused: [(String, BoxAddressError)] = [
            (Self.new, .notThere), ("https://nowhere.example", .notThere),
            ("http://johnsons.example", .notAnAddress), ("my house", .notAnAddress),
            ("", .notAnAddress), (Self.home, .notAnAddress),
        ]
        for (typed, why) in refused {
            do { try await client.changeBoxAddress(to: typed); XCTFail(typed) } catch let error as BoxAddressError {
                XCTAssertEqual(error, why, typed)
            }
        }
        XCTAssertEqual(world.seen, [])
    }

    func testWhatThePhoneSavedIsEnoughToFindTheBoxAtTheNextStart() async throws {
        world.put(.nobody, at: Self.old)
        routes.know(Self.old + "/api", world.places)
        _ = try await client().health()
        XCTAssertEqual(world.seen, ["GET \(Self.home)/health"])
    }

    func testMovingChangesOnlyWhereTheFamilyIs() throws {
        let families = FamilyStore.inMemory(legacyStore: nil)
        func family(_ base: String) throws -> FamilyRecord {
            try families.addFamily(FamilyRecord(
                nodeURLString: base,
                meta: EnrollmentMeta(displayName: "Pat", deviceLabel: "Phone", memberPubkey: "aa", devicePubkey: "bb", phase: .enrolled),
                memberSeed: Data([1]), deviceSeed: Data([2])))
        }
        let mine = try family(Self.old + "/api")
        let other = try family("https://other.example/api")
        try families.boxSaid(world.places, at: Self.old)
        let moved = try families.boxMoved(from: Self.old, to: Self.new, pin: Self.boxPin)
        XCTAssertEqual(moved.map(\.id), [mine.id])
        XCTAssertEqual(families.record(id: mine.id)?.nodeURLString, Self.new)
        XCTAssertEqual(families.record(id: mine.id)?.memberSeed, mine.memberSeed)
        XCTAssertEqual(families.record(id: mine.id)?.boxPlaces, world.places)
        XCTAssertEqual(families.record(id: other.id), other)
    }
}

import Foundation

/// One way to a box: its base address, and the certificate to expect there.
public struct BoxPlace: Equatable, Sendable {
    public var base: String
    public var pin: String?
    /// At the box's local name nothing but its own certificate will do,
    /// whoever else vouches for one.
    public var onlyPin = false
}

/// Finds each family's box: at its address, or by its local name while the
/// address doesn't reach it. The one owner of that choice for every request
/// this phone makes; the choice is never saved, only what the box said.
/// Android's BoxRoutes is the same, rule for rule.
public final class BoxRoutes: @unchecked Sendable {
    /// The one every request of the app goes through.
    public static let shared = BoxRoutes()

    typealias Reply = (data: Data, response: HTTPURLResponse)

    /// What the box at a place says of itself, its signature checked, and
    /// the certificate met there.
    struct Proof: Sendable {
        let places: BoxPlaces
        let shown: String?
    }
    typealias Ask = @Sendable (BoxPlace) async -> Proof?

    private struct Route {
        var places: BoxPlaces?
        var isLocal = false
        /// Where the address proved itself last, when that isn't simply
        /// what the family's record says.
        var address: BoxPlace?
        var choice: BoxPlace?
        var chosenAt: Date?
        var lostAt: Date?
        var lookedAt: Date?
        var askedAt: Date?
        var choosing: Task<BoxPlace?, Never>?

        var localPlace: BoxPlace? {
            guard let places, let local = places.local else { return nil }
            return BoxPlace(base: local, pin: places.tlsCertSha256, onlyPin: true)
        }
    }

    private static let lostFor: TimeInterval = 20
    private static let lookEvery: TimeInterval = 60
    private static let askEvery: TimeInterval = 10 * 60

    private let clock: @Sendable () -> Date
    private let ask: Ask
    private let lock = NSLock()
    private var routes: [String: Route] = [:]
    private var background: Task<Void, Never>?
    private var learned: (@Sendable (String, BoxPlaces) -> Void)?
    private var moved: (@Sendable (_ from: String, _ to: String, _ pin: String) -> Void)?

    init(
        clock: @escaping @Sendable () -> Date = { Date() },
        ask: @escaping Ask = PinnedNWTransport.askBox
    ) {
        self.clock = clock
        self.ask = ask
    }

    /// Who keeps what is learned with the family it belongs to. `moved`: the
    /// box has proved itself at another address, showing the certificate
    /// `pin`, and every family on it is there now.
    func keep(
        learned: @escaping @Sendable (String, BoxPlaces) -> Void,
        moved: @escaping @Sendable (_ from: String, _ to: String, _ pin: String) -> Void
    ) {
        lock.lock(); defer { lock.unlock() }
        self.learned = learned
        self.moved = moved
    }

    private func with<T>(_ box: String, _ work: (inout Route) -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        return work(&routes[box, default: Route()])
    }

    // MARK: What is known

    /// What this phone knows of the box that `base` is on, read from the
    /// family's record.
    func know(_ base: String, _ places: BoxPlaces) {
        with(BoxBase.box(base)) { route in
            route.places = route.places.map { $0.after(places) ?? $0 } ?? places
        }
    }

    func places(of base: String) -> BoxPlaces? { with(BoxBase.box(base)) { $0.places } }

    /// Whether requests for `base` go to the box's local name now.
    func isLocal(_ base: String) -> Bool { with(BoxBase.box(base)) { $0.isLocal } }

    /// Where a request for `base` goes now. `pin` is the certificate saved
    /// for the address.
    func place(_ base: String, pin: String?) -> BoxPlace {
        let elsewhere = with(BoxBase.box(base)) { $0.isLocal ? $0.localPlace ?? $0.address : $0.address }
        return elsewhere.map { Self.at($0, base) } ?? BoxPlace(base: base, pin: pin)
    }

    private static func at(_ place: BoxPlace, _ base: String) -> BoxPlace {
        var place = place
        place.base = place.base == BoxBase.box(base) ? base : place.base + BoxBase.dataset(base)
        return place
    }

    // MARK: Sending

    /// Sends one request to the box, wherever it is. If it can't be reached
    /// there, or something else answers, the other place is tried, and the
    /// request goes again only when it is a plain read (`rereads`) or can't
    /// have arrived the first time. `send` signs afresh each time; its
    /// `waits` is false when there may be another way, so that a phone
    /// doesn't sit out a dead address before trying it.
    func carry(
        base: String, pin: String?, rereads: Bool,
        send: (_ place: BoxPlace, _ waits: Bool) async throws -> Reply
    ) async throws -> Reply {
        let box = BoxBase.box(base)
        let started = clock()
        lookForAddress(box, pin: pin)
        let first = place(base, pin: pin)
        let known = places(of: base)
        let outcome: Result<Reply, Error>
        do {
            let reply = try await send(first, known == nil)
            let said = Self.boxKey(reply)
            if known == nil || said == known?.boxKeyHex {
                if said != nil { learnAgain(box, at: first) }
                return reply
            }
            outcome = .success(reply)
        } catch {
            if known == nil || Task.isCancelled || (error as? URLError)?.code == .cancelled { throw error }
            outcome = .failure(error)
        }
        let again = Self.neverArrived(outcome)
        let other = await choose(box, pin: pin, since: started).map { Self.at($0, base) }
        if let other, other != first, rereads || again { return try await send(other, true) }
        switch outcome {
        case .failure(let error):
            // Nowhere else to go: hold on through a short loss, as ever.
            if other == nil, again { return try await send(first, true) }
            throw error
        case .success(let reply):
            // Another box answered, or something in front of this one.
            if Self.boxKey(reply) != nil { throw TinyWebClientError.transport(TlsPinning.mismatchPlainMessage) }
            return reply
        }
    }

    private static func boxKey(_ reply: Reply) -> String? {
        reply.response.value(forHTTPHeaderField: BoxPlaces.header)?
            .trimmingCharacters(in: .whitespaces).lowercased()
    }

    /// Cloudflare's own answers for a box it has no connection to: the
    /// request went no further.
    private static let notConnected: Set<Int> = [521, 522, 523, 525, 526, 530]
    private static let beforeSending: Set<URLError.Code> = [
        .cannotFindHost, .dnsLookupFailed, .cannotConnectToHost, .notConnectedToInternet,
        .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
        .serverCertificateNotYetValid, .serverCertificateHasUnknownRoot,
    ]

    /// Whether the box can't have had the request.
    static func neverArrived(_ outcome: Result<Reply, Error>) -> Bool {
        switch outcome {
        case .success(let reply): return boxKey(reply) == nil && notConnected.contains(reply.response.statusCode)
        case .failure(let error): return (error as? URLError).map { beforeSending.contains($0.code) } ?? false
        }
    }

    /// The box may be looked for again at once.
    func forgetLoss(of base: String) { with(BoxBase.box(base)) { $0.lostAt = nil } }

    // MARK: Finding the box

    /// The place where the box proves itself now, its address first; nil
    /// when it does nowhere. Requests that fail together share one look,
    /// and a box just found nowhere isn't looked for again at once.
    private func choose(_ box: String, pin: String?, since started: Date) async -> BoxPlace? {
        enum Look { case done(BoxPlace?), under(Task<BoxPlace?, Never>) }
        let now = clock()
        let look: Look = with(box) { route in
            if let choosing = route.choosing { return .under(choosing) }
            if let at = route.chosenAt, at >= started { return .done(route.choice) }
            if let lost = route.lostAt, now.timeIntervalSince(lost) < Self.lostFor { return .done(nil) }
            let task = Task { await self.lookEverywhere(box, pin: pin) }
            route.choosing = task
            return .under(task)
        }
        switch look {
        case .done(let place): return place
        case .under(let task): return await task.value
        }
    }

    private func lookEverywhere(_ box: String, pin: String?) async -> BoxPlace? {
        var choice = await provenAddress(box, pin: pin)
        if choice == nil, let local = with(box, { $0.localPlace }), await proves(local, box: box) { choice = local }
        let found = choice
        let now = clock()
        with(box) { route in
            route.isLocal = found?.onlyPin == true
            if route.isLocal { route.lookedAt = now }
            route.choice = found
            route.chosenAt = now
            route.lostAt = found == nil ? now : nil
            route.choosing = nil
        }
        return found
    }

    /// The address, if the box is there: where it moved to, or as the
    /// family's record has it, with the certificate saved for it or the
    /// box's own.
    private func provenAddress(_ box: String, pin: String?) async -> BoxPlace? {
        let recorded = BoxPlace(base: box, pin: pin)
        let (address, places) = with(box) { ($0.address, $0.places) }
        var tried: [BoxPlace] = []
        for place in [address, recorded, places.map { BoxPlace(base: box, pin: $0.tlsCertSha256) }].compactMap({ $0 })
        where !tried.contains(place) {
            tried.append(place)
            guard await proves(place, box: box) else { continue }
            with(box) { route in
                route.address = place == recorded ? nil : place
                route.isLocal = false
            }
            return place
        }
        return nil
    }

    /// While the box is reached by its local name: back to its address as
    /// soon as that works.
    private func lookForAddress(_ box: String, pin: String?) {
        let now = clock()
        let due = with(box) { route -> Bool in
            guard route.isLocal, route.lookedAt.map({ now.timeIntervalSince($0) >= Self.lookEvery }) ?? true else { return false }
            route.lookedAt = now
            return true
        }
        if due { later { _ = await $0.provenAddress(box, pin: pin) } }
    }

    private func proves(_ place: BoxPlace, box: String) async -> Bool {
        guard let said = await ask(place)?.places, said.boxKeyHex == places(of: box)?.boxKeyHex else { return false }
        take(said, box: box)
        return true
    }

    /// What the box at `place` says of itself, whichever box it is.
    func proof(at place: BoxPlace) async -> BoxPlaces? { await ask(place)?.places }

    // MARK: Listening to the box

    /// The box answered at `place`: ask it now and then where it is.
    private func learnAgain(_ box: String, at place: BoxPlace) {
        let now = clock()
        let due = with(box) { route -> Bool in
            guard route.askedAt.map({ now.timeIntervalSince($0) >= Self.askEvery }) ?? true else { return false }
            route.askedAt = now
            return true
        }
        guard due else { return }
        var asked = place
        asked.base = BoxBase.box(place.base)
        later { [asked] routes in
            if let said = await routes.ask(asked)?.places { await routes.heard(box, said) }
        }
    }

    /// The box at `base` just said this itself, as when the founder changes
    /// the address: act on it now.
    func heard(_ base: String, _ said: BoxPlaces) async {
        let box = BoxBase.box(base)
        take(said, box: box)
        await follow(box)
    }

    private func take(_ said: BoxPlaces, box: String) {
        let isNews = with(box) { route -> Bool in
            guard let known = route.places else { route.places = said; return true }
            guard let next = known.after(said) else { return false }
            route.places = next
            return true
        }
        if isNews { keepers().learned?(box, said) }
    }

    /// The founder set another address: this phone goes there once the box
    /// proves itself there.
    private func follow(_ box: String) async {
        guard let known = places(of: box), let to = known.address.map(BoxBase.box),
              to.caseInsensitiveCompare(box) != .orderedSame,
              // A public certificate, or the box's own on a name of the
              // family's own router.
              let there = await ask(BoxPlace(base: to, pin: known.tlsCertSha256)),
              there.places.boxKeyHex == known.boxKeyHex else { return }
        let pin = there.shown ?? known.tlsCertSha256
        know(to, known)
        with(box) { route in
            // Whoever still holds the old address gets there from now on.
            route.address = BoxPlace(base: to, pin: pin)
            route.isLocal = false
        }
        keepers().learned?(to, known)
        keepers().moved?(box, to, pin)
    }

    private func keepers() -> (learned: (@Sendable (String, BoxPlaces) -> Void)?, moved: (@Sendable (String, String, String) -> Void)?) {
        lock.lock(); defer { lock.unlock() }
        return (learned, moved)
    }

    /// Work nobody waits for, one piece at a time.
    private func later(_ work: @escaping @Sendable (BoxRoutes) async -> Void) {
        lock.lock(); defer { lock.unlock() }
        let before = background
        background = Task {
            await before?.value
            await work(self)
        }
    }

    /// Ends once everything started so far in the background has.
    func settled() async {
        await latestWork()?.value
    }

    private func latestWork() -> Task<Void, Never>? {
        lock.lock(); defer { lock.unlock() }
        return background
    }
}

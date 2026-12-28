import Foundation
import Network
import Security

/// TLS trust for the family box. A publicly trusted certificate
/// for the exact hostname (for example the Cloudflare edge cert
/// for a `tinyweb.win` name) is always accepted on its own: a
/// stored pin never overrides or rejects it. The stored pin is
/// only a fallback anchor for routes system trust cannot verify
/// (a self-signed box cert on a direct route): then the presented
/// leaf must match the pin or the connection fails in plain
/// words.
public enum TlsPinning {
    public static let mismatchPlainMessage =
        "The box at this address does not match this family's box. Try again in a moment, or check the box address with a family member."
    public static let unparsableCertificateMessage =
        "Could not reach the box to check it. Try again in a moment."

    /// Normalizes a fingerprint from the node or enrollment JSON:
    /// lowercase hex without spaces or colons, 64 chars (32 bytes).
    public static func normalizeFingerprint(_ raw: String?) -> String? {
        guard let raw else { return nil }
        var hex = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        hex = hex.replacingOccurrences(of: ":", with: "")
        hex = hex.replacingOccurrences(of: " ", with: "")
        guard hex.count == 64, hex.allSatisfy(\.isHexDigit) else { return nil }
        return hex
    }

  public static func fingerprintsMatch(expected: String, actual: String) -> Bool {
        normalizeFingerprint(expected) == normalizeFingerprint(actual)
    }

    /// True when a request host is the same box as `baseURL` (host
    /// match; port differences on the same host still pin).
    public static func isBoxHost(requestHost: String, baseURL: URL) -> Bool {
        guard let boxHost = baseURL.host?.lowercased(), !boxHost.isEmpty else {
            return false
        }
        return requestHost.lowercased() == boxHost
    }

    /// SHA-256 fingerprint (hex) of the leaf certificate in a TLS
    /// handshake, matching `openssl x509 -fingerprint -sha256`.
    public static func leafCertificateFingerprintHex(serverTrust: SecTrust) -> String? {
        guard let chain = SecTrustCopyCertificateChain(serverTrust) as? [SecCertificate],
              let leaf = chain.first else { return nil }
        let der = SecCertificateCopyData(leaf) as Data
        return Digests.sha256(der).twHex
    }

    public enum PinDecision: Equatable {
        case notApplicable
        case accept
        case rejectMismatch(expected: String, actual: String?)
        case rejectUnparseable
    }

    /// True when system trust evaluation for the exact hostname
    /// succeeds (a publicly trusted cert for that host). The SSL
    /// policy is pinned to `host` so a cert for another name never
    /// counts.
    public static func systemTrustPasses(serverTrust: SecTrust, host: String) -> Bool {
        let policy = SecPolicyCreateSSL(true, host as CFString)
        SecTrustSetPolicies(serverTrust, policy)
        var trustError: CFError?
        return SecTrustEvaluateWithError(serverTrust, &trustError)
    }

    /// Pure trust decision used by the shared session delegate,
    /// the NW transport and tests. System trust for the exact
    /// hostname wins outright: a publicly trusted connection is
    /// accepted even when a stored pin conflicts with it, and no
    /// rejection is recorded for it. Only when system trust does
    /// not succeed does the pin decide.
    public static func evaluatePin(
        requestHost: String,
        baseURL: URL,
        expectedFingerprint: String?,
        presentedFingerprint: String?,
        systemTrustPassed: Bool
    ) -> PinDecision {
        guard isBoxHost(requestHost: requestHost, baseURL: baseURL) else {
            return .notApplicable
        }
        if systemTrustPassed { return .accept }
        guard let expected = normalizeFingerprint(expectedFingerprint) else {
            return .notApplicable
        }
        guard let actual = normalizeFingerprint(presentedFingerprint) else {
            return .rejectUnparseable
        }
        return fingerprintsMatch(expected: expected, actual: actual)
            ? .accept
            : .rejectMismatch(expected: expected, actual: actual)
    }

    /// Pure pinning decision used by the session delegate and tests.
    public static func evaluatePin(
        requestHost: String,
        baseURL: URL,
        expectedFingerprint: String?,
        serverTrust: SecTrust?,
        systemTrustPassed: Bool = false
    ) -> PinDecision {
        let presented = serverTrust.map {
            leafCertificateFingerprintHex(serverTrust: $0)
        } ?? nil
        return evaluatePin(
            requestHost: requestHost, baseURL: baseURL,
            expectedFingerprint: expectedFingerprint,
            presentedFingerprint: presented,
            systemTrustPassed: systemTrustPassed)
    }

    // MARK: Presented-cert capture + setup pin decisions

    public enum PresentedCaptureDecision: Equatable {
        case notApplicable
        case accept(fingerprint: String)
        case reject
    }

    /// Pure capture decision used by the presented-cert probe
    /// delegate and tests. Only a box-host challenge whose trust
    /// passed system evaluation may be recorded; anything else
    /// (not the box, system evaluation failed, no fingerprint)
    /// records nothing.
    public static func evaluatePresentedCapture(
        requestHost: String,
        baseURL: URL,
        systemTrustPassed: Bool,
        presentedFingerprint: String?
    ) -> PresentedCaptureDecision {
        guard isBoxHost(requestHost: requestHost, baseURL: baseURL) else {
            return .notApplicable
        }
        guard systemTrustPassed,
              let fingerprint = normalizeFingerprint(presentedFingerprint) else {
            return .reject
        }
        return .accept(fingerprint: fingerprint)
    }

    /// The pin learned at setup: the leaf the route actually
    /// PRESENTED, never the node's self-published hash when a
    /// presented fingerprint was captured. The published hash is
    /// only a cross-check and a fallback when nothing was
    /// captured: presented == published is a direct route,
    /// presented != published is a tunnel/proxied route — either
    /// way the presented leaf is pinned and the difference alone
    /// never fails setup.
    public static func learnedSetupPin(presented: String?, published: String?) -> String? {
        normalizeFingerprint(presented) ?? normalizeFingerprint(published)
    }

    /// True only when a reply's `tls_cert_sha256` exactly matches
    /// an already-established pin — a cross-check, never a pin
    /// source. A reply hash is the node's self-asserted published
    /// hash; it was never presented by the route, so it may never
    /// create or replace a stored pin. With no established pin a
    /// reply therefore never qualifies.
    public static func shouldAdoptReplyFingerprint(
        existing: String?, reply: String?
    ) -> Bool {
        guard let reply = normalizeFingerprint(reply),
              let existing = normalizeFingerprint(existing) else { return false }
        return existing == reply
    }

    /// The pin after considering a reply hash: always the
    /// established pin, unchanged. A reply hash never creates a
    /// pin (nil stays nil) and never replaces one, even when it
    /// differs; when it equals the established pin the same value
    /// stands.
    public static func pinAfterReply(existing: String?, reply: String?) -> String? {
        normalizeFingerprint(existing)
    }

    /// Cert-specific URLError check used by `transportError`:
    /// only `.serverCertificateUntrusted` and
    /// `.clientCertificateRejected` count.
    public static func isCertSpecificError(_ error: Error) -> Bool {
        if let urlError = error as? URLError {
            switch urlError.code {
            case .serverCertificateUntrusted, .clientCertificateRejected:
                return true
            default:
                return false
            }
        }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain {
            let code = URLError.Code(rawValue: ns.code)
            switch code {
            case .serverCertificateUntrusted, .clientCertificateRejected:
                return true
            default:
                return false
            }
        }
        return false
    }
}

// MARK: - Pin rejection log

/// One recorded pin rejection: the pin that was expected, the
/// leaf that was actually presented (nil when unparseable), when
/// it happened, and the box it happened against.
public struct TlsPinRejection: Equatable {
    public var expected: String
    public var actual: String?
    public var date: Date
    public var baseURL: URL

    public init(expected: String, actual: String?, date: Date, baseURL: URL) {
        self.expected = expected
        self.actual = actual
        self.date = date
        self.baseURL = baseURL
    }
}

/// Small thread-safe log of pin rejections, keyed by base URL.
/// Only `TlsPinningSessionDelegate` records into the shared log;
/// the presented-cert probe delegate never does. Readers use it
/// to prove a genuine pin mismatch (self-heal, error wording)
/// instead of guessing from a transport error.
public final class TlsPinRejectionLog: @unchecked Sendable {
    public static let shared = TlsPinRejectionLog()

    private let lock = NSLock()
    private var byBaseURL: [String: TlsPinRejection] = [:]

    public init() {}

    private static func key(for baseURL: URL) -> String {
        baseURL.absoluteString
    }

    public func record(expected: String, actual: String?, baseURL: URL, date: Date = Date()) {
        let rejection = TlsPinRejection(
            expected: TlsPinning.normalizeFingerprint(expected) ?? expected,
            actual: TlsPinning.normalizeFingerprint(actual) ?? actual,
            date: date, baseURL: baseURL)
        lock.lock()
        byBaseURL[Self.key(for: baseURL)] = rejection
        lock.unlock()
    }

    public func record(_ rejection: TlsPinRejection) {
        record(expected: rejection.expected, actual: rejection.actual,
               baseURL: rejection.baseURL, date: rejection.date)
    }

    /// The most recent rejection for `baseURL` if it happened
    /// within `interval` of `now`, else nil.
    public func recentRejection(for baseURL: URL, within interval: TimeInterval, now: Date = Date()) -> TlsPinRejection? {
        lock.lock()
        defer { lock.unlock() }
        guard let rejection = byBaseURL[Self.key(for: baseURL)] else { return nil }
        let age = now.timeIntervalSince(rejection.date)
        guard age >= -5, age <= interval else { return nil }
        return rejection
    }

    public func reset() {
        lock.lock()
        byBaseURL.removeAll()
        lock.unlock()
    }

    /// Alias for `reset()`, for test isolation.
    public func clear() { reset() }
}

// MARK: - Pinned URLSession

final class TlsPinningSessionDelegate: NSObject, URLSessionDelegate, @unchecked Sendable {
    let baseURL: URL
    let expectedFingerprint: String

    init(baseURL: URL, expectedFingerprint: String) {
        self.baseURL = baseURL
        self.expectedFingerprint = expectedFingerprint
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard challenge.protectionSpace.authenticationMethod
            == NSURLAuthenticationMethodServerTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        let host = challenge.protectionSpace.host
        let trust = challenge.protectionSpace.serverTrust
        let systemTrustPassed = trust.map {
            TlsPinning.systemTrustPasses(serverTrust: $0, host: host)
        } ?? false
        let decision = TlsPinning.evaluatePin(
            requestHost: host,
            baseURL: baseURL,
            expectedFingerprint: expectedFingerprint,
            serverTrust: trust,
            systemTrustPassed: systemTrustPassed
        )
        switch decision {
        case .notApplicable:
            completionHandler(.performDefaultHandling, nil)
        case .accept:
            if let trust = challenge.protectionSpace.serverTrust {
                completionHandler(.useCredential, URLCredential(trust: trust))
            } else {
                completionHandler(.cancelAuthenticationChallenge, nil)
            }
        case .rejectMismatch(let expected, let actual):
            TlsPinRejectionLog.shared.record(
                expected: expected, actual: actual, baseURL: baseURL)
            completionHandler(.cancelAuthenticationChallenge, nil)
        case .rejectUnparseable:
            TlsPinRejectionLog.shared.record(
                expected: expectedFingerprint, actual: nil, baseURL: baseURL)
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }
}

// MARK: - Presented-certificate capture probe

/// URLSession delegate that captures the leaf fingerprint the
/// box route actually presents. For the box host it records
/// `leafCertificateFingerprintHex(serverTrust:)` and accepts the
/// connection ONLY when the trust passes system evaluation
/// (`SecTrustEvaluateWithError`); a self-signed or otherwise
/// untrusted MITM certificate fails the probe and is never
/// recorded. Non-box hosts keep default handling.
public final class PresentedCertificateCapture: NSObject, URLSessionDelegate, @unchecked Sendable {
    public let baseURL: URL
    private let lock = NSLock()
    private var capturedFingerprint: String?

    public init(baseURL: URL) {
        self.baseURL = baseURL
    }

    /// The presented leaf fingerprint, once a box-host challenge
    /// has passed system evaluation; nil before that.
    public var presentedFingerprint: String? {
        lock.lock()
        defer { lock.unlock() }
        return capturedFingerprint
    }

    private func record(_ fingerprint: String) {
        lock.lock()
        capturedFingerprint = fingerprint
        lock.unlock()
    }

    public func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard challenge.protectionSpace.authenticationMethod
            == NSURLAuthenticationMethodServerTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        guard TlsPinning.isBoxHost(
            requestHost: challenge.protectionSpace.host, baseURL: baseURL) else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        guard let trust = challenge.protectionSpace.serverTrust else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        let systemTrustPassed = TlsPinning.systemTrustPasses(
            serverTrust: trust, host: challenge.protectionSpace.host)
        let decision = TlsPinning.evaluatePresentedCapture(
            requestHost: challenge.protectionSpace.host,
            baseURL: baseURL,
            systemTrustPassed: systemTrustPassed,
            presentedFingerprint: systemTrustPassed
                ? TlsPinning.leafCertificateFingerprintHex(serverTrust: trust)
                : nil
        )
        switch decision {
        case .accept(let fingerprint):
            record(fingerprint)
            completionHandler(.useCredential, URLCredential(trust: trust))
        case .reject:
            completionHandler(.cancelAuthenticationChallenge, nil)
        case .notApplicable:
            // Unreachable for a box host; fail to default handling.
            completionHandler(.performDefaultHandling, nil)
        }
    }
}

/// Retains the capture delegate for the lifetime of a probing
/// session: fetch the box base URL through `session`, then read
/// `presentedFingerprint`.
public final class PresentedCertificateProbe {
    public let session: URLSession
    private let capture: PresentedCertificateCapture

    public init(baseURL: URL) {
        let capture = PresentedCertificateCapture(baseURL: baseURL)
        self.capture = capture
        self.session = URLSession(
            configuration: .default, delegate: capture, delegateQueue: nil)
    }

    public var presentedFingerprint: String? { capture.presentedFingerprint }

    public func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        try await session.data(for: request)
    }
}

/// HTTP/1.1 over a Network-framework TLS connection whose trust
/// decision is the shared hosted-trust rule: a publicly trusted
/// cert for the exact hostname is accepted outright (a stored
/// pin never rejects it), and only when system trust fails does
/// the pinned leaf fingerprint decide. URLSession's
/// delegate-credential override no longer survives CFNetwork's own
/// re-evaluation for a self-signed box leaf with no IP SAN (the
/// connection dies with -9802 after a pin accept), so pinned box
/// traffic goes through `sec_protocol_options_set_verify_block`,
/// which is honored exactly. Fails closed on any mismatch.
public enum PinnedNWTransport {
    /// `onlyPin`: public trust counts for nothing (`BoxPlace.onlyPin`).
    /// With `waits` false a connection iOS would hold until the network
    /// lets it through fails at once instead.
    public static func perform(
        _ request: URLRequest, expectedFingerprint: String, baseURL: URL,
        onlyPin: Bool = false, waits: Bool = true
    ) async throws -> (Data, URLResponse) {
        try await perform(
            request, expectedFingerprint: expectedFingerprint, baseURL: baseURL, onlyPin: onlyPin,
            waits: waits, timeout: .seconds(30), rejected: { TlsPinRejectionLog.shared.record($0) }, shown: { _ in })
    }

    /// What the box at `place` says of itself, with its signature checked;
    /// nil when nothing there can say. Unsigned: nothing of this phone's
    /// goes to a place before the box has proved itself.
    static func askBox(at place: BoxPlace) async -> BoxRoutes.Proof? {
        guard place.base.lowercased().hasPrefix("https://"), let base = URL(string: place.base),
              let url = URL(string: place.base + BoxPlaces.path) else { return nil }
        let leaf = Leaf()
        guard let (data, response) = try? await perform(
                URLRequest(url: url), expectedFingerprint: place.pin ?? "", baseURL: base, onlyPin: place.onlyPin,
                waits: false, timeout: .seconds(4), rejected: { _ in }, shown: { leaf.fingerprint = $0 }),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let places = BoxPlaces.verified(data) else { return nil }
        return BoxRoutes.Proof(places: places, shown: leaf.fingerprint)
    }

    private final class Leaf: @unchecked Sendable {
        private let lock = NSLock()
        private var value: String?
        var fingerprint: String? {
            get { lock.lock(); defer { lock.unlock() }; return value }
            set { lock.lock(); value = newValue; lock.unlock() }
        }
    }

    private static func perform(
        _ request: URLRequest, expectedFingerprint: String, baseURL: URL, onlyPin: Bool, waits: Bool,
        timeout: Duration, rejected: @escaping @Sendable (TlsPinRejection) -> Void,
        shown: @escaping @Sendable (String?) -> Void
    ) async throws -> (Data, URLResponse) {
        guard let url = request.url, let host = url.host, !host.isEmpty else {
            throw URLError(.badURL)
        }
        let pin = TlsPinning.normalizeFingerprint(expectedFingerprint)
            ?? expectedFingerprint
        let tlsOptions = NWProtocolTLS.Options()
        sec_protocol_options_set_verify_block(
            tlsOptions.securityProtocolOptions, { _, secTrust, complete in
                let trust = sec_trust_copy_ref(secTrust).takeRetainedValue()
                let actual = TlsPinning.leafCertificateFingerprintHex(
                    serverTrust: trust)
                shown(actual)
                let systemTrustPassed = !onlyPin && TlsPinning.systemTrustPasses(
                    serverTrust: trust, host: host)
                let decision = TlsPinning.evaluatePin(
                    requestHost: host, baseURL: baseURL,
                    expectedFingerprint: pin,
                    presentedFingerprint: actual,
                    systemTrustPassed: systemTrustPassed)
                switch decision {
                case .accept:
                    complete(true)
                case .rejectMismatch(let expected, let failedActual):
                    rejected(TlsPinRejection(
                        expected: expected, actual: failedActual, date: Date(), baseURL: baseURL))
                    complete(false)
                case .rejectUnparseable:
                    rejected(TlsPinRejection(
                        expected: pin, actual: actual, date: Date(), baseURL: baseURL))
                    complete(false)
                case .notApplicable:
                    complete(false)
                }
            }, DispatchQueue.global(qos: .userInitiated))
        sec_protocol_options_add_tls_application_protocol(
            tlsOptions.securityProtocolOptions, "http/1.1")
        let parameters = NWParameters(
            tls: tlsOptions, tcp: NWProtocolTCP.Options())
        // A box's local name means nothing outside the home network.
        if BoxBase.isLocalName(baseURL.absoluteString) { parameters.prohibitedInterfaceTypes = [.cellular] }
        let port = NWEndpoint.Port(rawValue: UInt16(url.port ?? 443)) ?? .https
        let connection = NWConnection(host: NWEndpoint.Host(host), port: port, using: parameters)
        let wire = serialize(request, url: url, host: host)
        return try parse(try await reply(to: wire, over: connection, waits: waits, timeout: timeout), url: url)
    }

    /// One request, one connection: however the request ends, its
    /// connection is closed. Left open they pile up until iOS opens no
    /// more, and then nothing this phone sends leaves it (Dec 25, 2026).
    static func reply(
        to wire: Data, over connection: NWConnection, waits: Bool = true, timeout: Duration = .seconds(30)
    ) async throws -> Data {
        defer { connection.cancel() }
        return try await withThrowingTaskGroup(of: Data.self) { group in
            // Leaving the group cancels the other task, and waits for it.
            defer { group.cancelAll() }
            group.addTask { try await exchange(connection: connection, wire: wire, waits: waits) }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw URLError(.timedOut)
            }
            return try await group.next()!
        }
    }

    /// The one answer of an exchange, whichever thread has it first and
    /// whether or not anyone is waiting for it yet.
    private final class Answer: @unchecked Sendable {
        private let lock = NSLock()
        private var result: Result<Data, Error>?
        private var waiting: CheckedContinuation<Data, Error>?
        private var connected = false

        /// From here on the box may have the request, whatever goes wrong.
        func began() { lock.lock(); connected = true; lock.unlock() }
        var mayHaveArrived: Bool { lock.lock(); defer { lock.unlock() }; return connected }

        func give(_ new: Result<Data, Error>) {
            lock.lock()
            guard result == nil else { lock.unlock(); return }
            result = new
            let continuation = waiting
            waiting = nil
            lock.unlock()
            continuation?.resume(with: new)
        }

        func wait() async throws -> Data {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                let known = result
                if known == nil { waiting = continuation }
                lock.unlock()
                if let known { continuation.resume(with: known) }
            }
        }
    }

    private static func serialize(_ request: URLRequest, url: URL, host: String) -> Data {
        let method = request.httpMethod ?? "GET"
        var path = url.path.isEmpty ? "/" : url.path
        if let query = url.query, !query.isEmpty { path += "?\(query)" }
        var head = "\(method) \(path) HTTP/1.1\r\n"
        head += "Host: \(host):\(url.port ?? 443)\r\n"
        var fields = request.allHTTPHeaderFields ?? [:]
        for key in Array(fields.keys)
        where ["host", "content-length", "connection"].contains(key.lowercased()) {
            fields.removeValue(forKey: key)
        }
        for (key, value) in fields.sorted(by: { $0.key < $1.key }) {
            head += "\(key): \(value)\r\n"
        }
        let body = request.httpBody ?? Data()
        head += "Content-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        return Data(head.utf8) + body
    }

    private static func exchange(connection: NWConnection, wire: Data, waits: Bool) async throws -> Data {
        let answer = Answer()
        @Sendable func pump(_ acc: Data) {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, isComplete, error in
                if error != nil { answer.give(.failure(URLError(.networkConnectionLost))); return }
                let next = acc + (data ?? Data())
                if isComplete { answer.give(.success(next)) } else { pump(next) }
            }
        }
        return try await withTaskCancellationHandler {
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    answer.began()
                    connection.send(content: wire, completion: .contentProcessed { error in
                        if error != nil { answer.give(.failure(URLError(.networkConnectionLost))); return }
                        pump(Data())
                    })
                case .failed(let error):
                    answer.give(.failure(answer.mayHaveArrived ? URLError(.networkConnectionLost) : PinnedNWTransport.notReached(error)))
                case .waiting(let error) where !waits && !answer.mayHaveArrived:
                    answer.give(.failure(PinnedNWTransport.notReached(error)))
                case .cancelled:
                    answer.give(.failure(URLError(.cancelled)))
                default: break
                }
            }
            connection.start(queue: .global(qos: .userInitiated))
            return try await answer.wait()
        } onCancel: {
            answer.give(.failure(URLError(.cancelled)))
            connection.cancel()
        }
    }

    private static func notReached(_ error: NWError) -> URLError {
        if error == NWError.tls(-9802) || "\(error)".contains("tls") { return URLError(.secureConnectionFailed) }
        return URLError(.cannotConnectToHost)
    }

    /// Splits a raw `Connection: close` HTTP/1.1 reply into body +
    /// response, decoding chunked bodies. Internal for tests.
    static func parse(_ raw: Data, url: URL) throws -> (Data, URLResponse) {
        guard let split = raw.range(of: Data("\r\n\r\n".utf8)) else {
            throw URLError(.badServerResponse)
        }
        let headData = raw[..<split.lowerBound]
        var body = Data(raw[split.upperBound...])
        let head = String(decoding: headData, as: UTF8.self)
        let lines = head.components(separatedBy: "\r\n")
        guard let statusLine = lines.first else { throw URLError(.badServerResponse) }
        let parts = statusLine.split(separator: " ")
        guard parts.count >= 2, let status = Int(parts[1]) else {
            throw URLError(.badServerResponse)
        }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = String(line[..<colon]).trimmingCharacters(in: .whitespaces)
            let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            headers[key] = value
        }
        // Header names may repeat in different case; must not trap.
        let lower = Dictionary(
            headers.map { ($0.key.lowercased(), $0.value) },
            uniquingKeysWith: { first, _ in first })
        if (lower["transfer-encoding"] ?? "").lowercased().contains("chunked") {
            body = try decodeChunked(body)
        } else if let lengthText = lower["content-length"], let length = Int(lengthText) {
            body = Data(body.prefix(length))
        }
        guard let response = HTTPURLResponse(
            url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers) else {
            throw URLError(.badServerResponse)
        }
        return (body, response)
    }

    private static func decodeChunked(_ data: Data) throws -> Data {
        var out = Data()
        var rest = data
        while true {
            guard let lineEnd = rest.range(of: Data("\r\n".utf8)) else {
                throw URLError(.badServerResponse)
            }
            let sizeText = String(decoding: rest[..<lineEnd.lowerBound], as: UTF8.self)
                .trimmingCharacters(in: .whitespaces)
            guard let size = Int(sizeText, radix: 16) else {
                throw URLError(.badServerResponse)
            }
            rest = Data(rest[lineEnd.upperBound...])
            if size == 0 { break }
            guard rest.count >= size else { throw URLError(.badServerResponse) }
            out += rest.prefix(size)
            rest = Data(rest.dropFirst(size))
            if rest.starts(with: Data("\r\n".utf8)) { rest = Data(rest.dropFirst(2)) }
        }
        return out
    }
}

/// Retains the pinning delegate for the lifetime of the session.
public final class PinnedURLSessionBox {
    public let session: URLSession
    private let delegate: TlsPinningSessionDelegate

    public init(baseURL: URL, expectedFingerprint: String) {
        let delegate = TlsPinningSessionDelegate(
            baseURL: baseURL, expectedFingerprint: expectedFingerprint)
        self.delegate = delegate
        self.session = URLSession(
            configuration: TinyWebClient.makeBoxSessionConfiguration(),
            delegate: delegate, delegateQueue: nil)
    }

    /// A session holds its delegate and itself until told it is done;
    /// every copy of a client makes one.
    deinit { session.finishTasksAndInvalidate() }
}
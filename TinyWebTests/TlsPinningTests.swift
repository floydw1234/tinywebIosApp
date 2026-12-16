import XCTest
@testable import TinyWeb

final class TlsPinningTests: XCTestCase {

    override func setUp() {
        super.setUp()
        TlsPinRejectionLog.shared.reset()
    }

    override func tearDown() {
        TlsPinRejectionLog.shared.reset()
        super.tearDown()
    }
    func testNormalizeFingerprintAcceptsLowerHexAndStripsColons() {
        let bare = String(repeating: "ab", count: 32)
        XCTAssertEqual(TlsPinning.normalizeFingerprint(bare), bare)
        let colonized = stride(from: 0, to: bare.count, by: 2).map { i -> String in
            let start = bare.index(bare.startIndex, offsetBy: i)
            let end = bare.index(start, offsetBy: 2)
            return String(bare[start..<end])
        }.joined(separator: ":")
        XCTAssertEqual(TlsPinning.normalizeFingerprint(colonized), bare)
        XCTAssertNil(TlsPinning.normalizeFingerprint("too-short"))
        XCTAssertNil(TlsPinning.normalizeFingerprint(nil))
    }

    func testBoxHostMatchingIsHostOnly() throws {
        let base = URL(string: "https://box.example.test:8443/api")!
        XCTAssertTrue(TlsPinning.isBoxHost(requestHost: "box.example.test", baseURL: base))
        XCTAssertFalse(TlsPinning.isBoxHost(requestHost: "evil.example.test", baseURL: base))
    }

    func testPinDecisionAcceptsMatchingFingerprint() throws {
        let expected = String(repeating: "01", count: 32)
        let actual = "01" + String(repeating: "01", count: 31)
        XCTAssertTrue(TlsPinning.fingerprintsMatch(expected: expected, actual: actual))
        let base = URL(string: "https://box.example.test/api")!
        let decision = TlsPinning.evaluatePin(
            requestHost: "box.example.test",
            baseURL: base,
            expectedFingerprint: expected,
            serverTrust: nil
        )
        XCTAssertEqual(decision, .rejectUnparseable)
    }

    func testPinDecisionRejectsOtherHosts() {
        let expected = String(repeating: "cd", count: 32)
        let base = URL(string: "https://box.example.test/api")!
        let decision = TlsPinning.evaluatePin(
            requestHost: "other.test",
            baseURL: base,
            expectedFingerprint: expected,
            serverTrust: nil
        )
        XCTAssertEqual(decision, .notApplicable)
    }

    func testPinDecisionRejectsFingerprintMismatch() throws {
        let expected = String(repeating: "aa", count: 32)
        let actual = String(repeating: "bb", count: 32)
        XCTAssertFalse(TlsPinning.fingerprintsMatch(expected: expected, actual: actual))
        let base = URL(string: "https://box.example.test/api")!
        XCTAssertEqual(
            TlsPinning.evaluatePin(
                requestHost: "box.example.test",
                baseURL: base,
                expectedFingerprint: expected,
                serverTrust: nil
            ),
            .rejectUnparseable
        )
    }

    // MARK: Hosted trust (public-name route wins over a stored pin)

    func testPubliclyTrustedCertWithConflictingStoredPinIsAccepted() {
        let storedPin = String(repeating: "aa", count: 32)
        let edgeLeaf = String(repeating: "bb", count: 32)
        let base = URL(string: "https://home.tinyweb.win/api")!
        // Publicly trusted route (e.g. Cloudflare edge cert for
        // this hostname): accepted even though the leaf does not
        // match the stored self-signed pin.
        XCTAssertEqual(
            TlsPinning.evaluatePin(
                requestHost: "home.tinyweb.win", baseURL: base,
                expectedFingerprint: storedPin,
                presentedFingerprint: edgeLeaf,
                systemTrustPassed: true),
            .accept)
        // The SecTrust form agrees when system trust passed.
        XCTAssertEqual(
            TlsPinning.evaluatePin(
                requestHost: "home.tinyweb.win", baseURL: base,
                expectedFingerprint: storedPin, serverTrust: nil,
                systemTrustPassed: true),
            .accept)
        // A publicly trusted route for another host stays out of scope.
        XCTAssertEqual(
            TlsPinning.evaluatePin(
                requestHost: "other.test", baseURL: base,
                expectedFingerprint: storedPin,
                presentedFingerprint: edgeLeaf,
                systemTrustPassed: true),
            .notApplicable)
    }

    func testSelfSignedCertPinFallbackAcceptsMatchingAndRejectsWrongPin() {
        let storedPin = String(repeating: "aa", count: 32)
        let wrongLeaf = String(repeating: "bb", count: 32)
        let base = URL(string: "https://box.example.test/api")!
        // Direct route: system trust fails for the self-signed
        // box cert, so the pin alone decides.
        XCTAssertEqual(
            TlsPinning.evaluatePin(
                requestHost: "box.example.test", baseURL: base,
                expectedFingerprint: storedPin,
                presentedFingerprint: storedPin,
                systemTrustPassed: false),
            .accept)
        XCTAssertEqual(
            TlsPinning.evaluatePin(
                requestHost: "box.example.test", baseURL: base,
                expectedFingerprint: storedPin,
                presentedFingerprint: wrongLeaf,
                systemTrustPassed: false),
            .rejectMismatch(expected: storedPin, actual: wrongLeaf))
        XCTAssertEqual(
            TlsPinning.evaluatePin(
                requestHost: "box.example.test", baseURL: base,
                expectedFingerprint: storedPin,
                presentedFingerprint: nil,
                systemTrustPassed: false),
            .rejectUnparseable)
        // No pin and no system trust: not this layer's call.
        XCTAssertEqual(
            TlsPinning.evaluatePin(
                requestHost: "box.example.test", baseURL: base,
                expectedFingerprint: nil,
                presentedFingerprint: storedPin,
                systemTrustPassed: false),
            .notApplicable)
    }

    func testTrustWordingNeverBlamesSetupCodeOrUser() {
        for message in [TlsPinning.mismatchPlainMessage,
                        TlsPinning.unparsableCertificateMessage] {
            XCTAssertFalse(message.lowercased().contains("scanned"))
            XCTAssertFalse(message.lowercased().contains("setup code"))
            XCTAssertFalse(message.lowercased().contains("you scanned"))
        }
        XCTAssertTrue(TlsPinning.mismatchPlainMessage.contains(
            "does not match this family's box"))
    }

    func testNodeInfoDecodesTlsFingerprint() throws {
        let json = #"{"tls_cert_sha256":"abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789"}"#
        let info = try JSONDecoder().decode(NodeInfo.self, from: Data(json.utf8))
        XCTAssertEqual(
            TlsPinning.normalizeFingerprint(info.tls_cert_sha256)?.count, 64
        )
    }

    // MARK: Presented-cert capture + setup pin choice

    func testPresentedCaptureAcceptsOnlySystemTrustedBoxLeaf() throws {
        let base = URL(string: "https://home.tinyweb.win")!
        let edge = String(repeating: "f5", count: 32)
        XCTAssertEqual(
            TlsPinning.evaluatePresentedCapture(
                requestHost: "home.tinyweb.win", baseURL: base,
                systemTrustPassed: true, presentedFingerprint: edge),
            .accept(fingerprint: edge))
        // A self-signed/random MITM cert fails system evaluation:
        // the probe must reject it and record nothing.
        XCTAssertEqual(
            TlsPinning.evaluatePresentedCapture(
                requestHost: "home.tinyweb.win", baseURL: base,
                systemTrustPassed: false, presentedFingerprint: edge),
            .reject)
        XCTAssertEqual(
            TlsPinning.evaluatePresentedCapture(
                requestHost: "home.tinyweb.win", baseURL: base,
                systemTrustPassed: true, presentedFingerprint: nil),
            .reject)
        XCTAssertEqual(
            TlsPinning.evaluatePresentedCapture(
                requestHost: "other.test", baseURL: base,
                systemTrustPassed: true, presentedFingerprint: edge),
            .notApplicable)
    }

    func testLearnedSetupPinPrefersPresentedOverPublished() {
        let nodeHash = String(repeating: "aa", count: 32)
        let edgeHash = String(repeating: "bb", count: 32)
        // Tunnel route: presented != published -> pin presented.
        XCTAssertEqual(
            TlsPinning.learnedSetupPin(presented: edgeHash, published: nodeHash),
            edgeHash)
        // Direct route: presented == published -> same pin.
        XCTAssertEqual(
            TlsPinning.learnedSetupPin(presented: nodeHash, published: nodeHash),
            nodeHash)
        // Nothing captured: published is the fallback; none at all -> nil.
        XCTAssertEqual(
            TlsPinning.learnedSetupPin(presented: nil, published: nodeHash),
            nodeHash)
        XCTAssertNil(TlsPinning.learnedSetupPin(presented: nil, published: nil))
        XCTAssertNil(TlsPinning.learnedSetupPin(presented: "bad", published: nil))
    }

    func testReplyHashNeverOverwritesEstablishedPin() {
        let presented = String(repeating: "bb", count: 32)
        let published = String(repeating: "aa", count: 32)
        XCTAssertFalse(TlsPinning.shouldAdoptReplyFingerprint(
            existing: presented, reply: published))
        XCTAssertEqual(
            TlsPinning.pinAfterReply(existing: presented, reply: published),
            presented)
        XCTAssertTrue(TlsPinning.shouldAdoptReplyFingerprint(
            existing: presented, reply: presented))
        XCTAssertEqual(
            TlsPinning.pinAfterReply(existing: presented, reply: presented),
            presented)
        // No pin yet: a reply never creates one.
        XCTAssertFalse(TlsPinning.shouldAdoptReplyFingerprint(
            existing: nil, reply: published))
        XCTAssertNil(TlsPinning.pinAfterReply(existing: nil, reply: published))
        // No reply: the established pin stands.
        XCTAssertEqual(
            TlsPinning.pinAfterReply(existing: presented, reply: nil),
            presented)
    }

    func testPinAfterReplySemantics() {
        let presented = String(repeating: "bb", count: 32)
        let published = String(repeating: "aa", count: 32)
        XCTAssertNil(TlsPinning.pinAfterReply(existing: nil, reply: published))
        XCTAssertEqual(
            TlsPinning.pinAfterReply(existing: presented, reply: published),
            presented)
        XCTAssertEqual(
            TlsPinning.pinAfterReply(existing: presented, reply: presented),
            presented)
        XCTAssertNil(TlsPinning.pinAfterReply(existing: nil, reply: nil))
    }

    // MARK: transportError mapping (Change 4)

    private func pinnedClient(
        throwing error: Error, base: URL
    ) -> TinyWebClient {
        TinyWebClient(
            configuration: TinyWebClientConfiguration(
                baseURL: base, apiKey: "k",
                tlsCertSha256: String(repeating: "aa", count: 32)),
            transport: { _ in throw error })
    }

    func testTransportErrorCancelledWithoutRejectionIsGeneric() async {
        let base = URL(string: "https://node.test/api")!
        let client = pinnedClient(throwing: URLError(.cancelled), base: base)
        do {
            _ = try await client.health()
            XCTFail("expected throw")
        } catch let error as TinyWebClientError {
            XCTAssertNotEqual(error.message, TlsPinning.mismatchPlainMessage)
            if case .transport(let message) = error {
                XCTAssertNotEqual(message, TlsPinning.mismatchPlainMessage)
            } else { XCTFail("expected transport, got \(error)") }
        } catch { XCTFail("unexpected \(error)") }
        // Direct mapping agrees.
        XCTAssertNotEqual(
            client.mappedTransportError(from: URLError(.cancelled)).message,
            TlsPinning.mismatchPlainMessage)
    }

    func testTransportErrorCancelledWithRejectionIsTrustMessage() async {
        let base = URL(string: "https://node.test/api")!
        TlsPinRejectionLog.shared.record(
            expected: String(repeating: "aa", count: 32),
            actual: String(repeating: "bb", count: 32), baseURL: base)
        let client = pinnedClient(throwing: URLError(.cancelled), base: base)
        do {
            _ = try await client.health()
            XCTFail("expected throw")
        } catch let error as TinyWebClientError {
            XCTAssertEqual(error.message, TlsPinning.mismatchPlainMessage)
        } catch { XCTFail("unexpected \(error)") }
    }

    func testTransportErrorServerCertificateUntrustedIsTrustMessage() async {
        let base = URL(string: "https://node.test/api")!
        let client = pinnedClient(
            throwing: URLError(.serverCertificateUntrusted), base: base)
        do {
            _ = try await client.health()
            XCTFail("expected throw")
        } catch let error as TinyWebClientError {
            XCTAssertEqual(error.message, TlsPinning.mismatchPlainMessage)
        } catch { XCTFail("unexpected \(error)") }
        XCTAssertEqual(
            client.mappedTransportError(
                from: URLError(.serverCertificateUntrusted)).message,
            TlsPinning.mismatchPlainMessage)
        XCTAssertEqual(
            client.mappedTransportError(
                from: URLError(.clientCertificateRejected)).message,
            TlsPinning.mismatchPlainMessage)
    }

    func testRejectionLogLookupRespectsWindowAndBaseURL() {
        let base = URL(string: "https://node.test/api")!
        let other = URL(string: "https://other.test/api")!
        let old = Date().addingTimeInterval(-120)
        TlsPinRejectionLog.shared.record(
            expected: String(repeating: "aa", count: 32), actual: nil,
            baseURL: base, date: old)
        XCTAssertNil(TlsPinRejectionLog.shared.recentRejection(for: base, within: 60))
        XCTAssertNotNil(TlsPinRejectionLog.shared.recentRejection(for: base, within: 300))
        XCTAssertNil(TlsPinRejectionLog.shared.recentRejection(for: other, within: 300))
    }

    func testFriendlyErrorSurfacesPinMismatchVerbatim() {
        let message = FriendlyError.message(
            for: TinyWebClientError.transport(TlsPinning.mismatchPlainMessage))
        XCTAssertEqual(message, TlsPinning.mismatchPlainMessage)
    }

    func testNWTransportParseContentLengthReply() throws {
        let url = URL(string: "https://box.test/users")!
        let raw = Data("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 7\r\n\r\n{\"a\":1}EXTRA".utf8)
        let (body, response) = try PinnedNWTransport.parse(raw, url: url)
        XCTAssertEqual(String(decoding: body, as: UTF8.self), "{\"a\":1}")
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
    }

    func testNWTransportParseChunkedReply() throws {
        let url = URL(string: "https://box.test/users")!
        let raw = Data("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n7\r\n{\"a\":1}\r\n0\r\n\r\n".utf8)
        let (body, response) = try PinnedNWTransport.parse(raw, url: url)
        XCTAssertEqual(String(decoding: body, as: UTF8.self), "{\"a\":1}")
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
    }

    func testNWTransportParseSurfacesErrorStatus() throws {
        let url = URL(string: "https://box.test/users")!
        let raw = Data("HTTP/1.1 403 Forbidden\r\nContent-Length: 9\r\n\r\nforbidden".utf8)
        let (_, response) = try PinnedNWTransport.parse(raw, url: url)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 403)
    }
}
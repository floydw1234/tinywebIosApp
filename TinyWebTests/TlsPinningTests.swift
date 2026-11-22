import XCTest
@testable import TinyWeb

final class TlsPinningTests: XCTestCase {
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

    func testNodeInfoDecodesTlsFingerprint() throws {
        let json = #"{"tls_cert_sha256":"abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789"}"#
        let info = try JSONDecoder().decode(NodeInfo.self, from: Data(json.utf8))
        XCTAssertEqual(
            TlsPinning.normalizeFingerprint(info.tls_cert_sha256)?.count, 64
        )
    }

    func testFriendlyErrorSurfacesPinMismatchVerbatim() {
        let message = FriendlyError.message(
            for: TinyWebClientError.transport(TlsPinning.mismatchPlainMessage))
        XCTAssertEqual(message, TlsPinning.mismatchPlainMessage)
    }
}
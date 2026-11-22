import Foundation
import Security

/// TLS certificate pinning for the family box: the box publishes
/// SHA-256 (hex) of its leaf certificate; connections to the box's
/// own host must match that fingerprint or fail in plain words —
/// never silently fall back to the system trust store.
public enum TlsPinning {
    public static let mismatchPlainMessage =
        "This phone does not trust the family box's security certificate. Check you scanned the right code, or ask a parent for a fresh one."
    public static let unparsableCertificateMessage =
        "Could not verify the family box's security certificate. Try again in a moment."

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

    /// Pure pinning decision used by the session delegate and tests.
    public static func evaluatePin(
        requestHost: String,
        baseURL: URL,
        expectedFingerprint: String?,
        serverTrust: SecTrust?
    ) -> PinDecision {
        guard let expected = normalizeFingerprint(expectedFingerprint) else {
            return .notApplicable
        }
        guard isBoxHost(requestHost: requestHost, baseURL: baseURL) else {
            return .notApplicable
        }
        guard let serverTrust else { return .rejectUnparseable }
        guard let actual = leafCertificateFingerprintHex(serverTrust: serverTrust) else {
            return .rejectUnparseable
        }
        return fingerprintsMatch(expected: expected, actual: actual)
            ? .accept
            : .rejectMismatch(expected: expected, actual: actual)
    }

    /// Maps URLSession failures that likely mean a pin rejection.
    public static func looksLikeCertificateFailure(_ error: Error) -> Bool {
        if let urlError = error as? URLError {
            switch urlError.code {
            case .serverCertificateUntrusted, .clientCertificateRejected,
                 .secureConnectionFailed, .cancelled:
                return true
            default:
                break
            }
        }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain {
            let code = URLError.Code(rawValue: ns.code)
            switch code {
            case .serverCertificateUntrusted, .clientCertificateRejected,
                 .secureConnectionFailed, .cancelled:
                return true
            default:
                break
            }
        }
        let text = error.localizedDescription.lowercased()
        return text.contains("certificate") || text.contains("cert ")
            || text.contains("trust")
    }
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
        let decision = TlsPinning.evaluatePin(
            requestHost: challenge.protectionSpace.host,
            baseURL: baseURL,
            expectedFingerprint: expectedFingerprint,
            serverTrust: challenge.protectionSpace.serverTrust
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
        case .rejectMismatch, .rejectUnparseable:
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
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
        self.session = URLSession(configuration: .default, delegate: delegate, delegateQueue: nil)
    }
}
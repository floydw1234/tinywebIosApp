import Foundation
import os

/// Turns any failure into one short, plain sentence a parent can
/// understand. Raw HTML, raw JSON, HTTP status codes and Swift
/// error descriptions never reach the screen: the technical detail
/// is logged (status + a trimmed snippet) and only the plain
/// message is returned for the UI.
public enum FriendlyError {
    public static let cantReachBox =
        "Can't reach the family box. Check it's plugged in and you're online."
    public static let boxNotAnswering =
        "The family box isn't answering right now. Try again in a moment."
    public static let notPartOfFamily =
        "This phone isn't part of the family yet."
    public static let notConnected =
        "Not connected to the family box."
    public static let somethingWentWrong =
        "Something went wrong. Try again."

    private static let log = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "TinyWeb", category: "Errors")

    // MARK: Entry points

    /// Plain message for any thrown error. Logs the technical
    /// detail under the `Errors` category; the result is all the
    /// UI ever sees.
    public static func message(for error: Error) -> String {
        let plain = classify(error)
        log.error("Failure shown as \"\(plain, privacy: .public)\" — detail: \(detail(for: error), privacy: .public)")
        return plain
    }

    /// Plain message for a failed HTTP response given its status
    /// and raw body (e.g. a Cloudflare 502 page). Used where the
    /// response never became a typed error.
    public static func message(status: Int?, body: String?) -> String {
        let plain = classify(status: status, body: body ?? "")
        log.error("HTTP failure status=\(status.map(String.init) ?? "none", privacy: .public) shown as \"\(plain, privacy: .public)\" — body: \(trimmed(body ?? ""), privacy: .public)")
        return plain
    }

    /// Guards a string that is about to be shown (e.g. a scanner
    /// or feature-host message): plain authored copy passes
    /// through, anything technical becomes the generic message.
    public static func sanitized(_ text: String) -> String {
        if let plain = plainServerReason(text) { return plain }
        // Authored multi-sentence guidance (scanner/settings copy)
        // is longer than a server reason but still plain words.
        let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if isPlainProse(trimmedText) { return trimmedText }
        log.error("Non-plain UI text replaced — detail: \(trimmed(text), privacy: .public)")
        return somethingWentWrong
    }

    /// Technical detail for log lines only: error type, status
    /// and a trimmed description. Never show this in the UI.
    public static func detail(for error: Error) -> String {
        if let clientError = error as? TinyWebClientError {
            switch clientError {
            case .node(let status, let message):
                return "node status=\(status) message=\(trimmed(message))"
            case .http(let status, let body):
                return "http status=\(status) body=\(trimmed(body))"
            case .transport(let detail):
                return "transport \(trimmed(detail))"
            case .transportURLError(let detail, let code):
                return "transport urlError=\(code.rawValue) \(trimmed(detail))"
            case .decoding(let detail):
                return "decoding \(trimmed(detail))"
            case .missingIdentity:
                return "missingIdentity"
            case .invalidBaseURL(let value):
                return "invalidBaseURL \(trimmed(value))"
            case .missingBaseURL:
                return "missingBaseURL"
            }
        }
        return "\(type(of: error)) \(trimmed(error.localizedDescription))"
    }

    /// Whether the box could not be reached at all. Never for a
    /// certificate that was refused, nor for what the box said itself.
    static func boxIsAway(_ error: Error) -> Bool {
        (error as? TinyWebClientError)?.boxIsAway ?? TransportRetry.isRetryable(error)
    }

    // MARK: Classification

    private static func classify(_ error: Error) -> String {
        if error is FamilyStoreOpenException {
            return FamilyStoreOpenException.blockingMessage
        }
        if error as? BoxRequestError == .notConnected {
            return notConnected
        }
        if error is ChatReadersChanged {
            return ChatReadersChanged.plainMessage
        }
        if let clientError = error as? TinyWebClientError {
            return classify(clientError)
        }
        if let joinError = error as? ApproveJoinError {
            switch joinError {
            case .notEnrolled:
                return "You need to finish joining before you can approve someone else."
            case .codeUnknownOrExpired(let message):
                return plainServerReason(message) ?? somethingWentWrong
            case .codeAlreadyUsed:
                return "They have already joined — nothing left to approve."
            }
        }
        if let enrollmentError = error as? EnrollmentError {
            switch enrollmentError {
            case .missingDeviceCert, .noPendingPairing:
                return "Ask to join again to try again."
            case .invalidInviteId:
                return "That invite code is not complete. Ask the parent to show a fresh invite and try again."
            case .noIdentity, .keysNotLoaded:
                return notPartOfFamily
            }
        }
        if let groupError = error as? GroupSessionError {
            if case .sessionRetired = groupError {
                return "The people in this group changed. Try again."
            }
            return somethingWentWrong
        }
        if let exchangeError = error as? PresenceExchangeError {
            return exchangeError.plainMessage
        }
        if let entryError = error as? EntryCodeError {
            return entryError.plainMessage
        }
        if let addressError = error as? BoxAddressError {
            return addressError.plainMessage
        }
        if let urlError = error as? URLError {
            return classify(urlError)
        }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            return classify(URLError.Code(rawValue: nsError.code))
        }
        let description = error.localizedDescription
        if looksLikeHTML(description) || isGatewayText(description) {
            return boxNotAnswering
        }
        if isOfflineText(description) { return cantReachBox }
        return somethingWentWrong
    }

    private static func classify(_ error: TinyWebClientError) -> String {
        switch error {
        case .node(let status, let message):
            return classify(status: status, serverMessage: message)
        case .http(let status, let body):
            return classify(status: status, body: body)
        case .transport(let detail):
            let trimmed = detail.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed == TlsPinning.mismatchPlainMessage
                || trimmed == TlsPinning.unparsableCertificateMessage {
                return trimmed
            }
            return cantReachBox
        case .transportURLError(let detail, _):
            let trimmed = detail.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed == TlsPinning.mismatchPlainMessage
                || trimmed == TlsPinning.unparsableCertificateMessage {
                return trimmed
            }
            return cantReachBox
        case .decoding:
            return somethingWentWrong
        case .missingIdentity:
            return notPartOfFamily
        case .invalidBaseURL:
            return cantReachBox
        case .missingBaseURL:
            return TinyWebClientConfiguration.missingBaseURLMessage
        }
    }

    private static func classify(_ code: URLError.Code) -> String {
        switch code {
        case .badServerResponse:
            return boxNotAnswering
        default:
            return cantReachBox
        }
    }

    private static func classify(_ error: URLError) -> String {
        classify(error.code)
    }

    /// Status + the raw response body (no parsed `error` field yet).
    private static func classify(status: Int?, body: String) -> String {
        if isGateway(status: status, text: body) { return boxNotAnswering }
        if looksLikeHTML(body) {
            if let status, status >= 500 { return boxNotAnswering }
            return somethingWentWrong
        }
        if let jsonReason = jsonErrorReason(body) {
            return classify(status: status, serverMessage: jsonReason)
        }
        return classify(status: status, serverMessage: body)
    }

    /// Status + a candidate server reason (the node's `error`
    /// field, or a short plain-text body).
    private static func classify(status: Int?, serverMessage: String) -> String {
        if isGateway(status: status, text: serverMessage) { return boxNotAnswering }
        if let status, status == 401 || status == 403 {
            // A specific plain refusal (e.g. "not the remote
            // holder") is more helpful than the generic line and
            // is already the server's own plain words.
            if let plain = plainServerReason(serverMessage), !isGenericAuthText(plain) {
                return plain
            }
            return notPartOfFamily
        }
        if let plain = plainServerReason(serverMessage) { return plain }
        if let status {
            if status >= 500 { return boxNotAnswering }
            return somethingWentWrong
        }
        if isOfflineText(serverMessage) { return cantReachBox }
        return somethingWentWrong
    }

    // MARK: Plain-text checks

    /// The server's own short plain reason, when it really is
    /// short plain words; nil for HTML, JSON, status lines or
    /// technical descriptions, which must never be shown.
    static func plainServerReason(_ raw: String) -> String? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= 120 else { return nil }
        guard !text.contains("\n"), !looksLikeHTML(text) else { return nil }
        let lower = text.lowercased()
        let banned = ["<", ">", "{", "}", "http://", "https://", "www.",
                      "protobuf", "decoding", "the operation couldn",
                      "nserror", "error domain", "status code", "http "]
        for token in banned where lower.contains(token) { return nil }
        if lower == "internal server error" || lower == "bad gateway"
            || lower == "service unavailable" || lower == "forbidden" {
            return nil
        }
        // A bare status code (or one embedded as a word) is not
        // a plain reason.
        if text.range(of: #"\b(4\d\d|5\d\d)\b"#, options: .regularExpression) != nil {
            return nil
        }
        guard text.contains(where: \.isLetter) else { return nil }
        return text
    }

    private static func isPlainProse(_ text: String) -> Bool {
        guard !text.isEmpty, text.count <= 300, !looksLikeHTML(text) else { return false }
        let lower = text.lowercased()
        let banned = ["<", ">", "{", "}", "http://", "https://",
                      "protobuf", "the operation couldn", "nserror"]
        for token in banned where lower.contains(token) { return false }
        return text.contains(where: \.isLetter)
    }

    private static func looksLikeHTML(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower.contains("<html") || lower.contains("<!doctype")
            || lower.contains("<head") || lower.contains("<body")
            || lower.contains("</html") || lower.contains("<title>")
            || lower.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("<")
    }

    private static func jsonErrorReason(_ body: String) -> String? {
        let trimmedBody = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedBody.hasPrefix("{"),
              let data = trimmedBody.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data),
              let dictionary = object as? [String: Any] else { return nil }
        return (dictionary["error"] as? String) ?? (dictionary["message"] as? String)
    }

    private static func isGateway(status: Int?, text: String) -> Bool {
        if let status, status == 502 || status == 503 || status == 504 { return true }
        return isGatewayText(text)
    }

    private static func isGatewayText(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower.contains("bad gateway") || lower.contains("service unavailable")
            || lower.contains("gateway timeout") || lower.contains("cloudflare")
            || lower.contains("tunnel") || lower.contains("origin is unreachable")
            || lower.contains("host error")
    }

    private static func isOfflineText(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower.contains("offline") || lower.contains("not connected to the internet")
            || lower.contains("could not connect") || lower.contains("cannot connect")
            || lower.contains("timed out") || lower.contains("network connection was lost")
            || lower.contains("cannot find the host") || lower.contains("dns")
    }

    private static func isGenericAuthText(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower == "forbidden" || lower == "unauthorized"
            || lower.contains("not enrolled") || lower.contains("unauthor")
            || lower.contains("not a member") || lower.contains("authentication")
    }

    private static func trimmed(_ text: String) -> String {
        let oneLine = text.replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return oneLine.count <= 300 ? oneLine : String(oneLine.prefix(300)) + "…"
    }
}

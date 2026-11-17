import Foundation

/// Where a scanned entry code leads: setting up a new family on
/// a fresh family box. The node URL travels with the code so
/// the phone talks to the family box that issued it, not to
/// whatever node the build happened to point at. Joining an
/// existing family has no scanned entry code: it happens in
/// person, with a Bluetooth presence proof (see `Presence`).
public enum EntryRoute: Equatable {
    case setup(nodeURL: URL)
}

/// Plain failures for a scanned code that is not one of ours.
/// Every case is shown to the person as a short message; a bad
/// code never crashes and never fails silently.
public enum EntryCodeError: Error, Equatable {
    case empty
    case notOurCode
    case missingNode
    case badNode

    /// Short, warm wording for the person holding the phone.
    public var plainMessage: String {
        switch self {
        case .empty, .notOurCode:
            return "That code is not for this app. Try scanning the code again."
        case .missingNode, .badNode:
            return "That code does not say where your family box is. Ask for a fresh code and try again."
        }
    }
}

/// Builds and reads the `tinyweb://v1/...` strings shown as QR
/// codes. The only entry code is setup:
/// `tinyweb://v1/setup?node=<base-url>`. The node value is a
/// full base URL (it may itself contain a path such as `/api`),
/// so it always rides URL-encoded.
public enum EntryCode {
    public static let scheme = "tinyweb"
    public static let versionHost = "v1"

    public static func setupString(nodeBase: String) -> String {
        "\(scheme)://\(versionHost)/setup?node=\(encoded(nodeBase))"
    }

    /// Strict query encoding: everything but letters, digits and
    /// `-._~` is escaped, so a node URL survives the round trip.
    private static func encoded(_ value: String) -> String {
        let allowed = CharacterSet(
            charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    /// Parses one scanned string. Throws `EntryCodeError` for
    /// anything that is not a well-formed code of ours.
    public static func parse(_ raw: String) throws -> EntryRoute {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw EntryCodeError.empty }
        guard let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == Self.scheme,
              components.host?.lowercased() == versionHost else {
            throw EntryCodeError.notOurCode
        }
        guard components.path == "/setup" else { throw EntryCodeError.notOurCode }

        let items = components.queryItems ?? []
        func value(_ name: String) -> String? {
            items.first { $0.name == name }?.value?
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard let nodeText = value("node"), !nodeText.isEmpty else {
            throw EntryCodeError.missingNode
        }
        guard let nodeURL = URL(string: nodeText),
              let nodeScheme = nodeURL.scheme?.lowercased(),
              nodeScheme == "http" || nodeScheme == "https",
              let host = nodeURL.host, !host.isEmpty else {
            throw EntryCodeError.badNode
        }
        return .setup(nodeURL: nodeURL)
    }
}

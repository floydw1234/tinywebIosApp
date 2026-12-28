import Foundation

/// Where a scanned entry code leads: setting up a new family on
/// a fresh family box, or joining an existing family via a
/// parent's invite. The node URL travels with the code so
/// the phone talks to the family box that issued it, not to
/// whatever node the build happened to point at. Joining still
/// needs the in-person Bluetooth presence proof (see
/// `Presence`); the invite only identifies which pending
/// enrollment the parent expects.
public enum EntryRoute: Equatable {
    case setup(nodeURL: URL)
    case invite(nodeURL: URL, inviteId: String)
    /// Clan (neighborhood) variants: same node-base carriage and
    /// same setup/invite flows, but the stored `FamilyRecord`
    /// gets `kind == .clan` so the House re-aims at the clan
    /// dataset. No new wire contract — only the local record kind.
    case clanSetup(nodeURL: URL)
    case clanInvite(nodeURL: URL, inviteId: String)

    /// The node base every route talks to.
    public var nodeURL: URL {
        switch self {
        case .setup(let url), .clanSetup(let url): return url
        case .invite(let url, _), .clanInvite(let url, _): return url
        }
    }

    /// Family kind this route stores on its record.
    public var familyKind: FamilyKind {
        switch self {
        case .clanSetup, .clanInvite: return .clan
        case .setup, .invite: return .home
        }
    }

    public var isClan: Bool { familyKind == .clan }
}

/// Plain failures for a scanned code that is not one of ours.
/// Every case is shown to the person as a short message; a bad
/// code never crashes and never fails silently.
public enum EntryCodeError: Error, Equatable {
    case empty
    case notOurCode
    case missingNode
    case badNode
    case missingInvite
    case badInvite

    /// Short, warm wording for the person holding the phone.
    public var plainMessage: String {
        switch self {
        case .empty, .notOurCode:
            return "That code is not for this app. Try scanning the code again."
        case .missingNode, .badNode:
            return "That code does not say where your family box is. Ask for a fresh code and try again."
        case .missingInvite, .badInvite:
            return "That invite code is not complete. Ask the parent to show a fresh invite and try again."
        }
    }
}

/// Builds and reads the `tinyweb://v1/...` strings shown as QR
/// codes. Entry codes are setup:
/// `tinyweb://v1/setup?node=<base-url>` and invite:
/// `tinyweb://v1/invite?node=<base-url>&inv=<invite-id-hex>`.
/// The node value is a full base URL (it may itself contain a
/// path such as `/api`), so it always rides URL-encoded. An
/// invite id is 16 random bytes as 32 lowercase hex chars; it
/// only identifies a pending enrollment — approving always
/// needs the in-person Bluetooth presence proof.
public enum EntryCode {
    public static let scheme = "tinyweb"
    public static let versionHost = "v1"
    public static let inviteIdByteCount = 16
    public static let inviteIdHexCount = 32

    public static func setupString(nodeBase: String) -> String {
        "\(scheme)://\(versionHost)/setup?node=\(encoded(nodeBase))"
    }

    /// The setup code a setup QR may carry beside the address: what a
    /// new box shows whoever set it up, and asks the founding phone for.
    public static func setupCode(in raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (try? parse(trimmed)) != nil else { return nil }
        return URLComponents(string: trimmed)?.queryItems?
            .first { $0.name == "code" }?.value.flatMap { $0.isEmpty ? nil : $0 }
    }

    public static func inviteString(nodeBase: String, inviteId: String) -> String {
        "\(scheme)://\(versionHost)/invite?node=\(encoded(nodeBase))&inv=\(encoded(inviteId))"
    }

    public static func inviteString(nodeURL: URL, inviteId: String) -> String {
        inviteString(nodeBase: nodeURL.absoluteString, inviteId: inviteId)
    }

    public static func clanSetupString(nodeBase: String) -> String {
        "\(scheme)://\(versionHost)/clan-setup?node=\(encoded(nodeBase))"
    }

    public static func clanInviteString(nodeBase: String, inviteId: String) -> String {
        "\(scheme)://\(versionHost)/clan-invite?node=\(encoded(nodeBase))&inv=\(encoded(inviteId))"
    }

    /// A fresh invite id: 16 random bytes, lowercase hex.
    public static func makeInviteId() -> String {
        var bytes = [UInt8](repeating: 0, count: inviteIdByteCount)
        for index in bytes.indices {
            bytes[index] = UInt8.random(in: UInt8.min...UInt8.max)
        }
        return Data(bytes).twHex
    }

    /// True for a well-formed invite id (32 lowercase hex chars).
    public static func isWellFormedInviteId(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count == inviteIdHexCount else { return false }
        return trimmed.allSatisfy { char in
            ("0"..."9").contains(char) || ("a"..."f").contains(char)
        }
    }

    /// Strict query encoding: everything but letters, digits and
    /// `-._~` is escaped, so a node URL survives the round trip.
    private static func encoded(_ value: String) -> String {
        let allowed = CharacterSet(
            charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    /// The one rule for what counts as a family box URL:
    /// non-blank, parseable, `http`/`https`, non-empty host.
    /// Owned here (the code that carries URLs between phones) and
    /// reused by the persisted-family reader, so a stored blank
    /// or malformed URL reads as unconfigured through the same
    /// validation a scanned code passes. `nil` otherwise.
    public static func validatedNodeURL(_ text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty else {
            return nil
        }
        return url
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
        let items = components.queryItems ?? []
        func value(_ name: String) -> String? {
            items.first { $0.name == name }?.value?
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        func nodeURL() throws -> URL {
            guard let nodeText = value("node"), !nodeText.isEmpty else {
                throw EntryCodeError.missingNode
            }
            guard let url = EntryCode.validatedNodeURL(nodeText) else {
                throw EntryCodeError.badNode
            }
            return url
        }
        switch components.path {
        case "/setup":
            return .setup(nodeURL: try nodeURL())
        case "/clan-setup":
            return .clanSetup(nodeURL: try nodeURL())
        case "/clan-invite":
            let url = try nodeURL()
            guard let inviteId = value("inv"), !inviteId.isEmpty else {
                throw EntryCodeError.missingInvite
            }
            guard isWellFormedInviteId(inviteId) else {
                throw EntryCodeError.badInvite
            }
            return .clanInvite(nodeURL: url, inviteId: inviteId)
        case "/invite":
            let url = try nodeURL()
            guard let inviteId = value("inv"), !inviteId.isEmpty else {
                throw EntryCodeError.missingInvite
            }
            guard isWellFormedInviteId(inviteId) else {
                throw EntryCodeError.badInvite
            }
            return .invite(nodeURL: url, inviteId: inviteId)
        default:
            throw EntryCodeError.notOurCode
        }
    }
}

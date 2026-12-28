import Foundation

/// What a web pass lets a computer do. The box holds it to that.
public enum WebSigninScope: String, Equatable {
    /// Adding movies and shows to the Living Room, nothing else.
    case livingRoomUploads = "living-room-uploads"
    /// What this member does in the Kitchen, the Game Room, the Living
    /// Room and on the photo wall.
    case household
}

/// A browser asking to be let in, as its QR code names it.
public struct WebSigninRequest: Equatable, Identifiable {
    public let box: String
    public let requestIdHex: String
    public let browserPubkeyHex: String
    public let label: String
    /// Nil when the code asks for something this app does not know,
    /// which is never signed.
    public let scope: WebSigninScope?
    public var id: String { requestIdHex }
}

/// A browser this member let in and has not taken back
/// (GET /web/passes).
public struct WebPassRow: Equatable, Decodable, Identifiable {
    public let browser_pubkey: String
    public let label: String
    public let issued_at: UInt64
    public let expires_at: UInt64
    /// As the box wrote it: a computer whose scope this app does not
    /// know can still be signed out.
    public let scope: String?
    public var id: String { browser_pubkey }
}

public enum WebSigninError: Error, Equatable { case unknownScope }

struct WebPassList: Decodable {
    let passes: [WebPassRow]
}

/// Sign in on a computer with this phone (the box's webpass
/// module; the page's utils/webSignin.ts; Android's WebSignin).
/// The computer shows a QR code naming its box, a request and its
/// own key. This phone, which alone holds the member key, signs a
/// web pass for exactly that key and the scope the code names, for
/// thirty days. The phone never connects to an
/// address the QR names; the box only tells which family the
/// computer is signing into.
public enum WebSignin {
    public static let qrPrefix = "tinyweb://web-signin?"
    public static let passSeconds: UInt64 = 30 * 24 * 60 * 60
    static let maxLabelBytes = 80

    public static func isSigninCode(_ raw: String) -> Bool {
        raw.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix(qrPrefix)
    }

    /// The request a sign-in code names, or nil when it is not a
    /// complete one.
    public static func parse(_ raw: String) -> WebSigninRequest? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.hasPrefix(qrPrefix) else { return nil }
        var fields: [String: String] = [:]
        for pair in text.dropFirst(qrPrefix.count).split(separator: "&") {
            // A scope without a value is an unknown one, not a missing one.
            if pair == "scope" { fields["scope"] = "" }
            guard let at = pair.firstIndex(of: "="), at != pair.startIndex else { continue }
            func decode(_ s: Substring) -> String? {
                String(s).replacingOccurrences(of: "+", with: " ").removingPercentEncoding
            }
            guard let key = decode(pair[..<at]),
                  let value = decode(pair[pair.index(after: at)...]) else { return nil }
            fields[key] = value
        }
        guard let box = fields["box"],
              let request = fields["request"]?.lowercased(),
              let browser = fields["browser"]?.lowercased(),
              let label = fields["label"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              isHex(request, bytes: 16), isHex(browser, bytes: 32),
              label.utf8.count <= maxLabelBytes,
              !label.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              origin(box) != nil
        else { return nil }
        // A computer that names no scope is the upload page.
        let scope = fields["scope"].map(WebSigninScope.init(rawValue:)) ?? .livingRoomUploads
        return WebSigninRequest(
            box: box, requestIdHex: request, browserPubkeyHex: browser, label: label, scope: scope)
    }

    private static func isHex(_ text: String, bytes: Int) -> Bool {
        text.count == bytes * 2 && text.allSatisfy { ("0"..."9").contains($0) || ("a"..."f").contains($0) }
    }

    /// scheme://host:port with the default port written out, or nil.
    static func origin(_ url: String) -> String? {
        guard let parts = URLComponents(string: url.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = parts.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = parts.host?.lowercased(), !host.isEmpty else { return nil }
        let port = parts.port ?? (scheme == "https" ? 443 : 80)
        return "\(scheme)://\(host):\(port)"
    }

    /// Whether the code is for this family's box.
    public static func isForBox(
        _ request: WebSigninRequest, familyBaseURL: String, places: BoxPlaces? = nil
    ) -> Bool {
        guard let theirs = origin(request.box) else { return false }
        // A computer at home may have the box open by its local name.
        return [familyBaseURL, places?.address, places?.local].contains { $0.flatMap(origin) == theirs }
    }

    /// The host to name to the person when the code is for
    /// another box.
    public static func boxHost(_ request: WebSigninRequest) -> String {
        URLComponents(string: request.box)?.host ?? request.box
    }

    /// Byte-identical to identity.rs `web_pass_digest`.
    public static func passDigest(
        memberPubkey: Data, browserPubkey: Data, scope: String, label: String,
        issuedAt: UInt64, expiresAt: UInt64
    ) throws -> Data {
        try Digests.require32(memberPubkey, .invalidMemberPubkeyLength)
        try Digests.require32(browserPubkey, .invalidBrowserPubkeyLength)
        return Digests.sha256(Digests.concat([
            Data("TWWEBPASS\0".utf8),
            memberPubkey,
            browserPubkey,
            Digests.u64le(issuedAt),
            Digests.u64le(expiresAt),
            Digests.sha256(Data(scope.utf8)),
            Digests.sha256(Data(label.utf8)),
        ]))
    }

    /// POST /web/signin/approve body: the pass, signed with the
    /// member key.
    public static func approveBody(
        identity: TinyWebIdentity, request: WebSigninRequest, issuedAt: UInt64
    ) throws -> [String: Any] {
        guard let scope = request.scope?.rawValue else { throw WebSigninError.unknownScope }
        let expiresAt = issuedAt + passSeconds
        let digest = try passDigest(
            memberPubkey: identity.member.publicKey,
            browserPubkey: try TinyWebHex.decode(request.browserPubkeyHex),
            scope: scope, label: request.label, issuedAt: issuedAt, expiresAt: expiresAt)
        let signature = try SodiumKit.signDetached(message: digest, secretKey: identity.member.secretKey)
        return [
            "request_id": request.requestIdHex,
            "browser_pubkey": request.browserPubkeyHex,
            "scope": scope,
            "label": request.label,
            "issued_at": NSNumber(value: issuedAt),
            "expires_at": NSNumber(value: expiresAt),
            "signature": signature.twHex,
        ]
    }
}

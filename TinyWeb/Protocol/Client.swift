import Foundation
import Security

/// An enrolled identity: the member keypair (request signing,
/// 1:1 payloads, group message signing) and the device keypair
/// (event + share signing), as held by `EnrollmentManager`.
public struct TinyWebIdentity: Equatable {
    public let member: TWSignKeyPair
    public let device: TWSignKeyPair

    public init(member: TWSignKeyPair, device: TWSignKeyPair) {
        self.member = member
        self.device = device
    }

    public var memberPubkeyHex: String { member.publicKey.twHex }
    public var devicePubkeyHex: String { device.publicKey.twHex }
}

/// Content types from `envelope.proto` / `sessions.rs` / `events.rs`.
public enum TinyWebContentType {
    public static let groupKeyShare: UInt32 = 25
    public static let conversationMetadata: UInt32 = 35
    public static let calendarEvent: UInt32 = 162
    public static let messageReaction: UInt32 = 163
    public static let memberLocation: UInt32 = 164
    public static let blobAnnouncement: UInt32 = 165
    public static let watchProgress: UInt32 = 167
    public static let callSignal: UInt32 = 168
    public static let tvState: UInt32 = 169
    public static let couchSeat: UInt32 = 170
    public static let couchChat: UInt32 = 171
    public static let missedCallNote: UInt32 = 172
    public static let groupCallNote: UInt32 = 173
    public static let gameRecord: UInt32 = 174
    public static let gameChat: UInt32 = 175
    public static let photoComment: UInt32 = 176
    public static let lobbyPresence: UInt32 = 177
    public static let lobbySignal: UInt32 = 178
    public static let announcement: UInt32 = 179
    public static let eventRsvp: UInt32 = 180
    public static let choreDefinition: UInt32 = 181
    public static let choreUpdate: UInt32 = 182
    public static let photoPost: UInt32 = 184
    /// 185 is spoken for (locked photos).
    public static let savedGroupKey: UInt32 = 186
}

/// Shared TV state as `GET /watch/tv` returns it (hex ids;
/// off = empty ids, status "off").
public struct NodeTVState: Codable, Equatable, CarriesCapabilities {
    public var item_id: String
    public var status: String // "playing" | "paused" | "off"
    public var position_seconds: UInt64
    /// Speed multiplier while playing; server sends effective 1.0 when unset.
    public var playback_rate: Double
    public var stamped_at: UInt64
    public var remote_member_pubkey: String
    public var remote_device_pubkey: String
    public var session_id: String
    public var updated_at: UInt64
    public var actor_member_pubkey: String
    public var actor_device_pubkey: String
    public var capabilities: Capabilities?

    public init(
        item_id: String = "", status: String = "off", position_seconds: UInt64 = 0,
        playback_rate: Double = 1, stamped_at: UInt64 = 0,
        remote_member_pubkey: String = "",
        remote_device_pubkey: String = "", session_id: String = "",
        updated_at: UInt64 = 0, actor_member_pubkey: String = "",
        actor_device_pubkey: String = "", capabilities: Capabilities? = nil
    ) {
        self.item_id = item_id; self.status = status
        self.position_seconds = position_seconds
        self.playback_rate = TV.playbackRateEffective(playback_rate)
        self.stamped_at = stamped_at
        self.remote_member_pubkey = remote_member_pubkey
        self.remote_device_pubkey = remote_device_pubkey
        self.session_id = session_id; self.updated_at = updated_at
        self.actor_member_pubkey = actor_member_pubkey
        self.actor_device_pubkey = actor_device_pubkey
        self.capabilities = capabilities
    }

    public static let off = NodeTVState()

    private enum CodingKeys: String, CodingKey {
        case item_id, status, position_seconds, playback_rate, stamped_at
        case remote_member_pubkey, remote_device_pubkey, session_id
        case updated_at, actor_member_pubkey, actor_device_pubkey, capabilities
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        item_id = try c.decodeIfPresent(String.self, forKey: .item_id) ?? ""
        status = try c.decodeIfPresent(String.self, forKey: .status) ?? "off"
        position_seconds = try c.decodeIfPresent(UInt64.self, forKey: .position_seconds) ?? 0
        playback_rate = TV.playbackRateEffective(
            try c.decodeIfPresent(Double.self, forKey: .playback_rate) ?? 0
        )
        stamped_at = try c.decodeIfPresent(UInt64.self, forKey: .stamped_at) ?? 0
        remote_member_pubkey = try c.decodeIfPresent(String.self, forKey: .remote_member_pubkey) ?? ""
        remote_device_pubkey = try c.decodeIfPresent(String.self, forKey: .remote_device_pubkey) ?? ""
        session_id = try c.decodeIfPresent(String.self, forKey: .session_id) ?? ""
        updated_at = try c.decodeIfPresent(UInt64.self, forKey: .updated_at) ?? 0
        actor_member_pubkey = try c.decodeIfPresent(String.self, forKey: .actor_member_pubkey) ?? ""
        actor_device_pubkey = try c.decodeIfPresent(String.self, forKey: .actor_device_pubkey) ?? ""
        capabilities = try c.decodeIfPresent(Capabilities.self, forKey: .capabilities)
    }
}

/// One current couch seat as `GET /watch/couch` returns it.
public struct NodeCouchSeat: Codable, Equatable, Identifiable {
    public var member_pubkey: String
    public var updated_at: UInt64
    public var id: String { member_pubkey }
    public init(member_pubkey: String, updated_at: UInt64 = 0) {
        self.member_pubkey = member_pubkey; self.updated_at = updated_at
    }
}

/// One couch chat line as `GET /watch/chat` returns it.
public struct NodeCouchChatLine: Codable, Equatable, Identifiable {
    public var message_id: String
    public var member_pubkey: String
    public var kind: String // "text" | "remote_request"
    public var text: String
    public var created_at: UInt64
    public var id: String { message_id }
    public init(message_id: String, member_pubkey: String, kind: String, text: String = "", created_at: UInt64 = 0) {
        self.message_id = message_id; self.member_pubkey = member_pubkey
        self.kind = kind; self.text = text; self.created_at = created_at
    }
}

/// One item on the family Watch shelf as `GET /watch/items`
/// returns it.
public struct NodeWatchItem: Codable, Equatable, Identifiable {
    public var item_id: String // hex, 16 bytes
    public var title: String
    public var kind: String // "movie" | "episode"
    public var show_title: String
    public var season: Int
    public var episode: Int
    public var runtime_seconds: UInt64
    public var media_blob_id: String // hex
    public var poster_blob_id: String // hex, "" when none
    public var format: String
    public var added_by_member_pubkey: String
    public var added_by_device_pubkey: String
    public var created_at: UInt64
    public var updated_at: UInt64

    public var id: String { item_id }

    public init(
        item_id: String, title: String, kind: String,
        show_title: String = "", season: Int = 0, episode: Int = 0,
        runtime_seconds: UInt64 = 0, media_blob_id: String = "",
        poster_blob_id: String = "", format: String = "",
        added_by_member_pubkey: String = "",
        added_by_device_pubkey: String = "",
        created_at: UInt64 = 0, updated_at: UInt64 = 0
    ) {
        self.item_id = item_id
        self.title = title
        self.kind = kind
        self.show_title = show_title
        self.season = season
        self.episode = episode
        self.runtime_seconds = runtime_seconds
        self.media_blob_id = media_blob_id
        self.poster_blob_id = poster_blob_id
        self.format = format
        self.added_by_member_pubkey = added_by_member_pubkey
        self.added_by_device_pubkey = added_by_device_pubkey
        self.created_at = created_at
        self.updated_at = updated_at
    }
}

/// The caller's own progress for one item as
/// `GET /watch/progress` returns it.
public struct NodeWatchProgress: Codable, Equatable {
    public var item_id: String
    public var member_pubkey: String
    public var position_seconds: UInt64
    public var watched: Bool
    public var updated_at: UInt64

    public init(item_id: String, member_pubkey: String, position_seconds: UInt64, watched: Bool, updated_at: UInt64) {
        self.item_id = item_id
        self.member_pubkey = member_pubkey
        self.position_seconds = position_seconds
        self.watched = watched
        self.updated_at = updated_at
    }
}

/// One call signal addressed to my devices as
/// `GET /calls/signals` returns it (hex fields).
public struct NodeCallSignal: Codable, Equatable {
    public var call_id: String // hex, 16 bytes
    public var kind: String // invite | accept | decline | end | candidate
    public var from_member_pubkey: String // hex
    public var from_device_pubkey: String // hex
    public var media_fingerprint: String
    public var payload: String
    public var created_at: UInt64
    /// Hex of the `CallSignal` as the caller's phone signed it, and what
    /// shows that phone is the caller's; nil from an older box.
    public var record: String?
    public var from_voucher: PhoneVoucher?

    public init(
        call_id: String, kind: String, from_member_pubkey: String,
        from_device_pubkey: String, media_fingerprint: String = "",
        payload: String = "", created_at: UInt64 = 0,
        record: String? = nil, from_voucher: PhoneVoucher? = nil
    ) {
        self.record = record
        self.from_voucher = from_voucher
        self.call_id = call_id
        self.kind = kind
        self.from_member_pubkey = from_member_pubkey
        self.from_device_pubkey = from_device_pubkey
        self.media_fingerprint = media_fingerprint
        self.payload = payload
        self.created_at = created_at
    }
}

/// Success reply from `POST /watch/stream-token`.
public struct StreamTokenResult: Codable, Equatable {
    public var stream_token: String
    public var expires_at: UInt64

    public init(stream_token: String, expires_at: UInt64) {
        self.stream_token = stream_token
        self.expires_at = expires_at
    }
}

/// One member's current location as `GET /locations` returns it.
/// Only members currently sharing appear in the reply.
public struct NodeLocation: Codable, Equatable {
    public var member_pubkey: String // hex
    public var latitude: Double
    public var longitude: Double
    public var accuracy: Double // meters
    public var updated_at: UInt64 // seconds

    public init(member_pubkey: String, latitude: Double, longitude: Double, accuracy: Double, updated_at: UInt64) {
        self.member_pubkey = member_pubkey
        self.latitude = latitude
        self.longitude = longitude
        self.accuracy = accuracy
        self.updated_at = updated_at
    }
}

/// Errors thrown by `TinyWebClient`. Node failures carry the node's
/// `error` field and the HTTP status; nothing is swallowed.
public enum TinyWebClientError: Error, Equatable {
    /// The node answered a non-2xx status with an `error` field.
    case node(status: Int, message: String)
    /// Non-2xx without a parseable `error` field (raw body kept).
    case http(status: Int, body: String)
    /// The request never reached the node (DNS, TLS, offline...).
    case transport(String)
    /// A transport failure whose underlying `URLError` code is in
    /// `TransportRetry.retryableCodes`, preserved so the launch
    /// refresh can classify it for retry. Other `URLError`s (and
    /// non-URL transport failures) use `transport`, so a code that
    /// was never preserved can never be retried by mistake.
    case transportURLError(String, URLError.Code)
    /// A 2xx body did not decode as the expected shape.
    case decoding(String)
    /// A signed call was attempted without an identity.
    case missingIdentity
    case invalidBaseURL(String)
    /// Wire/push was attempted with no family box URL configured
    /// (blank build setting and no family record naming a box).
    /// Refused before any transport: an unconfigured phone never
    /// talks to a box nobody named.
    case missingBaseURL

    public var status: Int? {
        switch self {
        case .node(let status, _), .http(let status, _): return status
        default: return nil
        }
    }

    /// The box was not reached, or only whatever stands in front of it
    /// was. Never a certificate that was refused, nor anything the box
    /// said itself.
    var boxIsAway: Bool {
        switch self {
        case .transportURLError(_, let code): return TransportRetry.retryableCodes.contains(code)
        case .http(let status, _): return [502, 503, 504].contains(status) || (520...530).contains(status)
        default: return false
        }
    }

    public var message: String {
        switch self {
        case .node(_, let message): return message
        case .http(let status, let body): return body.isEmpty ? "HTTP \(status)" : body
        case .transport(let detail): return detail
        case .transportURLError(let detail, _): return detail
        case .decoding(let detail): return detail
        case .missingIdentity: return "No enrolled identity loaded."
        case .invalidBaseURL(let value): return "Invalid node base URL: \(value)"
        case .missingBaseURL: return TinyWebClientConfiguration.missingBaseURLMessage
        }
    }
}

/// Why the family's address was not changed, in words for the person
/// changing it.
enum BoxAddressError: Error, Equatable {
    case notAnAddress, notThere, oldBox

    var plainMessage: String {
        switch self {
        case .notAnAddress:
            return "That isn't an address phones can use. It should look like https://family.example.com"
        case .notThere:
            return "Your family's box doesn't answer at that address yet. Set the address up first, then try again. Nothing was changed."
        case .oldBox:
            return "Your family's box needs an update before its address can be changed."
        }
    }
}

/// Which failures the launch refresh may retry: transient
/// transport failures only. HTTP status errors, decode errors,
/// app-level errors and certificate/pin errors are never in this
/// set, so they can never be retried by mistake.
public enum TransportRetry {
    public static let retryableCodes: Set<URLError.Code> = [
        .timedOut, .networkConnectionLost, .notConnectedToInternet,
        .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed,
        .internationalRoamingOff, .callIsActive, .dataNotAllowed,
    ]

    /// True only for a retryable transport failure, unwrapping
    /// `TinyWebClientError.transportURLError` (the form the client
    /// surfaces) as well as a raw `URLError` / `NSURLErrorDomain`
    /// `NSError` that never went through the client.
    public static func isRetryable(_ error: Error) -> Bool {
        if let clientError = error as? TinyWebClientError {
            if case .transportURLError(_, let code) = clientError {
                return retryableCodes.contains(code)
            }
            return false
        }
        if let urlError = error as? URLError {
            return retryableCodes.contains(urlError.code)
        }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain {
            return retryableCodes.contains(URLError.Code(rawValue: ns.code))
        }
        return false
    }
}

/// Node location + API key. Resolved from the app Info.plist
/// (`TWNodeBase` / `TWApiKey`, fed by Config.xcconfig) with
/// injectable overrides for tests.
///
/// `baseURL == nil` is the explicit unconfigured state: no build
/// box was named and no family record names one either. Nothing
/// invents a host to fill it — wire/push refuse with
/// `TinyWebClientError.missingBaseURL` until a scanned code (or a
/// configured build) names the family's own box. CB-7: a blank
/// URL is never a silent pointer at the dev box.
public struct TinyWebClientConfiguration: Equatable {
    public var baseURL: URL?
    public var apiKey: String
    /// Fallback anchor for HTTPS to `baseURL`'s host: this
    /// leaf-certificate SHA-256 (hex) decides only when system
    /// trust cannot verify the route; a publicly trusted cert
    /// for the host is accepted regardless. Omit until the box
    /// identity is learned.
    public var tlsCertSha256: String?

    public init(baseURL: URL?, apiKey: String = "", tlsCertSha256: String? = nil) {
        self.baseURL = baseURL
        self.apiKey = apiKey
        self.tlsCertSha256 = tlsCertSha256
    }

    /// The one missing-box message: shown whenever wire/push is
    /// attempted before any family box URL is known. Wording
    /// matches Android's `NodeUrlGate.MISSING_MESSAGE`.
    public static let missingBaseURLMessage =
        "This family's box address isn't set yet. Scan a code from your family box to continue."

    /// The API key the same resolution reads from the Info.plist
    /// (override wins). Factored out so the unconfigured entry
    /// point keeps the configured key without a second resolver.
    static func apiKeyValue(
        _ info: [String: Any], override: String? = nil
    ) -> String {
        (override ?? (info["TWApiKey"] as? String) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// - Parameters:
    ///   - baseURLOverride: wins over the Info.plist value when set.
    ///   - apiKeyOverride: wins over the Info.plist value when set.
    ///   - infoDictionary: defaults to the main bundle's Info.plist.
    /// - Throws: `.missingBaseURL` when the resolved base string
    ///   is blank — an unconfigured build refuses instead of
    ///   falling back to any default host.
    public static func fromInfoPlist(
        baseURLOverride: String? = nil,
        apiKeyOverride: String? = nil,
        infoDictionary: [String: Any]? = nil
    ) throws -> TinyWebClientConfiguration {
        let info = infoDictionary ?? Bundle.main.infoDictionary ?? [:]
        let baseString = (baseURLOverride ?? (info["TWNodeBase"] as? String) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !baseString.isEmpty else {
            throw TinyWebClientError.missingBaseURL
        }
        guard let url = URL(string: baseString) else {
            throw TinyWebClientError.invalidBaseURL(baseString)
        }
        return TinyWebClientConfiguration(
            baseURL: url, apiKey: apiKeyValue(info, override: apiKeyOverride))
    }
}

// MARK: - JSON model shapes (exactly as webui/src/api.ts)

/// Family configuration from `GET /household/config`:
/// JSON `{ "enabled_apps": ["chat", "events", ...],
/// "household_name": "The Smiths" }`. The household name field
/// is exactly `household_name` (contract-checked against the
/// box parser Dec 9). `enabledApps == nil` means unrestricted
/// (no config published or the field is absent/null); a missing
/// or blank `household_name` means the box has not named the
/// household, and callers fall back to the display name.
public struct FamilyConfig: Codable, Equatable, CarriesCapabilities {
    public var enabledApps: [String]?
    public var householdName: String?
    public var capabilities: Capabilities?

    public init(
        enabledApps: [String]? = nil, householdName: String? = nil,
        capabilities: Capabilities? = nil
    ) {
        self.enabledApps = enabledApps
        self.householdName = householdName
        self.capabilities = capabilities
    }

    public static let unrestricted = FamilyConfig(enabledApps: nil)

    private enum CodingKeys: String, CodingKey {
        case enabledApps = "enabled_apps"
        case householdName = "household_name"
        case capabilities
    }

    /// The household name with surrounding whitespace removed,
    /// or nil when the box sent none or only whitespace.
    public var trimmedHouseholdName: String? {
        guard let householdName else { return nil }
        let trimmed = householdName.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

/// Box-to-box sync snapshot from `GET /sync/status` (signed).
public struct SyncPeerStatus: Codable, Equatable {
    public var hostname: String
    public var api_port: Int
    public var trusted: Bool
    public var last_round_unix: Int?
    public var in_sync: Bool?
    public var pulled: Int?
    public var refused: Int?
    public var blobs: Int?
    public var blobs_refused: Int?
    public var error: String?
}

public struct SyncStatus: Codable, Equatable {
    public var own_records: Int
    public var own_blobs: Int
    public var peers: [SyncPeerStatus]
}

/// One user as `GET /users` returns them. The box omits
/// `pubkey`/`username`/`age` when the DB value is null
/// (`handle_get_users`), so decoding is tolerant per field: a
/// missing username falls back to the shortened pubkey, and a
/// missing pubkey throws here so the list decoder can skip
/// just that row instead of failing the whole list.
public struct NodeUser: Codable, Equatable {
    public var pubkey: String
    public var username: String
    public var age: Int?

    public init(pubkey: String, username: String, age: Int? = nil) {
        self.pubkey = pubkey
        self.username = username
        self.age = age
    }

    private enum CodingKeys: String, CodingKey { case pubkey, username, age }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        pubkey = try c.decode(String.self, forKey: .pubkey)
        username = try c.decodeIfPresent(String.self, forKey: .username) ?? TinyWebHex.short(pubkey)
        age = try c.decodeIfPresent(Int.self, forKey: .age)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(pubkey, forKey: .pubkey)
        try c.encode(username, forKey: .username)
        try c.encodeIfPresent(age, forKey: .age)
    }
}

public struct EnrollBeginResult: Codable, Equatable {
    public var status: String
    public var code: String
    public var expires_at: UInt64
    public var member_pubkey: String
    public var device_pubkey: String
    public var tls_cert_sha256: String?
}

/// Identity hints from `GET /node/info` (unsigned).
public struct NodeInfo: Codable, Equatable {
    public var tls_cert_sha256: String?
    public var node_pubkey: String?

    public init(tls_cert_sha256: String? = nil, node_pubkey: String? = nil) {
        self.tls_cert_sha256 = tls_cert_sha256
        self.node_pubkey = node_pubkey
    }
}

/// Success reply from `POST /enroll/approve` (parent path).
public struct EnrollApproveResult: Codable, Equatable {
    public var status: String
    public var member_pubkey: String
    public var device_pubkey: String
    public var approver: String

    public init(status: String, member_pubkey: String, device_pubkey: String, approver: String) {
        self.status = status
        self.member_pubkey = member_pubkey
        self.device_pubkey = device_pubkey
        self.approver = approver
    }
}

public struct EnrollStatusResult: Codable, Equatable {
    public var status: String // pending | approved | expired | unknown
    public var member_pubkey: String?
    public var device_pubkey: String?
    public var expires_at: UInt64?
    /// With `approved`: true for a fledgling joining a family where
    /// parents read a kid's chats. Nil from an older box.
    public var parents_read_chats: Bool?
}

/// Signed approver lookup reply from `GET /enroll/pending`.
/// Joiner details are present only when `status == "pending"`.
/// `invite_id` is present when the joiner began with a parent's
/// invite; `code` names the entry in list replies. List entries
/// carry `code_hash` (the pending's pairing-code hash, 64
/// lowercase hex) instead of a raw code: the node stores only
/// the hash, so a raw code is never returned in the list.
public struct EnrollPendingResult: Codable, Equatable {
    public var status: String // pending | approved | expired | unknown
    public var code: String?
    public var code_hash: String?
    public var invite_id: String?
    public var display_name: String?
    public var device_label: String?
    public var member_pubkey: String?
    public var device_pubkey: String?
    public var cert_hash: String?
    public var expires_at: UInt64?
    public var is_fledgling: Bool?
    public var fledgling_sponsor_member_pubkey: String?

    public init(
        status: String,
        code: String? = nil,
        code_hash: String? = nil,
        invite_id: String? = nil,
        display_name: String? = nil,
        device_label: String? = nil,
        member_pubkey: String? = nil,
        device_pubkey: String? = nil,
        cert_hash: String? = nil,
        expires_at: UInt64? = nil,
        is_fledgling: Bool? = nil,
        fledgling_sponsor_member_pubkey: String? = nil
    ) {
        self.status = status
        self.code = code
        self.code_hash = code_hash
        self.invite_id = invite_id
        self.display_name = display_name
        self.device_label = device_label
        self.member_pubkey = member_pubkey
        self.device_pubkey = device_pubkey
        self.cert_hash = cert_hash
        self.expires_at = expires_at
        self.is_fledgling = is_fledgling
        self.fledgling_sponsor_member_pubkey = fledgling_sponsor_member_pubkey
    }
}

/// List reply from `GET /enroll/pending` (signed): every entry
/// still pending. Accepts `pending` or `entries` wrappers and a
/// bare array, so the filter by invite id works whichever shape
/// the box sends.
public struct EnrollPendingListResult: Decodable, Equatable, CarriesCapabilities {
    public var entries: [EnrollPendingResult]
    public var capabilities: Capabilities?

    public init(entries: [EnrollPendingResult], capabilities: Capabilities? = nil) {
        self.entries = entries
        self.capabilities = capabilities
    }

    private enum CodingKeys: String, CodingKey {
        case pending, entries, capabilities
    }

    public init(from decoder: Decoder) throws {
        if let bare = try? [EnrollPendingResult](from: decoder) {
            entries = bare
            capabilities = nil
            return
        }
        let container = try decoder.container(keyedBy: CodingKeys.self)
        capabilities = try container.decodeIfPresent(Capabilities.self, forKey: .capabilities)
        if let pending = try container.decodeIfPresent([EnrollPendingResult].self, forKey: .pending) {
            entries = pending
        } else if let listed = try container.decodeIfPresent([EnrollPendingResult].self, forKey: .entries) {
            entries = listed
        } else if let single = try? EnrollPendingResult(from: decoder),
                  single.status == "pending" {
            entries = [single]
        } else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "Enroll pending reply has no recognised list wrapper"))
        }
    }
}

/// Success reply from `POST /enroll/presence-challenge`: the
/// 32-byte challenge nonce (hex) the parent passes to the joining
/// device over Bluetooth, plus its 2-minute expiry.
public struct EnrollPresenceChallengeResult: Codable, Equatable {
    public var nonce: String // hex, 32 bytes
    public var expires_at: UInt64

    public init(nonce: String, expires_at: UInt64) {
        self.nonce = nonce
        self.expires_at = expires_at
    }
}

/// First-run state from `GET /setup/status`: `fresh` is true while
/// no household exists on the node yet.
public struct SetupStatus: Codable, Equatable {
    public var fresh: Bool
    public var member_count: Int
    /// The box asks its founder for the code it shows; nil from an
    /// older one, which asks for nothing.
    public var needs_setup_code: Bool?

    public init(fresh: Bool, member_count: Int, needs_setup_code: Bool? = nil) {
        self.fresh = fresh
        self.member_count = member_count
        self.needs_setup_code = needs_setup_code
    }
}

/// Success reply from `POST /setup/founder`.
public struct FounderSetupResult: Codable, Equatable {
    public var member_pubkey: String
    public var device_pubkey: String
    public var tls_cert_sha256: String?
}

public struct NodeGroup: Codable, Equatable {
    public var group_id: String // hex, 16 bytes
    public var name: String
    public var creator: String // hex member pubkey
    public var created_at: UInt64
    public var members: [String] // hex member pubkeys
    /// True for the dataset's bulletin: the one group the box
    /// itself owns (the family's Living Room chat, the
    /// neighborhood's Bulletin Board). Its members follow the
    /// family or the neighborhood roster; the box is their only
    /// writer. Absent from boxes that predate it.
    public var bulletin: Bool?

    public init(
        group_id: String, name: String, creator: String, created_at: UInt64,
        members: [String], bulletin: Bool? = nil
    ) {
        self.group_id = group_id
        self.name = name
        self.creator = creator
        self.created_at = created_at
        self.members = members
        self.bulletin = bulletin
    }

    public var isBulletin: Bool { bulletin == true }
}

public struct ShareRecipientDevice: Codable, Equatable {
    public var member_pubkey: String
    public var device_pubkey: String
    /// Shows the phone is that member's; nil from an older box.
    public var voucher: PhoneVoucher?

    public init(member_pubkey: String, device_pubkey: String, voucher: PhoneVoucher? = nil) {
        self.member_pubkey = member_pubkey
        self.device_pubkey = device_pubkey
        self.voucher = voucher
    }
}

public struct ShareRecipientSet: Codable, Equatable {
    public var group_id: String
    /// Trusted devices that receive a session share.
    public var devices: [ShareRecipientDevice]
    /// Non-member parents at "recipients and times": metadata only.
    public var metadata_parents: [String]
    /// Non-member parents at "full": their devices are in `devices`.
    public var full_parents: [String]
    /// Hex reader pubkeys of household boxes that receive a share
    /// addressed member=device=reader pubkey (server S5).
    public var box_reader_pubkeys: [String]

    public init(
        group_id: String,
        devices: [ShareRecipientDevice],
        metadata_parents: [String],
        full_parents: [String],
        box_reader_pubkeys: [String] = []
    ) {
        self.group_id = group_id
        self.devices = devices
        self.metadata_parents = metadata_parents
        self.full_parents = full_parents
        self.box_reader_pubkeys = box_reader_pubkeys
    }

    private enum CodingKeys: String, CodingKey {
        case group_id, devices, metadata_parents, full_parents, box_reader_pubkeys
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        group_id = try c.decode(String.self, forKey: .group_id)
        devices = try c.decode([ShareRecipientDevice].self, forKey: .devices)
        metadata_parents = try c.decode([String].self, forKey: .metadata_parents)
        full_parents = try c.decode([String].self, forKey: .full_parents)
        // Older boxes omit `box_reader_pubkeys` entirely. Absence
        // means no box readers -- but a present, wrong-typed value
        // is corruption and must still fail the decode.
        box_reader_pubkeys = try c.decodeIfPresent([String].self, forKey: .box_reader_pubkeys) ?? []
    }
}

public struct FetchedEnvelope: Codable, Equatable {
    public var content_type: UInt32
    public var timestamp: UInt64
    /// Serialized Envelope, hex.
    public var envelope: String
}

public struct NodeEvent: Codable, Equatable {
    public var event_id: String // hex, 16 bytes
    public var title: String
    public var notes: String
    public var location: String
    public var start_unix: Int64
    public var end_unix: Int64
    public var timezone: String
    public var all_day: Bool
    public var rrule: String
    public var recurring: Bool
    public var created_by: String // hex member pubkey
    public var created_at: UInt64
    public var updated_at: UInt64
    public var deleted: Bool
}

public struct NodeDevice: Codable, Equatable {
    public var device_pubkey: String // hex
    public var label: String
    public var status: String // active | revoked
    public var issued_at: UInt64
    public var expires_at: UInt64 // 0 = never
    public var revoked_at: UInt64?
}

public struct HouseholdMember: Codable, Equatable {
    public var member: String // hex member pubkey
    public var username: String?
    public var parents: [String] // hex member pubkeys
    public var devices: [NodeDevice]

    public init(member: String, username: String? = nil, parents: [String] = [], devices: [NodeDevice] = []) {
        self.member = member
        self.username = username
        self.parents = parents
        self.devices = devices
    }

    private enum CodingKeys: String, CodingKey {
        case member, username, parents, devices
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        member = try c.decode(String.self, forKey: .member)
        username = try c.decodeIfPresent(String.self, forKey: .username)
        // Older boxes omit `parents` entirely (the parent-links
        // model is gone; the current box only sends the key as a
        // compat stopgap). Absence means no recorded parents --
        // but a present, wrong-typed value is corruption and
        // must still fail the decode.
        parents = try c.decodeIfPresent([String].self, forKey: .parents) ?? []
        devices = try c.decode([NodeDevice].self, forKey: .devices)
    }
}

public struct RevokeDeviceResult: Codable, Equatable {
    public var status: String // revoked | already_revoked
    public var member_pubkey: String
    public var device_pubkey: String
    /// When this person last made a backup file (unix seconds), which
    /// can still bring them back on another phone; nil with none, or
    /// from a box older than this field.
    public var backup_key_updated_at: UInt64?
}

// MARK: - Signed HTTP client

/// Signed HTTP client over URLSession, mirroring `webui/src/api.ts`
/// + `utils/requestAuth.ts`. Signing is TWREQUEST with the MEMBER
/// key over the node path + the exact query string sent; the base
/// URL's `/api` prefix is never signed. `X-Api-Key` rides on every
/// request when configured. Endpoint shapes match api.ts exactly.
public final class TinyWebClient {
    /// Injectable transport for tests; the default is URLSession.
    public typealias Transport = (URLRequest) async throws -> (Data, URLResponse)

    public let configuration: TinyWebClientConfiguration
    public var identity: TinyWebIdentity?

    private let session: URLSession
    private let callerSession: URLSession
    private let sessionBox: PinnedURLSessionBox?
    private let transportOverride: Transport?
    private let nowProvider: () -> Date
    private let nonceProvider: () -> Data
    /// Finds the box when its address doesn't reach it.
    let routes: BoxRoutes
    /// Whether a read that got no answer may have been cut off by the
    /// phone going to sleep.
    let awake: PhoneAwake
    /// Called each time the box itself answers, whatever it says.
    var onAnswer: (@Sendable () -> Void)?

    /// A fresh 16-byte nonce from the system CSPRNG, sent as the
    /// `X-Nonce` header (lowercase hex) and covered by the
    /// TWREQUEST signature. Generated per signed request, never
    /// reused, so a retry must call `signedHeaders` again.
    public static func generateRequestNonce() -> Data {
        var bytes = [UInt8](repeating: 0, count: 16)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        precondition(status == errSecSuccess, "SecRandomCopyBytes failed with status \(status)")
        return Data(bytes)
    }

    /// Session configuration for box clients: hold a request
    /// through a brief connectivity loss instead of failing it
    /// instantly, and give up on a stalled request after 30 s.
    public static func makeBoxSessionConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.default
        configuration.waitsForConnectivity = true
        configuration.timeoutIntervalForRequest = 30
        return configuration
    }

    /// The plain (unpinned) box session used when the caller does
    /// not inject one.
    public static let defaultBoxSession = URLSession(
        configuration: TinyWebClient.makeBoxSessionConfiguration())

    public convenience init(
        configuration: TinyWebClientConfiguration,
        identity: TinyWebIdentity? = nil,
        session: URLSession = TinyWebClient.defaultBoxSession,
        transport: Transport? = nil,
        now: @escaping () -> Date = Date.init,
        nonceProvider: @escaping () -> Data = TinyWebClient.generateRequestNonce
    ) {
        self.init(
            configuration: configuration, identity: identity, session: session, transport: transport,
            now: now, nonceProvider: nonceProvider, routes: .shared)
    }

    init(
        configuration: TinyWebClientConfiguration,
        identity: TinyWebIdentity? = nil,
        session: URLSession = TinyWebClient.defaultBoxSession,
        transport: Transport?,
        now: @escaping () -> Date = Date.init,
        nonceProvider: @escaping () -> Data = TinyWebClient.generateRequestNonce,
        routes: BoxRoutes,
        awake: PhoneAwake? = nil
    ) {
        self.routes = routes
        // A pretend box's phone never sleeps, whatever the real one does.
        self.awake = awake ?? (transport == nil ? .shared : PhoneAwake())
        self.configuration = configuration
        self.identity = identity
        self.callerSession = session
        self.transportOverride = transport
        self.nowProvider = now
        self.nonceProvider = nonceProvider
        if transport != nil {
            self.session = session
            self.sessionBox = nil
        } else if let pin = TlsPinning.normalizeFingerprint(configuration.tlsCertSha256),
                  let baseURL = configuration.baseURL {
            let box = PinnedURLSessionBox(baseURL: baseURL, expectedFingerprint: pin)
            self.sessionBox = box
            self.session = box.session
        } else {
            self.sessionBox = nil
            self.session = session
        }
    }

    /// Client configured from the app Info.plist (TWNodeBase /
    /// TWApiKey) — the normal app entry point.
    public convenience init(
        identity: TinyWebIdentity? = nil,
        baseURLOverride: String? = nil,
        apiKeyOverride: String? = nil,
        session: URLSession = TinyWebClient.defaultBoxSession
    ) throws {
        let config = try TinyWebClientConfiguration.fromInfoPlist(
            baseURLOverride: baseURLOverride,
            apiKeyOverride: apiKeyOverride
        )
        self.init(configuration: config, identity: identity, session: session)
    }

    /// A copy of this client pointed at a different family box
    /// (`nil` = unconfigured, refuses before transport), keeping
    /// the API key, transport and clock. Used to route a scanned
    /// code's node URL into this enrollment.
    public func withBaseURL(_ baseURL: URL?) -> TinyWebClient {
        withConfiguration(TinyWebClientConfiguration(
            baseURL: baseURL, apiKey: configuration.apiKey,
            tlsCertSha256: configuration.tlsCertSha256))
    }

    /// A copy with an updated configuration (rebuilds a pinned
    /// URLSession when a box fingerprint is present).
    public func withConfiguration(_ configuration: TinyWebClientConfiguration) -> TinyWebClient {
        TinyWebClient(
            configuration: configuration,
            identity: identity,
            session: callerSession,
            transport: transportOverride,
            now: nowProvider,
            nonceProvider: nonceProvider,
            routes: routes,
            awake: awake
        )
    }

    /// A copy of this client carrying `identity` for signed
    /// calls, sharing this client's transport and clock (so a
    /// stubbed transport in tests still applies).
    public func withIdentity(_ identity: TinyWebIdentity?) -> TinyWebClient {
        TinyWebClient(
            configuration: configuration,
            identity: identity,
            session: callerSession,
            transport: transportOverride,
            now: nowProvider,
            nonceProvider: nonceProvider,
            routes: routes,
            awake: awake
        )
    }

    /// True when calls go through an injected transport (tests):
    /// no real TLS handshake happens, so a presented-cert probe
    /// cannot capture anything from this client.
    var usesInjectedTransport: Bool { transportOverride != nil }

    /// The configured base URL with trailing slashes removed;
    /// `nil` when unconfigured (no box named).
    public var baseURLString: String? {
        guard let value = configuration.baseURL?.absoluteString else { return nil }
        var trimmed = value
        while trimmed.hasSuffix("/") { trimmed.removeLast() }
        return trimmed
    }

    /// This client's configuration with the place its box is at now, for
    /// what fetches from the box by itself (a video, the Block Builder page).
    var configurationNow: TinyWebClientConfiguration {
        guard let base = baseURLString else { return configuration }
        let place = routes.place(base, pin: configuration.tlsCertSha256)
        return TinyWebClientConfiguration(
            baseURL: URL(string: place.base), apiKey: configuration.apiKey, tlsCertSha256: place.pin)
    }

    // MARK: Request plumbing

    /// The box's dataset that the base address names, as the phone's
    /// proof signs it: whatever else the address holds (a host, the
    /// `/api` some have) is how the box is reached, not which dataset.
    var dataset: String {
        configuration.baseURL.flatMap(FamilyRecord.hostedDatasetName(forNodeURL:))
            .map { "/d/\($0)" } ?? ""
    }

    /// TWREQUEST headers for one request (member key), and this
    /// phone's own signature over the same request, so the box can
    /// tell it from the person's other phones. Exposed for
    /// tests and diagnostics; the signature itself is never logged.
    /// Every call generates a fresh 16-byte nonce (see
    /// `generateRequestNonce`), sends it as `X-Nonce` (lowercase
    /// hex) and covers its raw bytes in the digest, so any retry —
    /// a new call here or via `makeRequest` — re-signs with a new
    /// nonce and therefore a new signature.
    public func signedHeaders(
        method: String,
        nodePath: String,
        query: String,
        body: Data = Data()
    ) throws -> [String: String] {
        guard let identity else { throw TinyWebClientError.missingIdentity }
        let timestamp = String(UInt64(nowProvider().timeIntervalSince1970))
        let nonce = nonceProvider()
        let digest = Digests.requestDigest(
            method: method,
            path: nodePath,
            query: query,
            timestamp: timestamp,
            memberPubkey: identity.member.publicKey,
            body: body,
            nonce: nonce
        )
        let signature = try SodiumKit.signDetached(message: digest, secretKey: identity.member.secretKey)
        let phoneSignature = try SodiumKit.signDetached(
            message: Digests.phoneProofDigest(
                requestDigest: digest, devicePubkey: identity.device.publicKey, dataset: dataset),
            secretKey: identity.device.secretKey)
        return [
            "X-User-Pubkey": identity.member.publicKey.twHex,
            "X-Signature": signature.twHex,
            "X-Timestamp": timestamp,
            "X-Nonce": nonce.twHex,
            "X-Device-Pubkey": identity.device.publicKey.twHex,
            "X-Device-Signature": phoneSignature.twHex,
        ]
    }

    private func makeRequest(
        method: String,
        nodePath: String,
        query: String = "",
        body: Data? = nil,
        contentType: String? = nil,
        accept: String? = nil,
        signed: Bool
    ) throws -> URLRequest {
        // The refusal gate: no box named, no request built.
        guard let base = baseURLString else {
            throw TinyWebClientError.missingBaseURL
        }
        let urlString = base + nodePath + (query.isEmpty ? "" : "?\(query)")
        guard let url = URL(string: urlString) else {
            throw TinyWebClientError.invalidBaseURL(urlString)
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.httpBody = body
        if let contentType { request.setValue(contentType, forHTTPHeaderField: "Content-Type") }
        if let accept { request.setValue(accept, forHTTPHeaderField: "Accept") }
        if !configuration.apiKey.isEmpty {
            request.setValue(configuration.apiKey, forHTTPHeaderField: "X-Api-Key")
        }
        if signed {
            let signBody = body ?? Data()
            for (field, value) in try signedHeaders(
                method: method, nodePath: nodePath, query: query, body: signBody
            ) {
                request.setValue(value, forHTTPHeaderField: field)
            }
        }
        return request
    }

    private func send(
        _ request: URLRequest, to place: BoxPlace, waits: Bool
    ) async throws -> (Data, URLResponse) {
        if let transportOverride { return try await transportOverride(request) }
        guard let pin = TlsPinning.normalizeFingerprint(place.pin) else {
            return try await session.data(for: request)
        }
        guard let base = URL(string: place.base) else { throw TinyWebClientError.invalidBaseURL(place.base) }
        return try await PinnedNWTransport.perform(
            request, expectedFingerprint: pin, baseURL: base, onlyPin: place.onlyPin, waits: waits)
    }

    /// `request`, made for `base`, as it goes to the box at `place`: the
    /// same path there, signed afresh for another place or for being asked
    /// `again`, since a box takes a signature once and only while it is new.
    private func addressed(
        _ request: URLRequest, from base: String, to place: BoxPlace, again: Bool
    ) throws -> URLRequest {
        guard again || place.base != base else { return request }
        let rest = String((request.url?.absoluteString ?? "").dropFirst(base.count))
        guard let url = URL(string: place.base + rest) else {
            throw TinyWebClientError.invalidBaseURL(place.base)
        }
        var request = request
        request.url = url
        if request.value(forHTTPHeaderField: "X-Signature") != nil {
            let parts = rest.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
            for (field, value) in try signedHeaders(
                method: request.httpMethod ?? "GET", nodePath: String(parts[0]),
                query: parts.count > 1 ? String(parts[1]) : "", body: request.httpBody ?? Data()
            ) { request.setValue(value, forHTTPHeaderField: field) }
        }
        return request
    }

    private func perform(_ request: URLRequest) async throws -> (Data, Int) {
        let data: Data
        let http: HTTPURLResponse
        do {
            // Unreachable with a nil base (`makeRequest` refused first);
            // guarded so nothing here ever invents one.
            guard let base = baseURLString else { throw TinyWebClientError.missingBaseURL }
            func carry(again: Bool) async throws -> BoxRoutes.Reply {
                // Not finding the box while the phone slept says nothing.
                if again { routes.forgetLoss(of: base) }
                return try await routes.carry(
                    base: base, pin: configuration.tlsCertSha256, rereads: request.httpMethod == "GET"
                ) { place, waits in
                    let (data, response) = try await send(
                        try addressed(request, from: base, to: place, again: again), to: place, waits: waits)
                    guard let http = response as? HTTPURLResponse else {
                        throw TinyWebClientError.transport("Non-HTTP response from node")
                    }
                    return (data, http)
                }
            }
            // Only a read may be asked twice. What isn't one fails at once:
            // the box may have it already.
            (data, http) = try await request.httpMethod == "GET"
                ? awake.reading(isLost: isLostConnection, carry) : carry(again: false)
        } catch let error as TinyWebClientError {
            throw error
        } catch {
            throw transportError(from: error)
        }
        if (200..<300).contains(http.statusCode) {
            onAnswer?()
            return (data, http.statusCode)
        }
        // Surface the node's `error` field; never swallow failures.
        if let object = try? JSONSerialization.jsonObject(with: data),
           let dictionary = object as? [String: Any],
           let message = dictionary["error"] as? String {
            onAnswer?()
            throw TinyWebClientError.node(status: http.statusCode, message: message)
        }
        let refusal = TinyWebClientError.http(
            status: http.statusCode,
            body: String(decoding: data, as: UTF8.self)
        )
        if !refusal.boxIsAway { onAnswer?() }
        throw refusal
    }

    /// No answer, or only a piece of one. Never a certificate that was
    /// refused: `transportError` tells.
    private func isLostConnection(_ error: Error) -> Bool {
        let said = error as? TinyWebClientError ?? transportError(from: error)
        if TransportRetry.isRetryable(said) { return true }
        return (error as? URLError)?.code == .badServerResponse && said.message != TlsPinning.mismatchPlainMessage
    }

    private func performJSON<T: Decodable>(
        _ request: URLRequest,
        as type: T.Type = T.self
    ) async throws -> T {
        let (data, _) = try await perform(request)
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw TinyWebClientError.decoding("Expected \(T.self): \(error.localizedDescription)")
        }
    }

    /// For endpoints whose success body the page treats as
    /// `json ?? text`: returns the raw body text.
    private func performText(_ request: URLRequest) async throws -> String {
        let (data, _) = try await perform(request)
        return String(decoding: data, as: UTF8.self)
    }

    private func jsonBody(_ object: [String: Any]) throws -> Data {
        do {
            return try JSONSerialization.data(withJSONObject: object)
        } catch {
            throw TinyWebClientError.decoding("Could not encode JSON body: \(error.localizedDescription)")
        }
    }

    private func protobufBody(_ data: Data) -> Data { data }

    private func transportError(from error: Error) -> TinyWebClientError {
        // Trust wording only on proven certificate failure: a pin
        // rejection recorded for this base URL within 60s, or a
        // cert-specific URLError. Plain cancellations/stalls keep
        // the generic message even when a pin is configured.
        if configuration.tlsCertSha256 != nil, let baseURL = configuration.baseURL {
            let hasRecentRejection = TlsPinRejectionLog.shared.recentRejection(
                for: baseURL, within: 60) != nil
            if hasRecentRejection || TlsPinning.isCertSpecificError(error) {
                return .transport(TlsPinning.mismatchPlainMessage)
            }
        }
        // Preserve the code of a retryable URLError so the launch
        // refresh can classify it; every other failure keeps the
        // plain wrapped form and is therefore never retried.
        if let urlError = error as? URLError,
           TransportRetry.retryableCodes.contains(urlError.code) {
            return .transportURLError(error.localizedDescription, urlError.code)
        }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain {
            let code = URLError.Code(rawValue: ns.code)
            if TransportRetry.retryableCodes.contains(code) {
                return .transportURLError(error.localizedDescription, code)
            }
        }
        return .transport(error.localizedDescription)
    }

    /// Test-facing wrapper for the transport-error mapping.
    func mappedTransportError(from error: Error) -> TinyWebClientError {
        transportError(from: error)
    }

    /// Test-facing view of the live session's configuration.
    var activeSessionConfiguration: URLSessionConfiguration { session.configuration }
}

// MARK: - Endpoints (every entry in the spec HTTP list)

public extension TinyWebClient {
    // Health + auth

    /// GET /health (unsigned). Returns the raw body text.
    func health() async throws -> String {
        try await performText(makeRequest(method: "GET", nodePath: "/health", signed: false))
    }

    /// GET /node/info (unsigned). Box identity, including the TLS
    /// leaf-certificate fingerprint used for pinning.
    func nodeInfo() async throws -> NodeInfo {
        try await performJSON(makeRequest(
            method: "GET", nodePath: "/node/info", signed: false
        ))
    }

    /// POST /auth/login (signed, JSON {}) — sanity call verifying
    /// the signed request against the node's user registry.
    @discardableResult
    func login() async throws -> String {
        try await performText(makeRequest(
            method: "POST", nodePath: "/auth/login",
            body: jsonBody([:]), contentType: "application/json", signed: true
        ))
    }

    // Where the box is

    /// What this phone knows of where the box is.
    internal var boxPlaces: BoxPlaces? { baseURLString.flatMap { routes.places(of: $0) } }

    /// The address doesn't reach the box now; its local name does.
    internal var isOnHomeNetwork: Bool { baseURLString.map { routes.isLocal($0) } ?? false }

    /// GET /box/address, asked at this client's own address and believed
    /// only with the box's signature. Nil from a box too old to say.
    internal func fetchBoxPlaces() async throws -> BoxPlaces? {
        do {
            let (data, _) = try await perform(makeRequest(
                method: "GET", nodePath: BoxPlaces.path, signed: false))
            return BoxPlaces.verified(data)
        } catch let error as TinyWebClientError where error.status == 404 {
            return nil
        }
    }

    /// POST /box/address (founder only): moves the family to `typed`. The
    /// box must already answer there, so that a slip of the finger sends
    /// nobody to a place without it. This phone moves at once, the others
    /// when they next hear from the box.
    @discardableResult
    internal func changeBoxAddress(to typed: String) async throws -> BoxPlaces {
        guard let base = baseURLString else { throw TinyWebClientError.missingBaseURL }
        var address = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        while address.hasSuffix("/") { address.removeLast() }
        if !address.contains("://") { address = "https://" + address }
        guard BoxBase.isUsable(address), !BoxBase.isLocalName(address) else { throw BoxAddressError.notAnAddress }
        var known = boxPlaces
        if known == nil { known = try await fetchBoxPlaces() }
        guard let box = known else { throw BoxAddressError.oldBox }
        guard await routes.proof(at: BoxPlace(base: address, pin: box.tlsCertSha256))?.boxKeyHex == box.boxKeyHex else {
            throw BoxAddressError.notThere
        }
        let (data, _) = try await perform(makeRequest(
            method: "POST", nodePath: BoxPlaces.path,
            body: jsonBody(["address": address]), contentType: "application/json", signed: true))
        guard let said = BoxPlaces.verified(data) else {
            throw TinyWebClientError.decoding("The box's address did not carry its signature")
        }
        await routes.heard(base, said)
        return said
    }

    // Enrollment (unsigned; the pairing code is the capability)

    /// POST /enroll/begin (unsigned). Always lands `pending`:
    /// a parent nearby must approve it with a Bluetooth
    /// presence proof before it can be used.
    func enrollBegin(
        memberPubkeyHex: String,
        devicePubkeyHex: String,
        displayName: String,
        deviceCertHex: String,
        inviteId: String? = nil,
        role: FamilyRole? = nil,
        fledglingSponsorMemberPubkey: String? = nil
    ) async throws -> EnrollBeginResult {
        var fields: [String: Any] = [
            "member_pubkey": memberPubkeyHex,
            "device_pubkey": devicePubkeyHex,
            "display_name": displayName,
            "device_cert": deviceCertHex,
        ]
        if let inviteId, !inviteId.isEmpty {
            fields["invite_id"] = inviteId
        }
        // The box's begin handler reads only the fledgling
        // marker (`parse_fledgling_marker`): `is_fledgling` plus
        // the sponsor. A `role` string is an approve-time field.
        if role == .fledgling {
            guard let fledglingSponsorMemberPubkey, !fledglingSponsorMemberPubkey.isEmpty else {
                throw TinyWebClientError.decoding("A fledgling needs a sponsor: pick a sponsor first.")
            }
            fields["is_fledgling"] = true
            fields["fledgling_sponsor_member_pubkey"] = fledglingSponsorMemberPubkey
        } else if role != nil {
            fields["is_fledgling"] = false
        }
        let body = try jsonBody(fields)
        return try await performJSON(makeRequest(
            method: "POST", nodePath: "/enroll/begin",
            body: body, contentType: "application/json", signed: false
        ))
    }

    // First-run setup (unsigned; only available while the node is fresh)

    /// GET /setup/status (unsigned).
    func setupStatus() async throws -> SetupStatus {
        try await performJSON(makeRequest(
            method: "GET", nodePath: "/setup/status", signed: false
        ))
    }

    /// POST /setup/founder (unsigned). Creates the household with
    /// this device as founder/parent. A household that is already
    /// set up answers 409, surfaced as `TinyWebClientError.node`.
    /// `recoveryPubkeyHex` is optional: when nil the
    /// `recovery_pubkey` field is omitted from the body entirely
    /// (not sent as null or an empty string, which the box rejects
    /// as malformed); when a caller passes a value it is sent
    /// exactly as before. `familyId` is the family's id, made and
    /// signed by the new founder's member key, so the family is
    /// founded with it; nil leaves the three fields out. `setupCode`
    /// is what the person read off a box that asks for one.
    func setupFounder(
        displayName: String,
        deviceLabel: String,
        memberPubkeyHex: String,
        devicePubkeyHex: String,
        deviceCertHex: String,
        recoveryPubkeyHex: String? = nil,
        familyId: (idHex: String, createdAt: UInt64, signature: String)? = nil,
        setupCode: String? = nil
    ) async throws -> FounderSetupResult {
        var fields: [String: Any] = [
            "display_name": displayName,
            "device_label": deviceLabel,
            "member_pubkey": memberPubkeyHex,
            "device_pubkey": devicePubkeyHex,
            "device_cert": deviceCertHex,
        ]
        if let recoveryPubkeyHex {
            fields["recovery_pubkey"] = recoveryPubkeyHex
        }
        if let setupCode {
            fields["setup_code"] = setupCode
        }
        if let familyId {
            fields["family_id"] = familyId.idHex
            fields["family_id_created_at"] = familyId.createdAt
            fields["family_id_signature"] = familyId.signature
        }
        let body = try jsonBody(fields)
        return try await performJSON(makeRequest(
            method: "POST", nodePath: "/setup/founder",
            body: body, contentType: "application/json", signed: false
        ))
    }

    /// POST /enroll/presence-challenge (signed; parents only).
    /// Mints the single live Bluetooth presence challenge for a
    /// pending enrollment named by its pairing code. A new mint
    /// replaces any earlier challenge for that enrollment.
    func enrollPresenceChallenge(code: String) async throws -> EnrollPresenceChallengeResult {
        try await performJSON(makeRequest(
            method: "POST", nodePath: "/enroll/presence-challenge",
            body: jsonBody(["code": code]),
            contentType: "application/json", signed: true
        ))
    }

    /// POST /enroll/presence-challenge (signed; parents only),
    /// naming the pending by its pairing-code hash (64 lowercase
    /// hex) — the only identification a list entry carries. The
    /// node accepts either `code` or `code_hash`.
    func enrollPresenceChallenge(codeHash: String) async throws -> EnrollPresenceChallengeResult {
        try await performJSON(makeRequest(
            method: "POST", nodePath: "/enroll/presence-challenge",
            body: jsonBody(["code_hash": codeHash]),
            contentType: "application/json", signed: true
        ))
    }

    /// POST /enroll/approve (unsigned; authorization is the
    /// approval signature in the body). Parent path: the
    /// approver device key signed the enrollment approval digest.
    /// The Bluetooth presence proof (`presenceNonceHex` + the
    /// joiner's `presenceSignatureHex`) is required: the node
    /// verifies the two phones were together before approving.
    /// There is no approval without it.
    func enrollApprove(
        code: String,
        timestamp: UInt64,
        signatureHex: String,
        approverMemberPubkeyHex: String,
        approverDevicePubkeyHex: String,
        presenceNonceHex: String,
        presenceSignatureHex: String,
        role: FamilyRole? = nil,
        fledglingSponsorMemberPubkey: String? = nil
    ) async throws -> EnrollApproveResult {
        try await enrollApprove(
            identification: ["code": code],
            timestamp: timestamp,
            signatureHex: signatureHex,
            approverMemberPubkeyHex: approverMemberPubkeyHex,
            approverDevicePubkeyHex: approverDevicePubkeyHex,
            presenceNonceHex: presenceNonceHex,
            presenceSignatureHex: presenceSignatureHex,
            role: role,
            fledglingSponsorMemberPubkey: fledglingSponsorMemberPubkey
        )
    }

    /// POST /enroll/approve naming the pending by its
    /// pairing-code hash (64 lowercase hex) instead of a raw
    /// code. The node accepts either `code` or `code_hash`.
    func enrollApprove(
        codeHash: String,
        timestamp: UInt64,
        signatureHex: String,
        approverMemberPubkeyHex: String,
        approverDevicePubkeyHex: String,
        presenceNonceHex: String,
        presenceSignatureHex: String,
        role: FamilyRole? = nil,
        fledglingSponsorMemberPubkey: String? = nil
    ) async throws -> EnrollApproveResult {
        try await enrollApprove(
            identification: ["code_hash": codeHash],
            timestamp: timestamp,
            signatureHex: signatureHex,
            approverMemberPubkeyHex: approverMemberPubkeyHex,
            approverDevicePubkeyHex: approverDevicePubkeyHex,
            presenceNonceHex: presenceNonceHex,
            presenceSignatureHex: presenceSignatureHex,
            role: role,
            fledglingSponsorMemberPubkey: fledglingSponsorMemberPubkey
        )
    }

    private func enrollApprove(
        identification: [String: String],
        timestamp: UInt64,
        signatureHex: String,
        approverMemberPubkeyHex: String,
        approverDevicePubkeyHex: String,
        presenceNonceHex: String,
        presenceSignatureHex: String,
        role: FamilyRole? = nil,
        fledglingSponsorMemberPubkey: String? = nil
    ) async throws -> EnrollApproveResult {
        var fields: [String: Any] = [
            "timestamp": NSNumber(value: timestamp),
            "signature": signatureHex,
            "approver_member_pubkey": approverMemberPubkeyHex,
            "approver_device_pubkey": approverDevicePubkeyHex,
            "presence_nonce": presenceNonceHex,
            "presence_signature": presenceSignatureHex,
            "approval_version": NSNumber(value: 2),
        ]
        for (key, value) in identification { fields[key] = value }
        if let role {
            fields["role"] = role.rawValue
        }
        if role == .fledgling {
            guard let fledglingSponsorMemberPubkey, !fledglingSponsorMemberPubkey.isEmpty else {
                throw TinyWebClientError.decoding("A fledgling needs a sponsor: pick a sponsor first.")
            }
            fields["fledgling_sponsor_member_pubkey"] = fledglingSponsorMemberPubkey
        }
        return try await performJSON(makeRequest(
            method: "POST", nodePath: "/enroll/approve",
            body: jsonBody(fields),
            contentType: "application/json", signed: false
        ))
    }

    /// GET /enroll/pending?code= (signed; enrolled members only).
    /// Looks up who is asking to join so a parent can check them
    /// before approving. Joiner details come back only for a
    /// still-pending code.
    func enrollPending(code: String) async throws -> EnrollPendingResult {
        let encoded = code.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? code
        return try await performJSON(makeRequest(
            method: "GET", nodePath: "/enroll/pending", query: "code=\(encoded)", signed: true
        ))
    }

    /// GET /enroll/pending (signed; enrolled members only).
    /// Lists every still-pending enrollment; entries carry
    /// `invite_id` when the joiner began with an invite.
    func enrollPendingList() async throws -> EnrollPendingListResult {
        try await performJSON(makeRequest(
            method: "GET", nodePath: "/enroll/pending", signed: true
        ))
    }

    /// GET /enroll/pending?invite_id= (signed; enrolled members
    /// only). The pending entries for one parent invite.
    func enrollPending(inviteId: String) async throws -> EnrollPendingListResult {
        let encoded = inviteId.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? inviteId
        return try await performJSON(makeRequest(
            method: "GET", nodePath: "/enroll/pending", query: "invite_id=\(encoded)", signed: true
        ))
    }

    // Backup keys (brief BK2)

    /// POST /members/backup-key (signed TWREQUEST). Registers (or
    /// replaces) the member's backup pubkey; the body's signature
    /// is the member key over the TWBACKUPREG digest.
    @discardableResult
    func registerBackupKey(_ registration: BackupKeyRegistration) async throws -> BackupKeyStatus {
        let body = try jsonBody([
            "backup_pubkey": registration.backup_pubkey,
            "timestamp": NSNumber(value: registration.timestamp),
            "signature": registration.signature,
        ])
        let (data, _) = try await perform(makeRequest(
            method: "POST", nodePath: "/members/backup-key",
            body: body, contentType: "application/json", signed: true
        ))
        return (try? JSONDecoder().decode(BackupKeyStatus.self, from: data)) ?? BackupKeyStatus()
    }

    /// GET /members/backup-key?member= (signed). The registered
    /// backup pubkey + updated_at, or an empty state when none.
    func getBackupKey(memberHex: String) async throws -> BackupKeyStatus {
        try await performJSON(makeRequest(
            method: "GET", nodePath: "/members/backup-key",
            query: "member=\(memberHex)", signed: true
        ))
    }

    /// DELETE /members/backup-key (signed). Removes a registered
    /// backup key: one's own, or, for the founder, `memberHex`'s.
    func deleteBackupKey(memberHex: String? = nil) async throws {
        _ = try await perform(makeRequest(
            method: "DELETE", nodePath: "/members/backup-key",
            query: memberHex.map { "member=\($0)" } ?? "", signed: true
        ))
    }

    /// POST /enroll/backup-approve (unsigned; authorization is the
    /// BACKUP key's signature in the body). Blesses a new phone's
    /// device key so the box trusts it as the member's device.
    func backupApprove(_ blessing: BackupBlessing) async throws -> BackupApproveResult {
        let body = try jsonBody([
            "member_pubkey": blessing.member_pubkey,
            "device_pubkey": blessing.device_pubkey,
            "device_label": blessing.device_label,
            "timestamp": NSNumber(value: blessing.timestamp),
            "signature": blessing.signature,
        ])
        let (data, _) = try await perform(makeRequest(
            method: "POST", nodePath: "/enroll/backup-approve",
            body: body, contentType: "application/json", signed: false
        ))
        return (try? JSONDecoder().decode(BackupApproveResult.self, from: data))
            ?? BackupApproveResult()
    }

    /// POST /web/signin/approve (signed TWREQUEST). Gives the box a
    /// web pass this member signed for one computer's key.
    func approveWebSignin(_ body: [String: Any]) async throws {
        _ = try await perform(makeRequest(
            method: "POST", nodePath: "/web/signin/approve",
            body: try jsonBody(body), contentType: "application/json", signed: true
        ))
    }

    /// GET /web/passes (signed). The computers this member signed
    /// in and has not signed out.
    func webPasses() async throws -> [WebPassRow] {
        let list: WebPassList = try await performJSON(makeRequest(
            method: "GET", nodePath: "/web/passes", signed: true
        ))
        return list.passes
    }

    /// POST /web/passes/revoke (signed). Signs one computer out.
    func revokeWebPass(browserPubkeyHex: String) async throws {
        _ = try await perform(makeRequest(
            method: "POST", nodePath: "/web/passes/revoke",
            body: try jsonBody(["browser_pubkey": browserPubkeyHex]),
            contentType: "application/json", signed: true
        ))
    }

    /// GET /enroll/status?code= (unsigned).
    func enrollStatus(code: String) async throws -> EnrollStatusResult {
        let encoded = code.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? code
        return try await performJSON(makeRequest(
            method: "GET", nodePath: "/enroll/status", query: "code=\(encoded)", signed: false
        ))
    }

    // Users

    /// GET /users (signed). Rows that cannot decode (e.g. no
    /// pubkey) are skipped, never failing the whole list.
    func getUsers() async throws -> [NodeUser] {
        struct LossyUser: Decodable {
            var value: NodeUser?
            init(from decoder: Decoder) throws { value = try? NodeUser(from: decoder) }
        }
        struct Reply: Decodable {
            var users: [NodeUser]
            private enum CodingKeys: String, CodingKey { case users }
            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                users = try c.decode([LossyUser].self, forKey: .users).compactMap(\.value)
            }
        }
        let reply: Reply = try await performJSON(makeRequest(method: "GET", nodePath: "/users", signed: true))
        return reply.users
    }

    // Messages (protobuf)

    /// POST /messages/submit (signed, protobuf Message body).
    @discardableResult
    func submitMessage(_ messageBytes: Data) async throws -> String {
        try await performText(makeRequest(
            method: "POST", nodePath: "/messages/submit",
            body: protobufBody(messageBytes), contentType: "application/x-protobuf", signed: true
        ))
    }

    /// GET /messages/recent?user=&limit= (signed, MessageList protobuf).
    /// With `eachChat`, also the newest message of every chat that has
    /// none among them.
    func getRecentMessages(
        userPubkeyHex: String, limit: Int = 50, eachChat: Bool = false
    ) async throws -> [Message] {
        let (data, _) = try await perform(makeRequest(
            method: "GET", nodePath: "/messages/recent",
            query: "user=\(userPubkeyHex)&limit=\(limit)\(eachChat ? "&each_chat=1" : "")",
            accept: "application/x-protobuf", signed: true
        ))
        return try decodeMessageList(data).messages
    }

    /// GET /messages/conversation?user=&with=[&before=] (signed,
    /// protobuf): the newest messages between two people, newest first,
    /// and who else reads them. With `before`, the page before the one
    /// that gave it as `older`.
    func readChat(
        userPubkeyHex: String, withPubkeyHex: String, before: String = ""
    ) async throws -> MessageList {
        let (data, _) = try await perform(makeRequest(
            method: "GET", nodePath: "/messages/conversation",
            query: "user=\(userPubkeyHex)&with=\(withPubkeyHex)\(before.isEmpty ? "" : "&before=\(before)")",
            accept: "application/x-protobuf", signed: true
        ))
        return try decodeMessageList(data)
    }

    /// GET /messages/group?user=&group=[&before=] (signed, protobuf): the
    /// same for a group. An older box answers 404.
    func readGroup(
        userPubkeyHex: String, groupIdHex: String, before: String = ""
    ) async throws -> MessageList {
        let (data, _) = try await perform(makeRequest(
            method: "GET", nodePath: "/messages/group",
            query: "user=\(userPubkeyHex)&group=\(groupIdHex)\(before.isEmpty ? "" : "&before=\(before)")",
            accept: "application/x-protobuf", signed: true
        ))
        return try decodeMessageList(data)
    }

    /// Only the messages of `readChat`.
    func getConversation(userPubkeyHex: String, withPubkeyHex: String) async throws -> [Message] {
        try await readChat(userPubkeyHex: userPubkeyHex, withPubkeyHex: withPubkeyHex).messages
    }

    /// GET /messages/conversations?user= (signed, protobuf).
    func getConversations(userPubkeyHex: String) async throws -> [ConversationSummary] {
        let (data, _) = try await perform(makeRequest(
            method: "GET", nodePath: "/messages/conversations",
            query: "user=\(userPubkeyHex)",
            accept: "application/x-protobuf", signed: true
        ))
        return try ConversationList(decoding: data).conversations
    }

    private func decodeMessageList(_ data: Data) throws -> MessageList {
        do {
            return try MessageList(decoding: data)
        } catch {
            throw TinyWebClientError.decoding("MessageList protobuf: \(error.localizedDescription)")
        }
    }

    // Groups

    /// GET /groups (signed).
    func getGroups() async throws -> [NodeGroup] {
        struct Reply: Decodable { var groups: [NodeGroup] }
        let reply: Reply = try await performJSON(makeRequest(method: "GET", nodePath: "/groups", signed: true))
        return reply.groups
    }

    /// POST /groups (signed, JSON {name, members}).
    func createGroup(name: String, members: [String]) async throws -> NodeGroup {
        try await performJSON(makeRequest(
            method: "POST", nodePath: "/groups",
            body: jsonBody(["name": name, "members": members]),
            contentType: "application/json", signed: true
        ))
    }

    /// POST /groups/:id/members (signed, JSON {member_pubkey}).
    func addGroupMember(groupId: String, memberPubkey: String) async throws -> NodeGroup {
        try await performJSON(makeRequest(
            method: "POST", nodePath: "/groups/\(groupId)/members",
            body: jsonBody(["member_pubkey": memberPubkey]),
            contentType: "application/json", signed: true
        ))
    }

    /// DELETE /groups/:id/members/:pubkey (signed).
    @discardableResult
    func removeGroupMember(groupId: String, memberPubkey: String) async throws -> NodeGroup {
        try await performJSON(makeRequest(
            method: "DELETE", nodePath: "/groups/\(groupId)/members/\(memberPubkey)", signed: true
        ))
    }

    /// GET /groups/:id/share-recipients?sender_device= (signed).
    func getGroupShareRecipients(groupId: String, senderDeviceHex: String) async throws -> ShareRecipientSet {
        try await performJSON(makeRequest(
            method: "GET", nodePath: "/groups/\(groupId)/share-recipients",
            query: "sender_device=\(senderDeviceHex)", signed: true
        ))
    }

    // Content (shares + metadata ride Envelopes)

    /// POST /content/submit (signed, protobuf Envelope body).
    @discardableResult
    func submitContent(_ envelopeBytes: Data) async throws -> String {
        try await performText(makeRequest(
            method: "POST", nodePath: "/content/submit",
            body: protobufBody(envelopeBytes), contentType: "application/x-protobuf", signed: true
        ))
    }

    // House intercom (content type 179)

    /// GET /announcements (signed). Newest first, capped by the node.
    func getAnnouncements() async throws -> Listed<NodeAnnouncement> {
        struct Reply: Decodable, CarriesCapabilities {
            var announcements: [NodeAnnouncement]
            var count: Int?
            var capabilities: Capabilities?
        }
        let reply: Reply = try await performJSON(makeRequest(
            method: "GET", nodePath: "/announcements", signed: true
        ))
        return Listed(rows: reply.announcements, can: reply.can)
    }

    /// GET /content/recent?for=&content_type=&limit=[&sessions=]
    /// (signed). `sessions` asks for the keys of just those group
    /// sessions; an older box takes no notice of it.
    func getContentRecent(
        forHex: String,
        contentType: UInt32 = TinyWebContentType.groupKeyShare,
        limit: Int = 100,
        sessions: [String] = []
    ) async throws -> [FetchedEnvelope] {
        struct Reply: Decodable { var envelopes: [FetchedEnvelope] }
        let named = sessions.isEmpty ? "" : "&sessions=\(sessions.joined(separator: ","))"
        let reply: Reply = try await performJSON(makeRequest(
            method: "GET", nodePath: "/content/recent",
            query: "for=\(forHex)&content_type=\(contentType)&limit=\(limit)\(named)", signed: true
        ))
        return reply.envelopes
    }

    /// GET /groups/keys?sessions= (signed): the group keys this person's
    /// phones saved, as envelopes in hex. An older box answers 404.
    func getSavedGroupKeys(sessions: [String]) async throws -> [String] {
        struct Saved: Decodable { var envelope: String }
        struct Reply: Decodable { var keys: [Saved] }
        let reply: Reply = try await performJSON(makeRequest(
            method: "GET", nodePath: "/groups/keys",
            query: "sessions=\(sessions.joined(separator: ","))", signed: true
        ))
        return reply.keys.map(\.envelope)
    }

    // Reactions (tapbacks)

    /// GET /reactions?context=[&target_id=][&include_removed=1][&since=]
    /// (signed, member endpoints auth). The node resolves to the
    /// newest per (target, member); removed stay hidden unless
    /// `includeRemoved` is set. With `since`, only those changed then or
    /// later; an older box sends them all.
    func getReactions(
        context: String, targetId: String? = nil, includeRemoved: Bool = false, since: UInt64 = 0
    ) async throws -> [NodeReaction] {
        struct Reply: Decodable { var context: String; var count: Int?; var reactions: [NodeReaction] }
        func encode(_ value: String) -> String {
            value.addingPercentEncoding(withAllowedCharacters: CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")) ?? value
        }
        var query = "context=\(encode(context))"
        if let targetId { query += "&target_id=\(encode(targetId))" }
        if includeRemoved { query += "&include_removed=1" }
        if since > 0 { query += "&since=\(since)" }
        let reply: Reply = try await performJSON(makeRequest(
            method: "GET", nodePath: "/reactions", query: query, signed: true
        ))
        return reply.reactions
    }

    /// POST /content/submit (signed, protobuf Envelope body) —
    /// the reaction envelope path, same as shares/metadata.
    @discardableResult
    func submitReaction(_ envelopeBytes: Data) async throws -> String {
        try await submitContent(envelopeBytes)
    }

    // Missed-call notes (content type 172)

    /// GET /missed-notes?since= (signed). Only notes addressed
    /// to me ever come back, newest first.
    func getMissedNotes(since: UInt64 = 0) async throws -> [NodeMissedNote] {
        struct Reply: Decodable { var notes: [NodeMissedNote]; var count: Int? }
        let reply: Reply = try await performJSON(makeRequest(
            method: "GET", nodePath: "/missed-notes", query: "since=\(since)", signed: true
        ))
        return reply.notes
    }

    // Games (content types 174/175)

    /// Whether this server has Block Builder. Asking for a ticket the
    /// wrong way (GET) makes none: a server with the game answers 405,
    /// one without it 404 (or its web page, reached without `/api`).
    func hasBlockBuilder() async throws -> Bool {
        do {
            _ = try await perform(makeRequest(method: "GET", nodePath: "/world/ticket", signed: true))
            return false
        } catch let error as TinyWebClientError where error.status == 405 {
            return true
        } catch let error as TinyWebClientError where error.status == 404 {
            return false
        }
    }

    /// POST /world/ticket (signed). One ticket, good for joining the
    /// block world once: the server's JSON as it came, for the page.
    func blockBuilderTicket() async throws -> [String: Any] {
        let (data, _) = try await perform(makeRequest(method: "POST", nodePath: "/world/ticket", signed: true))
        guard let reply = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              reply["ticket"] is String
        else { throw TinyWebClientError.decoding("Expected a Block Builder ticket") }
        return reply
    }

    /// GET /games (signed). Every game record the box holds,
    /// grouped by game, in seq order; the app folds them.
    func getGames() async throws -> [NodeGameRecord] {
        struct Reply: Decodable { var records: [NodeGameRecord]; var count: Int? }
        let reply: Reply = try await performJSON(makeRequest(
            method: "GET", nodePath: "/games", signed: true
        ))
        return reply.records
    }

    /// GET /game-chat?game=&since= (signed). One game's chat
    /// lines, oldest first.
    func getGameChat(gameIdHex: String, since: UInt64 = 0) async throws -> [NodeGameChatLine] {
        struct Reply: Decodable { var lines: [NodeGameChatLine]; var count: Int? }
        let reply: Reply = try await performJSON(makeRequest(
            method: "GET", nodePath: "/game-chat",
            query: "game=\(gameIdHex)&since=\(since)", signed: true
        ))
        return reply.lines
    }

    // Game-room voice lobby (content types 177/178)

    /// GET /lobby/presence?room= (signed, device auth). The box
    /// wraps the list as `members`; `occupants` is kept as a
    /// legacy alias only.
    func getLobbyPresence(room: String = GameRoomLobby.roomName) async throws -> [NodeLobbyOccupant] {
        struct Reply: Decodable {
            var room: String?
            var occupants: [NodeLobbyOccupant]
            var count: Int?
            private enum CodingKeys: String, CodingKey { case room, members, occupants, count }
            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                room = try c.decodeIfPresent(String.self, forKey: .room)
                count = try c.decodeIfPresent(Int.self, forKey: .count)
                if let members = try c.decodeIfPresent([NodeLobbyOccupant].self, forKey: .members) {
                    occupants = members
                } else if let legacy = try c.decodeIfPresent([NodeLobbyOccupant].self, forKey: .occupants) {
                    occupants = legacy
                } else {
                    throw DecodingError.keyNotFound(
                        CodingKeys.members,
                        DecodingError.Context(codingPath: decoder.codingPath,
                                              debugDescription: "Lobby presence reply has no members list"))
                }
            }
        }
        func encode(_ value: String) -> String {
            value.addingPercentEncoding(
                withAllowedCharacters: CharacterSet(
                    charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
                )
            ) ?? value
        }
        let reply: Reply = try await performJSON(makeRequest(
            method: "GET", nodePath: "/lobby/presence",
            query: "room=\(encode(room))", signed: true
        ))
        return reply.occupants
    }

    /// GET /lobby/signals (signed, device auth). Pending signals
    /// addressed to this device, oldest first.
    func getLobbySignals() async throws -> [NodeLobbySignal] {
        struct Reply: Decodable { var signals: [NodeLobbySignal]; var count: Int? }
        let reply: Reply = try await performJSON(makeRequest(
            method: "GET", nodePath: "/lobby/signals", signed: true
        ))
        return reply.signals
    }

    // Photo wall (blobs + comments, content type 176)

    /// The family photo wall, from the real listing source:
    /// blob announcements via `GET /content/recent?content_type=165`
    /// (box `handle_content_recent`; type 165 is a broadcast type,
    /// so every enrolled member sees the household's records).
    /// Each envelope's payload is a `BlobAnnouncement`; live
    /// `kind == "photo"` records become wall entries, newest
    /// version per blob id wins. There is no `/photo-wall` route
    /// on the box. Fetch/decode failures throw — never an
    /// invented empty wall.
    func getPhotoWall() async throws -> [NodeWallPhoto] {
        guard let identity else { throw TinyWebClientError.missingIdentity }
        let fetched = try await getContentRecent(
            forHex: identity.memberPubkeyHex,
            contentType: TinyWebContentType.blobAnnouncement,
            limit: 100
        )
        var newestByBlobId: [String: BlobAnnouncementRecord] = [:]
        for entry in fetched where entry.content_type == TinyWebContentType.blobAnnouncement {
            let bytes = try TinyWebHex.decode(entry.envelope)
            let record = try BlobAnnouncements.record(inEnvelopeBytes: bytes)
            guard record.blobId.count == 32 else { continue }
            let key = record.blobId.twHex
            if let existing = newestByBlobId[key], existing.updatedAt >= record.updatedAt { continue }
            newestByBlobId[key] = record
        }
        return newestByBlobId.values
            .compactMap(\.wallPhoto)
            .sorted { $0.created_at > $1.created_at }
    }

    /// GET /photo-posts (signed). The photo wall feed, newest
    /// first (created_at desc, blob_id desc tie-break). Legacy
    /// photos have a null `post_id` and an empty caption.
    func getPhotoPosts() async throws -> [NodePhotoPost] {
        struct Reply: Decodable { var posts: [NodePhotoPost]; var count: Int? }
        let reply: Reply = try await performJSON(makeRequest(
            method: "GET", nodePath: "/photo-posts", signed: true
        ))
        return reply.posts
    }

    /// GET /photo-comments?photo= (signed). One photo's comments,
    /// oldest first.
    func getPhotoComments(photoBlobIdHex: String) async throws -> [NodePhotoComment] {
        struct Reply: Decodable { var comments: [NodePhotoComment]; var count: Int? }
        func encode(_ value: String) -> String {
            value.addingPercentEncoding(withAllowedCharacters: CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")) ?? value
        }
        let reply: Reply = try await performJSON(makeRequest(
            method: "GET", nodePath: "/photo-comments",
            query: "photo=\(encode(photoBlobIdHex))", signed: true
        ))
        return reply.comments
    }

    /// POST /content/submit — photo-comment envelope, same as reactions.
    @discardableResult
    func submitPhotoComment(_ envelopeBytes: Data) async throws -> String {
        try await submitContent(envelopeBytes)
    }

    /// POST /content/submit — photo-post envelope, same as reactions.
    @discardableResult
    func submitPhotoPost(_ envelopeBytes: Data) async throws -> String {
        try await submitContent(envelopeBytes)
    }

    // Chore chart (definitions 181, updates 182)

    /// GET /chores (signed). The box's folded view of the chart:
    /// every chore with its current state, as `NodeChore` rows.
    func getChores() async throws -> Listed<NodeChore> {
        struct Reply: Decodable, CarriesCapabilities {
            var chores: [NodeChore]
            var count: Int?
            var capabilities: Capabilities?
        }
        let reply: Reply = try await performJSON(makeRequest(
            method: "GET", nodePath: "/chores", signed: true
        ))
        return Listed(rows: reply.chores, can: reply.can)
    }

    /// POST /content/submit — the chore-definition envelope path.
    @discardableResult
    func submitChoreDefinition(_ envelopeBytes: Data) async throws -> String {
        try await submitContent(envelopeBytes)
    }

    /// POST /content/submit — the chore-update envelope path.
    @discardableResult
    func submitChoreUpdate(_ envelopeBytes: Data) async throws -> String {
        try await submitContent(envelopeBytes)
    }

    /// Announces `data` as a blob, then PUT /blobs/<id> (signed).
    /// The box refuses a PUT with no live type-165 announcement
    /// (404 `Blob not announced`) or a size mismatch (400), so the
    /// signed announcement — committing to the exact ciphertext
    /// size — is submitted BEFORE the upload. Returns the blob id
    /// (SHA-256 of the bytes) as hex.
    @discardableResult
    func uploadBlob(
        _ data: Data, kind: String = "file", filename: String = ""
    ) async throws -> String {
        guard let identity else { throw TinyWebClientError.missingIdentity }
        let announcement = try BlobAnnouncements.buildEnvelope(
            data: data, kind: kind, filename: filename, identity: identity)
        try await submitContent(announcement)
        let blobId = Digests.sha256(data).twHex
        _ = try await perform(makeRequest(
            method: "PUT", nodePath: "/blobs/\(blobId)",
            body: data, contentType: "application/octet-stream", signed: true
        ))
        return blobId
    }

    // Locations (current location only; no history)

    /// GET /locations (signed, member endpoints auth). Only
    /// members currently sharing appear in the reply.
    func getLocations() async throws -> [NodeLocation] {
        struct Reply: Decodable { var locations: [NodeLocation]; var count: Int? }
        let reply: Reply = try await performJSON(makeRequest(
            method: "GET", nodePath: "/locations", signed: true
        ))
        return reply.locations
    }

    /// POST /content/submit (signed, protobuf Envelope body) —
    /// the location envelope path, same as reactions.
    @discardableResult
    func submitLocation(_ envelopeBytes: Data) async throws -> String {
        try await submitContent(envelopeBytes)
    }

    // Watch (browse + play + progress)

    /// GET /watch/items (signed).
    func getWatchItems() async throws -> [NodeWatchItem] {
        struct Reply: Decodable { var items: [NodeWatchItem]; var count: Int? }
        let reply: Reply = try await performJSON(makeRequest(
            method: "GET", nodePath: "/watch/items", signed: true
        ))
        return reply.items
    }

    /// GET /watch/progress (signed). Only the caller's own
    /// rows ever come back.
    func getWatchProgress() async throws -> [NodeWatchProgress] {
        struct Reply: Decodable { var progress: [NodeWatchProgress]; var count: Int? }
        let reply: Reply = try await performJSON(makeRequest(
            method: "GET", nodePath: "/watch/progress", signed: true
        ))
        return reply.progress
    }

    /// POST /watch/stream-token (signed, JSON {"blob_id": hex}).
    func requestStreamToken(blobId: String) async throws -> StreamTokenResult {
        try await performJSON(makeRequest(
            method: "POST", nodePath: "/watch/stream-token",
            body: jsonBody(["blob_id": blobId]),
            contentType: "application/json", signed: true
        ))
    }

    /// Playback URL for one blob: the token authorizes only
    /// that blob and AVPlayer uses the URL as-is (no headers).
    func playbackURL(mediaBlobId: String, streamToken: String) -> URL? {
        guard let base = configurationNow.baseURL?.absoluteString else { return nil }
        let encoded = streamToken.addingPercentEncoding(
            withAllowedCharacters: CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        ) ?? streamToken
        return URL(string: "\(base)/blobs/\(mediaBlobId)?stream_token=\(encoded)")
    }

    /// GET /blobs/<id> (signed) — small blobs such as posters,
    /// fetched whole (never streamed). Blob ids are the SHA-256
    /// of the bytes (that is how `uploadBlob` derives them), so
    /// the download is verified against its id before any
    /// caller renders or plays it; a mismatch throws instead
    /// of handing corrupt/wrong bytes to the image view, the
    /// voice player, or drawing fetches, and is never cached
    /// (callers cache only on success).
    func fetchBlob(blobId: String) async throws -> Data {
        let (data, _) = try await perform(makeRequest(
            method: "GET", nodePath: "/blobs/\(blobId)", signed: true
        ))
        guard Digests.sha256(data).twHex == blobId.lowercased() else {
            throw TinyWebClientError.decoding(
                "blob \(blobId.lowercased()) failed its content-hash check")
        }
        return data
    }

    /// POST /content/submit — the watch-progress envelope path.
    @discardableResult
    func submitWatchProgress(_ envelopeBytes: Data) async throws -> String {
        try await submitContent(envelopeBytes)
    }

    // Watch Together (living-room TV, couch, couch chat)

    /// GET /watch/tv (signed).
    func getTVState() async throws -> NodeTVState {
        try await performJSON(makeRequest(method: "GET", nodePath: "/watch/tv", signed: true))
    }

    /// GET /watch/couch (signed). Only current-session seats
    /// fresher than 120s come back.
    func getCouch() async throws -> [NodeCouchSeat] {
        struct Reply: Decodable { var seats: [NodeCouchSeat]; var count: Int? }
        let reply: Reply = try await performJSON(makeRequest(
            method: "GET", nodePath: "/watch/couch", signed: true
        ))
        return reply.seats
    }

    /// GET /watch/chat?session=&since= (signed), oldest first.
    func getCouchChat(session: String, since: UInt64) async throws -> [NodeCouchChatLine] {
        struct Reply: Decodable { var lines: [NodeCouchChatLine]; var count: Int? }
        let reply: Reply = try await performJSON(makeRequest(
            method: "GET", nodePath: "/watch/chat",
            query: "session=\(session)&since=\(since)", signed: true
        ))
        return reply.lines
    }

    /// POST /content/submit — the TvState envelope path.
    @discardableResult
    func submitTVState(_ envelopeBytes: Data) async throws -> String {
        try await submitContent(envelopeBytes)
    }

    /// POST /content/submit — the CouchSeat envelope path.
    @discardableResult
    func submitSeat(_ envelopeBytes: Data) async throws -> String {
        try await submitContent(envelopeBytes)
    }

    /// POST /content/submit — the CouchChat envelope path.
    @discardableResult
    func submitChatLine(_ envelopeBytes: Data) async throws -> String {
        try await submitContent(envelopeBytes)
    }

    // Calls (1:1 voice/video signaling, content type 168)

    /// POST /content/submit — the call-signal envelope path.
    @discardableResult
    func submitCallSignal(_ envelopeBytes: Data) async throws -> String {
        try await submitContent(envelopeBytes)
    }

    /// POST /push/register (signed): one of this device's two APNs
    /// tokens, so the box can ring the phone or notify it.
    func registerPushToken(tokenHex: String, platform: PushPlatform = .calls) async throws {
        guard let identity else { throw TinyWebClientError.missingIdentity }
        _ = try await perform(makeRequest(
            method: "POST", nodePath: "/push/register",
            body: jsonBody(PushWake.registerBody(
                tokenHex: tokenHex, platform: platform,
                devicePubkeyHex: identity.devicePubkeyHex)),
            contentType: "application/json", signed: true
        ))
    }

    /// POST /push/unregister (signed): drops this device's push
    /// registration (token invalidated).
    func unregisterPushToken() async throws {
        guard let identity else { throw TinyWebClientError.missingIdentity }
        _ = try await perform(makeRequest(
            method: "POST", nodePath: "/push/unregister",
            body: jsonBody(PushWake.unregisterBody(devicePubkeyHex: identity.devicePubkeyHex)),
            contentType: "application/json", signed: true
        ))
    }

    /// POST /push/notices (signed): what happened for this person
    /// since `after`, the `latest` of the answer before; nil the
    /// first time.
    func takeNotices(after: Int64?) async throws -> NoticesResponse {
        var body: [String: Any] = [:]
        if let after { body["after"] = after }
        return try await performJSON(makeRequest(
            method: "POST", nodePath: "/push/notices",
            body: jsonBody(body),
            contentType: "application/json", signed: true
        ))
    }

    /// GET /calls/turn-credentials (signed member auth, like
    /// other box calls). The box answers 503 when no relay is
    /// configured; callers proceed with no relay ICE servers on any error.
    func getTurnCredentials() async throws -> TurnCredentialsResponse {
        try await performJSON(makeRequest(
            method: "GET", nodePath: "/calls/turn-credentials", signed: true
        ))
    }

    /// POST /calls/stats (signed). Best-effort call summary;
    /// callers must never let a failure here affect the call.
    func postCallStats(_ summary: CallStatsSummary) async throws {
        _ = try await perform(makeRequest(
            method: "POST", nodePath: "/calls/stats",
            body: jsonBody(summary.jsonObject),
            contentType: "application/json", signed: true
        ))
    }

    /// GET /calls/signals?since=<unix> (signed). Signals
    /// addressed to MY devices, oldest first.
    func getCallSignals(since: UInt64) async throws -> [NodeCallSignal] {
        struct Reply: Decodable { var signals: [NodeCallSignal]; var count: Int? }
        let reply: Reply = try await performJSON(makeRequest(
            method: "GET", nodePath: "/calls/signals",
            query: "since=\(since)", signed: true
        ))
        return reply.signals
    }

    // Events

    /// GET /events?from=&to=[&include_deleted=1] (signed).
    func getEvents(from: Int64, to: Int64, includeDeleted: Bool = false) async throws -> [NodeEvent] {
        struct Reply: Decodable { var events: [NodeEvent] }
        let query = "from=\(from)&to=\(to)" + (includeDeleted ? "&include_deleted=1" : "")
        let reply: Reply = try await performJSON(makeRequest(
            method: "GET", nodePath: "/events", query: query, signed: true
        ))
        return reply.events
    }

    /// GET /events/rsvps?event= (signed). Latest RSVP per member
    /// for one event; members with no RSVP are omitted.
    func getEventRsvps(eventIdHex: String) async throws -> [NodeEventRsvp] {
        struct Reply: Decodable { var rsvps: [NodeEventRsvp]; var count: Int? }
        func encode(_ value: String) -> String {
            value.addingPercentEncoding(withAllowedCharacters: CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")) ?? value
        }
        let reply: Reply = try await performJSON(makeRequest(
            method: "GET", nodePath: "/events/rsvps",
            query: "event=\(encode(eventIdHex))", signed: true
        ))
        return reply.rsvps
    }

    /// POST /content/submit — the event-RSVP envelope path, same
    /// as photo comments and reactions (content type 180).
    @discardableResult
    func submitEventRsvp(_ envelopeBytes: Data) async throws -> String {
        try await submitContent(envelopeBytes)
    }

    /// POST /events (signed, protobuf event-envelope body).
    @discardableResult
    func submitEvent(_ envelopeBytes: Data) async throws -> String {
        try await performText(makeRequest(
            method: "POST", nodePath: "/events",
            body: protobufBody(envelopeBytes), contentType: "application/x-protobuf", signed: true
        ))
    }

    /// PUT /events/:id (signed, protobuf envelope body).
    @discardableResult
    func updateEvent(eventIdHex: String, envelopeBytes: Data) async throws -> String {
        try await performText(makeRequest(
            method: "PUT", nodePath: "/events/\(eventIdHex)",
            body: protobufBody(envelopeBytes), contentType: "application/x-protobuf", signed: true
        ))
    }

    /// DELETE /events/:id (signed; body carries the tombstone envelope).
    @discardableResult
    func deleteEvent(eventIdHex: String, envelopeBytes: Data) async throws -> String {
        try await performText(makeRequest(
            method: "DELETE", nodePath: "/events/\(eventIdHex)",
            body: protobufBody(envelopeBytes), contentType: "application/x-protobuf", signed: true
        ))
    }

    // Devices + household

    /// GET /household/config (signed). HTTP 404 returns the
    /// unrestricted config; any other non-2xx/transport error
    /// throws so callers can warn and fall back to unrestricted.
    func fetchFamilyConfig() async throws -> FamilyConfig {
        do {
            let config: FamilyConfig = try await performJSON(makeRequest(
                method: "GET", nodePath: "/household/config", signed: true
            ))
            return config
        } catch let error as TinyWebClientError where error.status == 404 {
            return .unrestricted
        }
    }

    /// POST /household/config (signed, household admin only) —
    /// set the family's household name on the box. Body is exactly
    /// `{"household_name": "<name>"}`, matching the box parser: the
    /// name is trimmed, must be non-empty, and at most 80
    /// characters. Returns the box's full current config. A refused
    /// write throws with the box's reason; nothing fails silently.
    @discardableResult
    func setHouseholdName(_ name: String) async throws -> FamilyConfig {
        try await performJSON(makeRequest(
            method: "POST", nodePath: "/household/config",
            body: jsonBody(["household_name": name]),
            contentType: "application/json", signed: true
        ))
    }

    /// GET /household/devices (signed).
    func getHouseholdDevices() async throws -> [HouseholdMember] {
        struct Reply: Decodable { var members: [HouseholdMember] }
        let reply: Reply = try await performJSON(makeRequest(
            method: "GET", nodePath: "/household/devices", signed: true
        ))
        return reply.members
    }

    /// GET /devices?member= (signed; member or recorded parent only).
    func listDevices(memberHex: String) async throws -> [NodeDevice] {
        struct Reply: Decodable { var devices: [NodeDevice] }
        let reply: Reply = try await performJSON(makeRequest(
            method: "GET", nodePath: "/devices", query: "member=\(memberHex)", signed: true
        ))
        return reply.devices
    }

    /// POST /devices/revoke. Only the founder may revoke: anyone's
    /// phone, or another of their own, never the one in hand. The box takes the founder's word from
    /// the body, not from the signed request: this phone's member and
    /// device keys, and the device key's signature over the revocation.
    func revokeDevice(memberPubkey: String, devicePubkey: String) async throws -> RevokeDeviceResult {
        guard let identity else { throw TinyWebClientError.missingIdentity }
        let reason = ""
        let timestamp = UInt64(nowProvider().timeIntervalSince1970)
        let digest = try Digests.deviceRevocationDigest(
            memberPubkey: TinyWebHex.decode(memberPubkey),
            devicePubkey: TinyWebHex.decode(devicePubkey),
            revokedAt: timestamp, reason: reason)
        let signature = try SodiumKit.signDetached(
            message: digest, secretKey: identity.device.secretKey)
        return try await performJSON(makeRequest(
            method: "POST", nodePath: "/devices/revoke",
            body: jsonBody([
                "member_pubkey": memberPubkey,
                "device_pubkey": devicePubkey,
                "reason": reason,
                "founder_member_pubkey": identity.member.publicKey.twHex,
                "founder_device_pubkey": identity.device.publicKey.twHex,
                "timestamp": timestamp,
                "signature": signature.twHex,
            ]),
            contentType: "application/json", signed: true
        ))
    }

    // People & permissions (Utility Room)

    /// GET /family/roles (signed). Every member with their role.
    func getFamilyRoles() async throws -> [FamilyMemberRole] {
        let reply: FamilyRolesResponse = try await performJSON(makeRequest(
            method: "GET", nodePath: "/family/roles", signed: true
        ))
        return reply.members
    }

    /// GET /family/neighborhoods (signed). The neighborhoods this
    /// member's family is in, as its own box lists them.
    func getFamilyNeighborhoods() async throws -> [FamilyNeighborhood] {
        let reply: FamilyNeighborhoodsResponse = try await performJSON(makeRequest(
            method: "GET", nodePath: "/family/neighborhoods", signed: true
        ))
        return reply.neighborhoods
    }

    /// POST /family/roles (signed) `{member_pubkey, role}` plus
    /// `fledgling_sponsor_member_pubkey` when the role is
    /// fledgling (box `handle_family_roles_set` requires it then,
    /// and rejects a sponsor for any other role). The box
    /// enforces who may set what and answers 403 with a plain
    /// message when refused; that surfaces as a node error.
    func setFamilyRole(
        member: String, role: FamilyRole,
        fledglingSponsorMemberPubkey: String? = nil
    ) async throws {
        var fields: [String: Any] = ["member_pubkey": member, "role": role.rawValue]
        if role == .fledgling {
            guard let fledglingSponsorMemberPubkey, !fledglingSponsorMemberPubkey.isEmpty else {
                throw TinyWebClientError.decoding("A fledgling needs a sponsor: pick a sponsor first.")
            }
            fields["fledgling_sponsor_member_pubkey"] = fledglingSponsorMemberPubkey
        }
        _ = try await perform(makeRequest(
            method: "POST", nodePath: "/family/roles",
            body: jsonBody(fields),
            contentType: "application/json", signed: true
        ))
    }

    /// Full list reply, including the top-level
    /// `monitoring_enabled` the dormancy display reads.
    func getFamilyVisibilityResponse() async throws -> FamilyVisibilityResponse {
        try await performJSON(makeRequest(
            method: "GET", nodePath: "/family/visibility", signed: true
        ))
    }

    /// GET /family/visibility?member=<own hex> (signed): the
    /// "my setting" form the box serves to any member for
    /// themselves (`handle_family_visibility_get`). Returns the
    /// full response so callers can also read
    /// `monitoring_enabled` and the effective level.
    func getMyFamilyVisibility(member: String) async throws -> FamilyVisibilityResponse {
        try await performJSON(makeRequest(
            method: "GET", nodePath: "/family/visibility",
            query: "member=\(member)", signed: true
        ))
    }

    /// Body for `PUT /family/visibility`. `level` is required on
    /// every PUT (no partial update on the box); `monitored` is
    /// sent only when the caller means to change the switch, so
    /// a level change omits it and a switch flip carries the
    /// kid's current level alongside the new switch value.
    static func familyVisibilityPutBody(
        member: String, level: FamilyVisibilityLevel, monitored: Bool?
    ) -> [String: Any] {
        var fields: [String: Any] = ["member_pubkey": member, "level": level.rawValue]
        if let monitored { fields["monitored"] = monitored }
        return fields
    }

    /// PUT /family/visibility (signed); admins only, `user` (kid)
    /// targets only on the box. Returns the stored values the
    /// box confirms, so callers render those, never a guess.
    @discardableResult
    func setFamilyVisibility(
        member: String, level: FamilyVisibilityLevel, monitored: Bool?
    ) async throws -> FamilyVisibilityWriteResult {
        try await performJSON(makeRequest(
            method: "PUT", nodePath: "/family/visibility",
            body: jsonBody(Self.familyVisibilityPutBody(
                member: member, level: level, monitored: monitored)),
            contentType: "application/json", signed: true
        ))
    }

    /// Level-only change: `monitored` is omitted, so the box
    /// keeps the stored switch value.
    func setFamilyVisibility(member: String, level: FamilyVisibilityLevel) async throws {
        _ = try await setFamilyVisibility(member: member, level: level, monitored: nil)
    }

    // Parent monitoring (brief A2, read-only GETs only)

    /// GET /monitoring/conversations?member=<hex> (signed).
    func getMonitoringConversations(member: String) async throws -> MonitoringConversationsResponse {
        try await performJSON(makeRequest(
            method: "GET", nodePath: "/monitoring/conversations",
            query: "member=\(member)", signed: true
        ))
    }

    /// GET /monitoring/thread?member=&group=&limit=&before= (signed),
    /// with `with=` in place of `group=` for a one-on-one chat.
    /// `before` is the integer row id of the oldest held record.
    func getMonitoringThread(
        member: String, chat: MonitoringChat, limit: Int = 100, before: Int64? = nil
    ) async throws -> MonitoringThreadResponse {
        let which = switch chat {
        case .group(let id): "group=\(id)"
        case .direct(let with): "with=\(with)"
        }
        var query = "member=\(member)&\(which)&limit=\(limit)"
        if let before { query += "&before=\(before)" }
        return try await performJSON(makeRequest(
            method: "GET", nodePath: "/monitoring/thread",
            query: query, signed: true
        ))
    }

    /// GET /monitoring/messages?member=&limit= (signed). Newest
    /// first across all the kid's conversations; the search-index
    /// and preview feed.
    func getMonitoringMessages(
        member: String, limit: Int = MonitoringLogic.searchIndexLimit
    ) async throws -> MonitoringMessagesResponse {
        try await performJSON(makeRequest(
            method: "GET", nodePath: "/monitoring/messages",
            query: "member=\(member)&limit=\(limit)", signed: true
        ))
    }

    /// GET /monitoring/flags?member=<hex> (signed). Newest first.
    func getMonitoringFlags(member: String) async throws -> MonitoringFlagsResponse {
        try await performJSON(makeRequest(
            method: "GET", nodePath: "/monitoring/flags",
            query: "member=\(member)", signed: true
        ))
    }

    /// GET /family/monitoring (signed). Readable by every member.
    func getFamilyMonitoring() async throws -> FamilyMonitoring {
        try await performJSON(makeRequest(
            method: "GET", nodePath: "/family/monitoring", signed: true
        ))
    }

    /// PUT /family/monitoring (signed) `{enabled}`; founder only.
    func setFamilyMonitoring(enabled: Bool) async throws {
        _ = try await perform(makeRequest(
            method: "PUT", nodePath: "/family/monitoring",
            body: jsonBody(["enabled": enabled]),
            contentType: "application/json", signed: true
        ))
    }

    /// POST /family/remove (signed) `{member_pubkey}`. The box enforces
    /// who may remove whom; the founder can never be removed.
    func removeFamilyMember(member: String) async throws {
        _ = try await perform(makeRequest(
            method: "POST", nodePath: "/family/remove",
            body: jsonBody(["member_pubkey": member]),
            contentType: "application/json", signed: true
        ))
    }

    // Remote invites (link + 3 words; server branch, not yet live)

    /// GET /family/remote-add (signed).
    func getRemoteAdd() async throws -> RemoteAddState {
        try await performJSON(makeRequest(
            method: "GET", nodePath: "/family/remote-add", signed: true
        ))
    }

    /// PUT /family/remote-add (signed, founder only) `{enabled}`.
    func setRemoteAdd(enabled: Bool) async throws {
        _ = try await perform(makeRequest(
            method: "PUT", nodePath: "/family/remote-add",
            body: jsonBody(["enabled": enabled]),
            contentType: "application/json", signed: true
        ))
    }

    /// POST /enroll/remote-invite (signed).
    func issueRemoteInvite(_ body: RemoteInviteIssueBody) async throws {
        let data = try JSONEncoder().encode(body)
        _ = try await perform(makeRequest(
            method: "POST", nodePath: "/enroll/remote-invite",
            body: data, contentType: "application/json", signed: true
        ))
    }

    /// GET /enroll/remote-invite (signed): the outstanding invite.
    func getRemoteInviteStatus() async throws -> RemoteInviteStatus {
        try await performJSON(makeRequest(
            method: "GET", nodePath: "/enroll/remote-invite", signed: true
        ))
    }

    /// POST /enroll/remote-invite/cancel (signed) `{invite_id}`.
    func cancelRemoteInvite(inviteId: String) async throws {
        _ = try await perform(makeRequest(
            method: "POST", nodePath: "/enroll/remote-invite/cancel",
            body: jsonBody(["invite_id": inviteId]),
            contentType: "application/json", signed: true
        ))
    }

    /// POST /enroll/remote-redeem (UNauthenticated).
    func remoteRedeem(
        inviteId: String, wordKeyHex: String, memberPubkey: String,
        devicePubkey: String, displayName: String, deviceCertHex: String
    ) async throws -> RemoteRedeemResult {
        try await performJSON(makeRequest(
            method: "POST", nodePath: "/enroll/remote-redeem",
            body: jsonBody([
                "invite_id": inviteId,
                "word_key": wordKeyHex,
                "member_pubkey": memberPubkey,
                "device_pubkey": devicePubkey,
                "display_name": displayName,
                "device_cert": deviceCertHex,
            ]),
            contentType: "application/json", signed: false
        ))
    }

    // Neighborhood founding (hood dataset + Front Door primary)

    /// GET `/family/id`: this family's id, nil until its founder gives it one.
    func familyId() async throws -> String? {
        let record: FamilyIdRecord = try await performJSON(makeRequest(
            method: "GET", nodePath: "/family/id", signed: true
        ))
        return record.family_id?.isEmpty == false ? record.family_id : nil
    }

    /// POST `/family/id` (the family's founder, once). Returns the id the box keeps.
    func setFamilyId(familyId: String, createdAt: UInt64, signature: String) async throws -> String? {
        let record: FamilyIdRecord = try await performJSON(makeRequest(
            method: "POST", nodePath: "/family/id",
            body: jsonBody([
                "family_id": familyId,
                "created_at": createdAt,
                "signature": signature,
            ]),
            contentType: "application/json", signed: true
        ))
        return record.family_id?.isEmpty == false ? record.family_id : nil
    }

    /// POST `/neighborhoods/create` on the founding family's own box.
    func foundNeighborhood(
        neighborhoodName: String,
        neighborhoodId: String,
        foundedAt: UInt64,
        signature: String,
        admitSignature: String,
        acceptSignature: String
    ) async throws -> NeighborhoodFoundResponse {
        try await performJSON(makeRequest(
            method: "POST", nodePath: "/neighborhoods/create",
            body: jsonBody([
                "neighborhood_name": neighborhoodName,
                "neighborhood_id": neighborhoodId,
                "founded_at": foundedAt,
                "signature": signature,
                "admit_signature": admitSignature,
                "accept_signature": acceptSignature,
            ]),
            contentType: "application/json", signed: true
        ))
    }

    // MARK: Neighborhood roster + guest visits (hood dataset)

    /// GET `/neighborhood/clan`
    func getNeighborhoodClan() async throws -> NeighborhoodClanResponse {
        try await performJSON(makeRequest(
            method: "GET", nodePath: "/neighborhood/clan", signed: true
        ))
    }

    /// GET `/neighborhood/members`
    func getNeighborhoodMembers() async throws -> NeighborhoodMembersResponse {
        try await performJSON(makeRequest(
            method: "GET", nodePath: "/neighborhood/members", signed: true
        ))
    }

    /// POST `/neighborhood/remove`
    func removeNeighborhoodMember(
        neighborhoodFounderPubkey: String,
        householdFounderPubkey: String,
        removedAt: UInt64,
        signature: String,
        peerNodePubkey: String?
    ) async throws -> NeighborhoodMemberMutationResponse {
        var fields: [String: Any] = [
            "neighborhood_founder_pubkey": neighborhoodFounderPubkey,
            "household_founder_pubkey": householdFounderPubkey,
            "removed_at": removedAt,
            "signature": signature,
        ]
        if let peerNodePubkey, !peerNodePubkey.isEmpty {
            fields["peer_node_pubkey"] = peerNodePubkey
        }
        return try await performJSON(makeRequest(
            method: "POST", nodePath: "/neighborhood/remove",
            body: jsonBody(fields),
            contentType: "application/json", signed: true
        ))
    }

    /// POST `/neighborhood/withdraw`
    func withdrawNeighborhoodMember(
        neighborhoodFounderPubkey: String,
        householdFounderPubkey: String,
        removedAt: UInt64,
        signature: String
    ) async throws -> NeighborhoodMemberMutationResponse {
        try await performJSON(makeRequest(
            method: "POST", nodePath: "/neighborhood/withdraw",
            body: jsonBody([
                "neighborhood_founder_pubkey": neighborhoodFounderPubkey,
                "household_founder_pubkey": householdFounderPubkey,
                "removed_at": removedAt,
                "signature": signature,
            ]),
            contentType: "application/json", signed: true
        ))
    }

    /// POST `/neighborhood/admit` on the hood dataset: the
    /// neighborhood founder admits a household. The body is
    /// self-verifying (founder member signature over the admit
    /// digest); the admit endpoint is the only writer of the
    /// pending admission row.
    func admitNeighborhoodMember(
        neighborhoodFounderPubkey: String,
        householdFounderPubkey: String,
        familyId: String,
        admittedAt: UInt64,
        admitSignature: String
    ) async throws -> NeighborhoodMemberMutationResponse {
        try await performJSON(makeRequest(
            method: "POST", nodePath: "/neighborhood/admit",
            body: jsonBody([
                "neighborhood_founder_pubkey": neighborhoodFounderPubkey,
                "household_founder_pubkey": householdFounderPubkey,
                "family_id": familyId,
                "admitted_at": admittedAt,
                "admit_signature": admitSignature,
            ]),
            contentType: "application/json", signed: true
        ))
    }

    /// POST `/neighborhood/invite` on the primary box (not hood-prefixed).
    func issueNeighborhoodInvite(body: [String: Any]) async throws -> NeighborhoodInviteIssueResponse {
        try await performJSON(makeRequest(
            method: "POST", nodePath: "/neighborhood/invite",
            body: jsonBody(body),
            contentType: "application/json", signed: true
        ))
    }

    /// POST `/neighborhood/visit/knock`
    func neighborhoodVisitKnock(body: [String: Any]) async throws -> NeighborhoodGuestVisit {
        try await performJSON(makeRequest(
            method: "POST", nodePath: "/neighborhood/visit/knock",
            body: jsonBody(body),
            contentType: "application/json", signed: true
        ))
    }

    /// GET `/neighborhood/visits` with `host_household_founder_pubkey`.
    func neighborhoodVisitsByHost(hostHouseholdFounderHex: String) async throws -> NeighborhoodVisitsResponse {
        let hex = hostHouseholdFounderHex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let encoded = hex.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? hex
        return try await performJSON(makeRequest(
            method: "GET", nodePath: "/neighborhood/visits",
            query: "host_household_founder_pubkey=\(encoded)", signed: true
        ))
    }

    /// POST `/neighborhood/visit/admit`
    func neighborhoodVisitAdmit(body: [String: Any]) async throws -> NeighborhoodGuestVisit {
        try await performJSON(makeRequest(
            method: "POST", nodePath: "/neighborhood/visit/admit",
            body: jsonBody(body),
            contentType: "application/json", signed: true
        ))
    }

    /// GET `/frontdoor/inbox` (founders only).
    func getFrontDoorInbox() async throws -> FrontDoorInboxResponse {
        try await performJSON(makeRequest(
            method: "GET", nodePath: "/frontdoor/inbox", signed: true
        ))
    }

    /// POST `/frontdoor/inbox/accept`. Who is in the family is not sent:
    /// the neighborhood asks the family's box.
    func acceptFrontDoorInbox(
        inviteId: String,
        acceptedAt: UInt64,
        acceptSignature: String
    ) async throws -> FrontDoorInboxActionResponse {
        try await performJSON(makeRequest(
            method: "POST", nodePath: "/frontdoor/inbox/accept",
            body: jsonBody([
                "invite_id": inviteId,
                "accepted_at": acceptedAt,
                "accept_signature": acceptSignature,
            ]),
            contentType: "application/json", signed: true
        ))
    }

    /// POST `/frontdoor/inbox/decline`
    func declineFrontDoorInbox(
        inviteId: String,
        neighborhoodFounderPubkey: String,
        householdFounderPubkey: String,
        declinedAt: UInt64,
        signature: String
    ) async throws -> FrontDoorInboxActionResponse {
        try await performJSON(makeRequest(
            method: "POST", nodePath: "/frontdoor/inbox/decline",
            body: jsonBody([
                "invite_id": inviteId,
                "neighborhood_founder_pubkey": neighborhoodFounderPubkey,
                "household_founder_pubkey": householdFounderPubkey,
                "declined_at": declinedAt,
                "signature": signature,
            ]),
            contentType: "application/json", signed: true
        ))
    }

    /// POST `/neighborhood/visit/deny` — body is `visit_id` only; no admit digest.
    func neighborhoodVisitDeny(visitId: String) async throws -> NeighborhoodGuestVisit {
        try await performJSON(makeRequest(
            method: "POST", nodePath: "/neighborhood/visit/deny",
            body: jsonBody(NeighborhoodVisitWire.visitIdBody(visitId: visitId)),
            contentType: "application/json", signed: true
        ))
    }

    // Sync

    /// GET /sync/status (signed).
    func getSyncStatus() async throws -> SyncStatus {
        try await performJSON(makeRequest(
            method: "GET", nodePath: "/sync/status", signed: true
        ))
    }
}

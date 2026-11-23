import Foundation
import os

// MARK: - Relay (TURN) credentials

/// One ICE server as the box returns it in
/// `GET /calls/turn-credentials`: a standard RTCIceServer shape
/// (`urls` may be one string or a list).
public struct IceServerConfig: Codable, Equatable {
    public var urls: [String]
    public var username: String?
    public var credential: String?

    public init(urls: [String], username: String? = nil, credential: String? = nil) {
        self.urls = urls
        self.username = username
        self.credential = credential
    }

    private enum CodingKeys: String, CodingKey { case urls, username, credential }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let list = try? c.decode([String].self, forKey: .urls) {
            urls = list
        } else if let single = try? c.decode(String.self, forKey: .urls) {
            urls = [single]
        } else {
            urls = []
        }
        username = try c.decodeIfPresent(String.self, forKey: .username)
        credential = try c.decodeIfPresent(String.self, forKey: .credential)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(urls, forKey: .urls)
        try c.encodeIfPresent(username, forKey: .username)
        try c.encodeIfPresent(credential, forKey: .credential)
    }
}

/// Reply from `GET /calls/turn-credentials`.
public struct TurnCredentialsResponse: Codable, Equatable {
    public var iceServers: [IceServerConfig]
    public var fetchedAt: UInt64?
    /// Optional STUN URL from the family box (not a public relay).
    public var stunURL: String?

    public init(
        iceServers: [IceServerConfig], fetchedAt: UInt64? = nil,
        stunURL: String? = nil
    ) {
        self.iceServers = iceServers
        self.fetchedAt = fetchedAt
        self.stunURL = stunURL
    }

    private enum CodingKeys: String, CodingKey {
        case iceServers = "ice_servers"
        case fetchedAt = "fetched_at"
        case stunURL = "stun_url"
    }
}

/// Hands out relay servers, caching a successful fetch for up
/// to an hour. Any fetch failure (including the box's 503 when
/// no relay is configured) resolves to no relay servers, so a
/// call proceeds with local-network ICE only and is never blocked.
public final class TurnCredentialsResolver: @unchecked Sendable {
    public static let cacheTTL: TimeInterval = 3600
    /// How long an empty result is cached. Empty usually means
    /// "no relay configured yet"; caching that for the full hour
    /// would run host-only ICE long after the relay appears, so
    /// empty results get only this brief negative cache.
    public static let emptyCacheTTL: TimeInterval = 60

    private var cachedServers: [IceServerConfig]?
    private var cachedAt: Date?
    private let nowProvider: () -> Date
    private let lock = NSLock()

    public init(now: @escaping () -> Date = Date.init) {
        self.nowProvider = now
    }

    private func ttl(for servers: [IceServerConfig]) -> TimeInterval {
        servers.isEmpty ? Self.emptyCacheTTL : Self.cacheTTL
    }

    public var hasFreshCache: Bool {
        lock.lock(); defer { lock.unlock() }
        guard let cachedServers, let cachedAt else { return false }
        return nowProvider().timeIntervalSince(cachedAt) < ttl(for: cachedServers)
    }

    public func cachedServersIfFresh() -> [IceServerConfig]? {
        lock.lock(); defer { lock.unlock() }
        guard let cachedServers, let cachedAt,
              nowProvider().timeIntervalSince(cachedAt) < ttl(for: cachedServers) else { return nil }
        return cachedServers
    }

    public func store(_ servers: [IceServerConfig], at date: Date? = nil) {
        lock.lock(); defer { lock.unlock() }
        cachedServers = servers
        cachedAt = date ?? nowProvider()
    }

    public func clear() {
        lock.lock(); defer { lock.unlock() }
        cachedServers = nil
        cachedAt = nil
    }

    /// Fresh cache wins; otherwise `fetch` runs once and its
    /// result is cached. A thrown fetch yields `[]`.
    public func resolve(fetch: () async throws -> [IceServerConfig]) async -> [IceServerConfig] {
        if let fresh = cachedServersIfFresh() { return fresh }
        do {
            let servers = try await fetch()
            store(servers)
            return servers
        } catch {
            return []
        }
    }
}

/// The full ICE server list for one peer connection: only relay
/// servers fetched from the family box (empty when fetch failed).
public enum CallIceConfiguration {
    public static func servers(relay: [IceServerConfig]) -> [IceServerConfig] {
        relay.filter { !$0.urls.isEmpty }
    }

    /// ICE servers for one call: optional box STUN first, then
    /// relay servers from `GET /calls/turn-credentials`.
    public static func servers(from credentials: TurnCredentialsResponse) -> [IceServerConfig] {
        var built = servers(relay: credentials.iceServers)
        let stun = credentials.stunURL?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !stun.isEmpty {
            built.insert(IceServerConfig(urls: [stun]), at: 0)
        }
        return built
    }

    /// Count of TURN/TURNS servers in a built list, for
    /// credential-free logging.
    public static func relayCount(in servers: [IceServerConfig]) -> Int {
        servers.filter { server in
            server.urls.contains { $0.lowercased().hasPrefix("turn:") || $0.lowercased().hasPrefix("turns:") }
        }.count
    }
}

// MARK: - Quality + path

/// Small quality label shown in the call screen.
public enum CallQuality: String, Equatable {
    case good = "Good"
    case weak = "Weak"
    case poor = "Poor"

    public var label: String { rawValue }

    /// Worst of jitter / loss / RTT decides.
    public static func assess(jitterMs: Double, packetsLostPct: Double, rttMs: Double) -> CallQuality {
        if jitterMs > 100 || packetsLostPct > 20 || rttMs > 300 { return .poor }
        if jitterMs > 50 || packetsLostPct > 10 || rttMs > 150 { return .weak }
        return .good
    }
}

/// Which kind of path the winning candidate pair took.
public enum CallPath: String, Equatable {
    case direct
    case relayed
    case unknown

    public static func fromCandidateType(_ type: String?) -> CallPath {
        switch type?.lowercased() {
        case "relay": return .relayed
        case "host", "srflx", "prflx": return .direct
        default: return .unknown
        }
    }

    public static func fromPair(localType: String?, remoteType: String?) -> CallPath {
        if fromCandidateType(localType) == .relayed || fromCandidateType(remoteType) == .relayed {
            return .relayed
        }
        if fromCandidateType(localType) == .direct || fromCandidateType(remoteType) == .direct {
            return .direct
        }
        return .unknown
    }
}

/// One sampled view of the live connection.
public struct CallStatsSnapshot: Equatable {
    public var jitterMs: Double
    public var packetsLostPct: Double
    public var rttMs: Double
    public var candidateType: String?
    public var path: CallPath

    public init(jitterMs: Double = 0, packetsLostPct: Double = 0, rttMs: Double = 0,
                candidateType: String? = nil, path: CallPath = .unknown) {
        self.jitterMs = jitterMs
        self.packetsLostPct = packetsLostPct
        self.rttMs = rttMs
        self.candidateType = candidateType
        self.path = path
    }

    public var quality: CallQuality {
        CallQuality.assess(jitterMs: jitterMs, packetsLostPct: packetsLostPct, rttMs: rttMs)
    }

    /// One statistics entry flattened for parsing: a type plus
    /// stringified values (numbers as their string form).
    public struct Entry: Equatable {
        public var id: String
        public var type: String
        public var values: [String: String]
        public init(id: String, type: String, values: [String: String]) {
            self.id = id; self.type = type; self.values = values
        }
    }

    /// Builds a snapshot from flattened statistics entries
    /// (candidate-pair + local/remote candidate + inbound-rtp),
    /// as gathered from an RTCStatisticsReport.
    public static func from(entries: [Entry]) -> CallStatsSnapshot? {
        guard !entries.isEmpty else { return nil }
        var jitterMs = 0.0
        var lossPct = 0.0
        var rttMs = 0.0
        var hasInbound = false

        for entry in entries where entry.type == "inbound-rtp" {
            if let jitter = Double(entry.values["jitter"] ?? "") {
                jitterMs = max(jitterMs, jitter * 1000)
                hasInbound = true
            }
            let lost = Double(entry.values["packetsLost"] ?? "") ?? 0
            let received = Double(entry.values["packetsReceived"] ?? "") ?? 0
            if received + lost > 0 {
                lossPct = max(lossPct, lost / (received + lost) * 100)
                hasInbound = true
            }
        }
        // remote-inbound-rtp carries RTT (and sometimes loss).
        for entry in entries where entry.type == "remote-inbound-rtp" {
            if let rtt = Double(entry.values["roundTripTime"] ?? "") {
                rttMs = max(rttMs, rtt * 1000)
            }
        }

        var byId: [String: Entry] = [:]
        for entry in entries { byId[entry.id] = entry }

        var pair: Entry?
        for entry in entries where entry.type == "candidate-pair" {
            let state = entry.values["state"] ?? ""
            let selected = entry.values["selected"] ?? ""
            let nominated = entry.values["nominated"] ?? ""
            if state == "succeeded" || selected == "true" || nominated == "true" {
                pair = entry
                break
            }
            if pair == nil { pair = entry }
        }
        var candidateType: String?
        var path: CallPath = .unknown
        if let pair {
            if let rtt = Double(pair.values["currentRoundTripTime"] ?? "") {
                rttMs = max(rttMs, rtt * 1000)
            }
            let local = pair.values["localCandidateId"].flatMap { byId[$0] }?.values["candidateType"]
            let remote = pair.values["remoteCandidateId"].flatMap { byId[$0] }?.values["candidateType"]
            candidateType = (local == "relay" || remote == "relay") ? "relay" : (remote ?? local)
            path = CallPath.fromPair(localType: local, remoteType: remote)
        }

        guard hasInbound || pair != nil || rttMs > 0 else { return nil }
        return CallStatsSnapshot(
            jitterMs: jitterMs, packetsLostPct: lossPct, rttMs: rttMs,
            candidateType: candidateType, path: path)
    }
}

/// Body posted to `POST /calls/stats` when a call ends.
public struct CallStatsSummary: Codable, Equatable {
    public var callId: String
    public var role: String // "caller" | "callee"
    public var durationSeconds: Double
    public var path: String // "direct" | "relayed" | "unknown"
    public var packetsLostPct: Double
    public var jitterMs: Double
    public var rttMs: Double
    public var endedReason: String
    /// This device's pubkey hex. Without it the box attributes
    /// the record to the caller's oldest trusted device, so
    /// per-device quality data is silently wrong for anyone
    /// with several devices. Empty omits the key (box fallback).
    public var devicePubkey: String

    public init(callId: String, role: String, durationSeconds: Double, path: String,
                packetsLostPct: Double, jitterMs: Double, rttMs: Double, endedReason: String,
                devicePubkey: String = "") {
        self.callId = callId
        self.role = role
        self.durationSeconds = durationSeconds
        self.path = path
        self.packetsLostPct = packetsLostPct
        self.jitterMs = jitterMs
        self.rttMs = rttMs
        self.endedReason = endedReason
        self.devicePubkey = devicePubkey
    }

    private enum CodingKeys: String, CodingKey {
        case callId = "call_id"
        case role
        case durationSeconds = "duration_seconds"
        case path
        case packetsLostPct = "packets_lost_pct"
        case jitterMs = "jitter_ms"
        case rttMs = "rtt_ms"
        case endedReason = "ended_reason"
        case devicePubkey = "device_pubkey"
    }

    public var jsonObject: [String: Any] {
        var object: [String: Any] = [
            "call_id": callId,
            "role": role,
            "duration_seconds": durationSeconds,
            "path": path,
            "packets_lost_pct": packetsLostPct,
            "jitter_ms": jitterMs,
            "rtt_ms": rttMs,
            "ended_reason": endedReason,
        ]
        if !devicePubkey.isEmpty { object["device_pubkey"] = devicePubkey }
        return object
    }
}

// MARK: - Restart (ICE restart) state machine

/// Reconnect decisions for one call, kept pure so the whole
/// disconnected → reconnecting → restart → recovered / gave-up
/// walk is testable without a peer connection. Only the side
/// that was the original caller makes restart offers; the
/// other side waits for the caller's "restart" signal.
public struct CallRestartStateMachine: Equatable {
    public enum State: Equatable {
        case stable
        case reconnecting
        case gaveUp
    }

    public enum Action: Equatable {
        case none
        case showReconnecting
        case makeRestartOffer(attempt: Int)
        case waitForRestart(attempt: Int)
        case recovered
        case giveUp
    }

    public static let maxAttempts = 3
    /// Seconds a drop gets to heal itself before a restart.
    public static let reconnectGraceSeconds: TimeInterval = 3

    public let isCaller: Bool
    public private(set) var state: State = .stable
    public private(set) var attemptCount = 0

    public init(isCaller: Bool) {
        self.isCaller = isCaller
    }

    public var isReconnecting: Bool { state == .reconnecting }

    public mutating func handleDisconnected() -> Action {
        switch state {
        case .stable:
            state = .reconnecting
            return .showReconnecting
        case .reconnecting, .gaveUp:
            return .none
        }
    }

    /// A hard failure skips the grace window.
    public mutating func handleFailed() -> Action {
        if state == .gaveUp { return .none }
        state = .reconnecting
        return advanceAttempt()
    }

    /// The grace / attempt watchdog fired without recovery.
    public mutating func handleReconnectTimeout() -> Action {
        guard state == .reconnecting else { return .none }
        return advanceAttempt()
    }

    public mutating func handleConnected() -> Action {
        switch state {
        case .reconnecting:
            state = .stable
            attemptCount = 0
            return .recovered
        case .stable, .gaveUp:
            return .none
        }
    }

    /// The peer's restart offer arrived; stay reconnecting
    /// until the connection itself reports connected.
    public mutating func handleRestartOfferReceived() -> Action {
        if state == .stable {
            state = .reconnecting
            return .showReconnecting
        }
        return .none
    }

    public mutating func reset(isCaller: Bool) {
        self = CallRestartStateMachine(isCaller: isCaller)
    }

    private mutating func advanceAttempt() -> Action {
        if attemptCount >= Self.maxAttempts {
            state = .gaveUp
            return .giveUp
        }
        attemptCount += 1
        return isCaller
            ? .makeRestartOffer(attempt: attemptCount)
            : .waitForRestart(attempt: attemptCount)
    }
}

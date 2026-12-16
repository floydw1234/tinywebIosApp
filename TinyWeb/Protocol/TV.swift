import Foundation

/// Living-room TV: one shared TvState, couch seats and couch
/// chat. Mirrors `Watch`/`Locations`: the three records are
/// signed by the DEVICE key (TWTV/TWSEAT/TWCHAT) and carried
/// in the clear (content types 169/170/171). Only the remote
/// holder's transport publishes are accepted by the server;
/// parents may always take the remote — the server enforces
/// both, the app only offers the actions.
public enum TV {
    /// Drift past this many seconds triggers a resync seek.
    public static let driftToleranceSeconds: Double = 2
    /// Seats fresher than this are "on the couch" on the node.
    public static let seatFreshnessSeconds: UInt64 = 120
    /// Max couch-chat text length (server contract).
    public static let maxChatTextLength = 500
    /// Seconds after the end of an item before standby turns the TV off.
    public static let standbyAutoOffDelaySeconds: UInt64 = 60
    /// Inclusive playback-rate bounds for TvState field 12.
    public static let playbackRateMin: Double = 0.25
    public static let playbackRateMax: Double = 4.0
    /// Effective rate when proto field 12 is unset (0.0).
    public static let playbackRateDefault: Double = 1.0
    /// Holder speed presets (matches bench `PLAYBACK_RATES`).
    public static let playbackRates: [Double] = [0.5, 0.75, 1, 1.25, 1.5, 2]

    /// 0 or absent on the wire → 1.0×.
    public static func playbackRateEffective(_ rate: Double) -> Double {
        rate == 0 ? playbackRateDefault : rate
    }

    public static func isValidPlaybackRate(_ rate: Double) -> Bool {
        let effective = playbackRateEffective(rate)
        return effective >= playbackRateMin && effective <= playbackRateMax
    }

    // MARK: Live position (pure)

    /// Where the TV is at `now`: while playing, the stamped
    /// position advances with the wall clock times playback rate;
    /// paused/off stay put. A `now` before `stamped_at` (clock
    /// skew) clamps to the stamped position, never backwards past it.
    public static func livePositionSeconds(state: NodeTVState, now: UInt64) -> UInt64 {
        livePositionSeconds(
            status: state.status, positionSeconds: state.position_seconds,
            stampedAt: state.stamped_at, playbackRate: state.playback_rate, now: now
        )
    }

    /// Same computation over raw fields (proto record form).
    public static func livePositionSeconds(
        status: String, positionSeconds: UInt64, stampedAt: UInt64, now: UInt64
    ) -> UInt64 {
        livePositionSeconds(
            status: status, positionSeconds: positionSeconds, stampedAt: stampedAt,
            playbackRate: 0, now: now
        )
    }

    public static func livePositionSeconds(
        status: String, positionSeconds: UInt64, stampedAt: UInt64,
        playbackRate: Double, now: UInt64
    ) -> UInt64 {
        guard status == "playing" else { return positionSeconds }
        guard now > stampedAt else { return positionSeconds }
        let elapsed = Double(now - stampedAt) * playbackRateEffective(playbackRate)
        return positionSeconds + UInt64(elapsed)
    }

    public static func livePositionSeconds(state: NodeTVState, now: Date = Date()) -> UInt64 {
        livePositionSeconds(state: state, now: UInt64(max(now.timeIntervalSince1970, 0)))
    }

    // MARK: Standing by (pure)

    /// When playback reaches the end: `stamped_at + (runtime - position_seconds)`.
    /// Nil unless playing with a known runtime. A stamped position
    /// at/past the runtime ends at `stamped_at`.
    public static func endTimeSeconds(state: NodeTVState, runtimeSeconds: UInt64) -> UInt64? {
        guard runtimeSeconds > 0, state.status == "playing" else { return nil }
        if state.position_seconds >= runtimeSeconds { return state.stamped_at }
        let rate = playbackRateEffective(state.playback_rate)
        let remaining = Double(runtimeSeconds - state.position_seconds) / rate
        return state.stamped_at + UInt64(remaining)
    }

    /// True when playing and the live position has reached the runtime.
    public static func isStandingBy(state: NodeTVState, runtimeSeconds: UInt64, now: UInt64) -> Bool {
        guard runtimeSeconds > 0, state.status == "playing" else { return false }
        return livePositionSeconds(state: state, now: now) >= runtimeSeconds
    }

    public static func isStandingBy(state: NodeTVState, runtimeSeconds: UInt64, now: Date = Date()) -> Bool {
        isStandingBy(state: state, runtimeSeconds: runtimeSeconds, now: UInt64(max(now.timeIntervalSince1970, 0)))
    }

    /// Live position clamped at the runtime so a finished item stops at the end.
    public static func displayPositionSeconds(state: NodeTVState, runtimeSeconds: UInt64, now: UInt64) -> UInt64 {
        let live = livePositionSeconds(state: state, now: now)
        guard runtimeSeconds > 0 else { return live }
        return min(live, runtimeSeconds)
    }

    public static func displayPositionSeconds(state: NodeTVState, runtimeSeconds: UInt64, now: Date = Date()) -> UInt64 {
        displayPositionSeconds(state: state, runtimeSeconds: runtimeSeconds, now: UInt64(max(now.timeIntervalSince1970, 0)))
    }

    /// `endTime + 60s`, when the remote is released and the TV turns off.
    public static func autoOffDeadlineSeconds(state: NodeTVState, runtimeSeconds: UInt64) -> UInt64? {
        guard let end = endTimeSeconds(state: state, runtimeSeconds: runtimeSeconds) else { return nil }
        return end + standbyAutoOffDelaySeconds
    }

    /// Plain label, e.g. "Standing by — Goldilocks finished".
    public static func standingByText(itemTitle: String?) -> String {
        guard let itemTitle, !itemTitle.isEmpty else { return "Standing by" }
        return "Standing by — \(itemTitle) finished"
    }

    /// Remote keys for an off record: the current holder's 32-byte keys,
    /// falling back to our own identity keys when the current keys are
    /// missing or malformed. The node rejects empty remote keys.
    public static func offRemoteKeys(state: NodeTVState, identity: TinyWebIdentity) -> (member: Data, device: Data) {
        let member = (try? TinyWebHex.decode(state.remote_member_pubkey)) ?? Data()
        let device = (try? TinyWebHex.decode(state.remote_device_pubkey)) ?? Data()
        return (
            member: member.count == 32 ? member : identity.member.publicKey,
            device: device.count == 32 ? device : identity.device.publicKey
        )
    }

    /// True when the TV has nothing on it.
    public static func isOff(_ state: NodeTVState?) -> Bool {
        guard let state else { return true }
        return state.status == "off" || state.item_id.isEmpty
    }

    /// True when `memberHex`/`deviceHex` hold the remote.
    /// Both must match when the state names a device.
    public static func holdsRemote(
        state: NodeTVState?, memberHex: String?, deviceHex: String?
    ) -> Bool {
        guard let state, let memberHex, !state.remote_member_pubkey.isEmpty else { return false }
        guard state.remote_member_pubkey == memberHex else { return false }
        if !state.remote_device_pubkey.isEmpty, let deviceHex {
            return state.remote_device_pubkey == deviceHex
        }
        return true
    }

    /// True when a fetched state is a newer version than the
    /// one on screen (different `updated_at` or session).
    public static func isNewerVersion(_ new: NodeTVState, than old: NodeTVState?) -> Bool {
        guard let old else { return true }
        return new.updated_at != old.updated_at || new.session_id != old.session_id
    }

    /// True when the local player position has drifted from
    /// the TV's live position by more than the tolerance.
    public static func driftExceedsTolerance(
        playerSeconds: Double, liveSeconds: UInt64
    ) -> Bool {
        guard playerSeconds.isFinite else { return true }
        return abs(playerSeconds - Double(liveSeconds)) > driftToleranceSeconds
    }

    /// The display line for one couch-chat row.
    public static func chatDisplayText(kind: String, text: String, senderName: String) -> String {
        if kind == "remote_request" { return "\(senderName) asked for the remote" }
        return text
    }

    // MARK: Record + envelope

    private static func envelope(
        payload: Data, contentType: UInt32, timestamp: UInt64, identity: TinyWebIdentity
    ) throws -> Data {
        let header = EnvelopeHeader(
            version: 1, contentType: contentType, schemaVersion: 1,
            timestamp: timestamp, senderPubkey: identity.device.publicKey,
            recipientsPubkey: [], groupId: nil
        )
        let envelopeDigest = try Digests.envelopeDigest(header: header, ciphertext: payload)
        let envelopeSignature = try SodiumKit.signDetached(
            message: envelopeDigest, secretKey: identity.device.secretKey
        )
        return Envelope(
            header: header,
            payloadNonce: Data(repeating: 0, count: 24),
            ephemeralPubkey: identity.device.publicKey,
            payloadCiphertext: payload,
            keywraps: [],
            signature: envelopeSignature
        ).encoded()
    }

    /// Signed TvState envelope; header timestamp = updated_at.
    public static func buildTVStateEnvelope(
        itemId: Data, status: String, positionSeconds: UInt64, stampedAt: UInt64,
        remoteMemberPubkey: Data, remoteDevicePubkey: Data, sessionId: Data,
        identity: TinyWebIdentity, updatedAt: UInt64, playbackRate: Double = 0
    ) throws -> Data {
        let effective = playbackRateEffective(playbackRate)
        guard effective >= playbackRateMin, effective <= playbackRateMax else {
            throw TinyWebClientError.decoding(
                "playback_rate must be between \(playbackRateMin) and \(playbackRateMax)"
            )
        }
        let wireRate: Double = effective == playbackRateDefault ? 0 : effective
        var record = TvState(
            itemId: itemId, status: status, positionSeconds: positionSeconds,
            stampedAt: stampedAt, remoteMemberPubkey: remoteMemberPubkey,
            remoteDevicePubkey: remoteDevicePubkey, sessionId: sessionId,
            updatedAt: updatedAt,
            actorMemberPubkey: identity.member.publicKey,
            actorDevicePubkey: identity.device.publicKey,
            playbackRate: wireRate
        )
        record.signature = try SodiumKit.signDetached(
            message: try Digests.tvStateDigest(state: record), secretKey: identity.device.secretKey
        )
        return try envelope(
            payload: record.encoded(), contentType: TinyWebContentType.tvState,
            timestamp: record.updatedAt, identity: identity
        )
    }

    /// Signed CouchSeat envelope; header timestamp = updated_at.
    public static func buildSeatEnvelope(
        sessionId: Data, seated: Bool, identity: TinyWebIdentity, updatedAt: UInt64
    ) throws -> Data {
        var record = CouchSeat(
            sessionId: sessionId, seated: seated, updatedAt: updatedAt,
            actorMemberPubkey: identity.member.publicKey,
            actorDevicePubkey: identity.device.publicKey
        )
        record.signature = try SodiumKit.signDetached(
            message: try Digests.couchSeatDigest(seat: record), secretKey: identity.device.secretKey
        )
        return try envelope(
            payload: record.encoded(), contentType: TinyWebContentType.couchSeat,
            timestamp: record.updatedAt, identity: identity
        )
    }

    /// Signed CouchChat envelope; header timestamp = created_at.
    /// Text is truncated to the server's 500-character cap.
    public static func buildChatEnvelope(
        sessionId: Data, messageId: Data, kind: String, text: String,
        identity: TinyWebIdentity, createdAt: UInt64
    ) throws -> Data {
        var record = CouchChat(
            sessionId: sessionId, messageId: messageId, kind: kind,
            text: String(text.prefix(maxChatTextLength)), createdAt: createdAt,
            actorMemberPubkey: identity.member.publicKey,
            actorDevicePubkey: identity.device.publicKey
        )
        record.signature = try SodiumKit.signDetached(
            message: try Digests.couchChatDigest(chat: record), secretKey: identity.device.secretKey
        )
        return try envelope(
            payload: record.encoded(), contentType: TinyWebContentType.couchChat,
            timestamp: record.createdAt, identity: identity
        )
    }

    /// Records inside envelopes built locally.
    public static func state(inEnvelopeBytes bytes: Data) throws -> TvState {
        try TvState(decoding: Envelope(decoding: bytes).payloadCiphertext)
    }

    public static func seat(inEnvelopeBytes bytes: Data) throws -> CouchSeat {
        try CouchSeat(decoding: Envelope(decoding: bytes).payloadCiphertext)
    }

    public static func chat(inEnvelopeBytes bytes: Data) throws -> CouchChat {
        try CouchChat(decoding: Envelope(decoding: bytes).payloadCiphertext)
    }
}

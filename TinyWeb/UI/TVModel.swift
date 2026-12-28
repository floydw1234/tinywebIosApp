import Combine
import Foundation
import os

/// What the TV needs from the family it belongs to.
@MainActor
protocol TVHost: FeatureHost {
    var isOnScreen: Bool { get }
    func userName(forPubkeyHex hex: String) -> String
    func devices(forMemberHex memberHex: String) async -> [String]
}

extension AppModel: TVHost {}

/// The living-room TV of one family: the shelf of films, what is on
/// and who holds the remote, and the couch with its chat.
@MainActor
public final class TVModel: ObservableObject, FeatureModel {
    weak var host: (any TVHost)?
    var featureHost: (any FeatureHost)? { host }

    private var isOnScreen: Bool { host?.isOnScreen ?? false }
    private func userName(forPubkeyHex hex: String) -> String {
        host?.userName(forPubkeyHex: hex) ?? TinyWebHex.short(hex)
    }
    private func devices(forMemberHex memberHex: String) async -> [String] {
        await host?.devices(forMemberHex: memberHex) ?? []
    }

    // Watch (living-room TV: browse + play + progress)
    @Published public private(set) var watchItems: [NodeWatchItem] = []
    @Published public private(set) var watchProgress: [NodeWatchProgress] = []
    /// Poster bytes fetched whole from /blobs, cached in memory.
    private var posterCache: [String: Data] = [:]

    // Watch Together (the one living-room TV)
    @Published public private(set) var tvState: NodeTVState?
    @Published public private(set) var couchSeats: [NodeCouchSeat] = []
    @Published public private(set) var couchChatLines: [NodeCouchChatLine] = []
    /// Brief, plain server answer for a TV action (e.g. a 403
    /// refusal); shown once in the TV UI, never during playback
    /// as raw noise. Poll failures never touch it.
    @Published public var tvNotice: String?
    private var couchChatCursor: UInt64 = 0
    /// Pending standby auto-off, keyed to the TV state it was scheduled for.
    private var tvAutoOffTask: Task<Void, Never>?
    private var tvAutoOffKey: String?
    /// Progress saves are best-effort: failures are logged here,
    /// never shown in the user-facing banner.
    private static let log = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "TinyWeb", category: "WatchProgress")

    deinit { tvAutoOffTask?.cancel() }

    public func watchProgress(for item: NodeWatchItem) -> NodeWatchProgress? {
        Watch.progress(forItemId: item.item_id, in: watchProgress)
    }

    /// Fetches `GET /watch/items` + `GET /watch/progress`.
    public func loadWatch() async {
        guard let client = signedClient else { return }
        do {
            watchItems = try await client.getWatchItems()
            watchProgress = try await client.getWatchProgress()
            reevaluateTVStandbyAutoOff()
        } catch {
            host?.couldNotLoad(error, "Watch", warning: "Could not load Watch.") { [weak self] in
                await self?.loadWatch()
            }
        }
    }

    /// Poster bytes for one item, cached in memory; nil when
    /// the item has no poster or the fetch fails.
    public func posterData(for item: NodeWatchItem) async -> Data? {
        guard !item.poster_blob_id.isEmpty,
              let familyId = activeFamilyId else { return nil }
        let key = FamilyStateManifest.blobCacheKey(
            familyId: familyId, blobId: item.poster_blob_id)
        if let cached = posterCache[key] { return cached }
        guard let client = signedClient else { return nil }
        do {
            let data = try await client.fetchBlob(blobId: item.poster_blob_id)
            // A fetch that lands after a switch belongs to the old
            // family: drop it instead of caching/returning it here.
            guard client === signedClient else { return nil }
            posterCache[key] = data
            return data
        } catch {
            Self.log.error("Poster fetch failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// Cached poster without fetching (for synchronous views).
    public func cachedPosterData(for item: NodeWatchItem) -> Data? {
        guard !item.poster_blob_id.isEmpty,
              let familyId = activeFamilyId else { return nil }
        return posterCache[FamilyStateManifest.blobCacheKey(
            familyId: familyId, blobId: item.poster_blob_id)]
    }

    /// Mints a stream token and returns the playback URL.
    public func playbackURL(for item: NodeWatchItem) async throws -> URL {
        guard let client = signedClient else { throw TinyWebClientError.missingIdentity }
        let result = try await client.requestStreamToken(blobId: item.media_blob_id)
        guard let url = client.playbackURL(mediaBlobId: item.media_blob_id, streamToken: result.stream_token) else {
            throw TinyWebClientError.invalidBaseURL(client.baseURLString ?? "")
        }
        return url
    }

    /// Signs + submits one progress record and mirrors it
    /// locally so Continue Watching updates at once.
    public func saveWatchProgress(item: NodeWatchItem, positionSeconds: UInt64, playerDurationSeconds: Double? = nil) async {
        guard let client = signedClient else { return }
        let watched = Watch.isWatched(
            positionSeconds: positionSeconds,
            runtimeSeconds: item.runtime_seconds,
            playerDurationSeconds: playerDurationSeconds
        )
        do {
            let identity = try activeIdentity()
            let stamp = try nextStamp()
            let bytes = try Watch.buildProgressEnvelope(
                itemIdHex: item.item_id,
                positionSeconds: positionSeconds,
                watched: watched,
                identity: identity,
                now: stamp
            )
            try await client.submitWatchProgress(bytes)
            let row = NodeWatchProgress(
                item_id: item.item_id,
                member_pubkey: identity.memberPubkeyHex,
                position_seconds: positionSeconds,
                watched: watched,
                updated_at: stamp
            )
            watchProgress.removeAll { $0.item_id == item.item_id }
            watchProgress.append(row)
        } catch {
            // Best-effort: a stale rejection, a lost connection, or
            // any other save failure is logged, never bannered. The
            // next periodic/pause/close save retries with a newer stamp.
            Self.log.error(
                "Could not save watching progress: \(FriendlyError.detail(for: error), privacy: .public)")
        }
    }

    // MARK: Watch Together (TV + couch + chat)

    public var tvItem: NodeWatchItem? {
        guard let tvState, !tvState.item_id.isEmpty else { return nil }
        return watchItems.first { $0.item_id == tvState.item_id }
    }

    public var tvIsOn: Bool { !TV.isOff(tvState) }

    public var iHoldTVRemote: Bool {
        TV.holdsRemote(state: tvState, memberHex: myPubkeyHex, deviceHex: host?.meta?.devicePubkey)
    }

    public func tvLivePosition(now: Date = Date()) -> UInt64 {
        guard let tvState else { return 0 }
        return TV.livePositionSeconds(state: tvState, now: now)
    }

    public var tvRuntimeSeconds: UInt64 { tvItem?.runtime_seconds ?? 0 }

    public func tvIsStandingBy(now: Date = Date()) -> Bool {
        guard let tvState else { return false }
        return TV.isStandingBy(state: tvState, runtimeSeconds: tvRuntimeSeconds, now: now)
    }

    /// Display position clamped at the runtime while standing by.
    public func tvDisplayPosition(now: Date = Date()) -> UInt64 {
        guard let tvState else { return 0 }
        return TV.displayPositionSeconds(state: tvState, runtimeSeconds: tvRuntimeSeconds, now: now)
    }

    public func tvStandingByText(now: Date = Date()) -> String? {
        guard tvIsStandingBy(now: now) else { return nil }
        return TV.standingByText(itemTitle: tvItem?.title)
    }

    func cancelTVStandbyAutoOff() {
        tvAutoOffTask?.cancel()
        tvAutoOffTask = nil
        tvAutoOffKey = nil
    }

    /// Schedules (or cancels) the standby auto-off for the current
    /// TV state. Only the remote holder publishes the off state.
    /// Re-evaluated on every TV state change and poll; a state whose
    /// live position is back under the runtime cancels the pending off.
    public func reevaluateTVStandbyAutoOff(now: Date = Date()) {
        guard isOnScreen, let state = tvState, let item = tvItem, iHoldTVRemote,
              let deadline = TV.autoOffDeadlineSeconds(state: state, runtimeSeconds: item.runtime_seconds)
        else {
            cancelTVStandbyAutoOff()
            return
        }
        let key = "\(state.session_id)|\(state.updated_at)|\(deadline)"
        if tvAutoOffKey == key, tvAutoOffTask != nil { return }
        tvAutoOffTask?.cancel()
        tvAutoOffKey = key
        let deadlineDate = Date(timeIntervalSince1970: TimeInterval(deadline))
        let delay = deadlineDate.timeIntervalSince(now)
        tvAutoOffTask = Task { [weak self] in
            if delay > 0 {
                do { try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) } catch { return }
            }
            guard !Task.isCancelled else { return }
            await self?.fireTVStandbyAutoOff(key: key)
        }
    }

    private func fireTVStandbyAutoOff(key: String) async {
        guard tvAutoOffKey == key, let state = tvState, let item = tvItem, iHoldTVRemote,
              TV.isStandingBy(state: state, runtimeSeconds: item.runtime_seconds)
        else { return }
        tvAutoOffTask = nil
        tvAutoOffKey = nil
        await turnOffTV()
    }

    public func couchMemberNames() -> [String] {
        couchSeats.map { userName(forPubkeyHex: $0.member_pubkey) }
    }

    /// Latest remote_request from someone else, if I hold the remote.
    public var pendingRemoteRequest: NodeCouchChatLine? {
        guard iHoldTVRemote else { return nil }
        return couchChatLines.last {
            $0.kind == "remote_request" && $0.member_pubkey != myPubkeyHex
        }
    }

    private func hexData(_ hex: String) -> Data {
        (try? TinyWebHex.decode(hex)) ?? Data()
    }

    private func surfaceTVError(_ error: Error) {
        // The server's own plain words (e.g. "not the remote
        // holder") via FriendlyError; nothing raw or technical.
        tvNotice = FriendlyError.message(for: error)
    }

    /// Fetches TV + couch. Quiet in the UI on failure (a poll
    /// must never banner during playback) but never silent:
    /// failures are logged and last-good state is kept, so a
    /// box outage does not present stale state as fresh truth
    /// or an empty couch as real. The next poll retries.
    public func loadTV() async {
        guard let client = signedClient else { return }
        do {
            tvState = try await client.getTVState()
        } catch {
            Self.log.error("TV state fetch failed; keeping last known state: \(error.localizedDescription, privacy: .public)")
        }
        do {
            couchSeats = try await client.getCouch()
        } catch {
            Self.log.error("Couch fetch failed; keeping last known seats: \(error.localizedDescription, privacy: .public)")
        }
        reevaluateTVStandbyAutoOff()
    }

    public func loadCouchChat(reset: Bool = false) async {
        guard let client = signedClient, let session = tvState?.session_id, !session.isEmpty else { return }
        if reset { couchChatCursor = 0; couchChatLines = [] }
        // Same same-second loss as call signals: poll one second
        // behind the cursor and dedupe by message_id (already done).
        let lines: [NodeCouchChatLine]
        do {
            lines = try await client.getCouchChat(
                session: session, since: Calls.pollSince(forCursor: couchChatCursor))
        } catch {
            Self.log.error("Couch chat fetch failed: \(error.localizedDescription, privacy: .public)")
            return
        }
        for line in lines where !couchChatLines.contains(where: { $0.message_id == line.message_id }) {
            couchChatLines.append(line)
            if line.created_at > couchChatCursor { couchChatCursor = line.created_at }
        }
        couchChatLines.sort { $0.created_at < $1.created_at }
    }

    /// One publish of a TvState. Returns true on acceptance;
    /// a server refusal lands plainly in `tvNotice`.
    @discardableResult
    private func publishTVState(
        itemId: Data, status: String, positionSeconds: UInt64,
        remoteMember: Data, remoteDevice: Data, sessionId: Data,
        playbackRate: Double? = nil
    ) async -> Bool {
        await request(failing: surfaceTVError) { client in
            let identity = try activeIdentity()
            let now = UInt64(Date().timeIntervalSince1970)
            let rateParam: Double = {
                if let playbackRate { return playbackRate }
                if let tvState, !TV.isOff(tvState) { return tvState.playback_rate }
                return 0
            }()
            let bytes = try TV.buildTVStateEnvelope(
                itemId: itemId, status: status, positionSeconds: positionSeconds,
                stampedAt: now, remoteMemberPubkey: remoteMember,
                remoteDevicePubkey: remoteDevice, sessionId: sessionId,
                identity: identity, updatedAt: nextStamp(), playbackRate: rateParam
            )
            try await client.submitTVState(bytes)
            // Mirror locally at once; the next poll confirms.
            let record = try TV.state(inEnvelopeBytes: bytes)
            tvState = NodeTVState(
                item_id: record.itemId.twHex, status: record.status,
                position_seconds: record.positionSeconds,
                playback_rate: TV.playbackRateEffective(record.playbackRate),
                stamped_at: record.stampedAt,
                remote_member_pubkey: record.remoteMemberPubkey.twHex,
                remote_device_pubkey: record.remoteDevicePubkey.twHex,
                session_id: record.sessionId.twHex, updated_at: record.updatedAt,
                actor_member_pubkey: record.actorMemberPubkey.twHex,
                actor_device_pubkey: record.actorDevicePubkey.twHex,
                capabilities: tvState?.capabilities
            )
            if TV.isOff(tvState) { couchChatLines = []; couchChatCursor = 0 }
            reevaluateTVStandbyAutoOff()
        }
    }

    private func freshSessionId() -> Data {
        (try? SodiumKit.randomBytes(count: 16)) ?? Data((0..<16).map { _ in UInt8.random(in: 0...255) })
    }

    /// Where the TV should start `item` for the acting member:
    /// their saved resume position when a valid one exists, via
    /// the Watch data layer's exact helper (`Watch.resumePositionSeconds`
    /// over the loaded progress rows — no second resume rule).
    public func tvStartPositionSeconds(for item: NodeWatchItem) -> UInt64 {
        Watch.resumePositionSeconds(progress: watchProgress(for: item))
    }

    /// Turns the TV on with `item`, playing from my saved resume
    /// position for it (0 when none), fresh session, me as remote.
    /// Deliberate: only from a tap.
    public func turnOnTV(item: NodeWatchItem) async {
        guard let me = try? activeIdentity() else { tvNotice = "Not enrolled."; return }
        couchChatLines = []; couchChatCursor = 0
        await publishTVState(
            itemId: hexData(item.item_id), status: "playing", positionSeconds: tvStartPositionSeconds(for: item),
            remoteMember: me.member.publicKey, remoteDevice: me.device.publicKey,
            sessionId: freshSessionId()
        )
    }

    /// Turns the TV off (remote holder only; server enforces).
    /// The off record keeps the current holder's 32-byte remote
    /// keys (or our own when those are missing): the node rejects
    /// empty remote keys.
    public func turnOffTV() async {
        guard let state = tvState else { return }
        guard let me = try? activeIdentity() else { tvNotice = "Not enrolled."; return }
        let remote = TV.offRemoteKeys(state: state, identity: me)
        await publishTVState(
            itemId: Data(), status: "off", positionSeconds: 0,
            remoteMember: remote.member, remoteDevice: remote.device,
            sessionId: hexData(state.session_id)
        )
    }

    /// Play/pause for the remote holder, restamped at `position`.
    public func setTVPlaying(_ playing: Bool, positionSeconds: UInt64) async {
        guard let state = tvState, !TV.isOff(state) else { return }
        await publishTVState(
            itemId: hexData(state.item_id),
            status: playing ? "playing" : "paused", positionSeconds: positionSeconds,
            remoteMember: hexData(state.remote_member_pubkey),
            remoteDevice: hexData(state.remote_device_pubkey),
            sessionId: hexData(state.session_id)
        )
    }

    /// Seek for the remote holder; keeps the current status.
    public func seekTV(to positionSeconds: UInt64) async {
        guard let state = tvState, !TV.isOff(state) else { return }
        await publishTVState(
            itemId: hexData(state.item_id), status: state.status,
            positionSeconds: positionSeconds,
            remoteMember: hexData(state.remote_member_pubkey),
            remoteDevice: hexData(state.remote_device_pubkey),
            sessionId: hexData(state.session_id)
        )
    }

    /// Holder-only: set shared playback speed (TvState field 12).
    public func setTVPlaybackRate(_ rate: Double) async {
        guard let state = tvState, !TV.isOff(state) else { return }
        let effective = TV.playbackRateEffective(rate)
        guard effective != TV.playbackRateEffective(state.playback_rate) else { return }
        await publishTVState(
                itemId: hexData(state.item_id), status: state.status,
                positionSeconds: tvLivePosition(),
                remoteMember: hexData(state.remote_member_pubkey),
                remoteDevice: hexData(state.remote_device_pubkey),
                sessionId: hexData(state.session_id),
                playbackRate: effective
        )
    }

    /// Change what's on: new item, fresh session, playing from my
    /// saved resume position for it, me as remote (holder only;
    /// server enforces).
    public func changeTVItem(item: NodeWatchItem) async {
        guard let me = try? activeIdentity() else { tvNotice = "Not enrolled."; return }
        couchChatLines = []; couchChatCursor = 0
        await publishTVState(
            itemId: hexData(item.item_id), status: "playing", positionSeconds: tvStartPositionSeconds(for: item),
            remoteMember: me.member.publicKey, remoteDevice: me.device.publicKey,
            sessionId: freshSessionId()
        )
    }

    /// Hands the remote to a seated member (holder only).
    public func passTVRemote(toMemberHex memberHex: String) async {
        guard let state = tvState, !TV.isOff(state) else { return }
        let devices = await devices(forMemberHex: memberHex)
        guard let deviceHex = devices.first else {
            tvNotice = "Could not find \(userName(forPubkeyHex: memberHex))'s device."
            return
        }
        await publishTVState(
            itemId: hexData(state.item_id), status: state.status,
            positionSeconds: tvLivePosition(),
            remoteMember: hexData(memberHex),
            remoteDevice: hexData(deviceHex),
            sessionId: hexData(state.session_id)
        )
    }

    /// Asks to take the remote. Anyone may ask; parents will
    /// succeed, others get the server's plain refusal in
    /// `tvNotice` (shown once, briefly).
    public func takeTVRemote() async {
        guard let state = tvState, !TV.isOff(state),
              let me = try? activeIdentity() else { return }
        await publishTVState(
            itemId: hexData(state.item_id), status: state.status,
            positionSeconds: tvLivePosition(),
            remoteMember: me.member.publicKey, remoteDevice: me.device.publicKey,
            sessionId: hexData(state.session_id)
        )
    }

    /// Takes (or leaves) a couch seat for the current session.
    public func setCouchSeat(seated: Bool) async {
        guard let client = signedClient, let state = tvState, !state.session_id.isEmpty,
              let session = try? TinyWebHex.decode(state.session_id) else { return }
        do {
            let identity = try activeIdentity()
            let bytes = try TV.buildSeatEnvelope(
                sessionId: session, seated: seated, identity: identity, updatedAt: nextStamp()
            )
            try await client.submitSeat(bytes)
            if seated { await loadTV() }
        } catch {
            // Seats are presence, not playback: a missed beat is
            // retried by the heartbeat, never bannered.
            Self.log.error(
                "Could not update couch seat: \(FriendlyError.detail(for: error), privacy: .public)")
        }
    }

    /// Posts one couch-chat line ("text" or "remote_request").
    @discardableResult
    public func postCouchChat(kind: String, text: String) async -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard kind == "remote_request" || !trimmed.isEmpty else { return false }
        guard let state = tvState, !state.session_id.isEmpty else {
            tvNotice = "Nothing is on the TV right now."
            return false
        }
        return await request(failing: surfaceTVError) { client in
            let session = try TinyWebHex.decode(state.session_id)
            let identity = try activeIdentity()
            let messageId = (try? SodiumKit.randomBytes(count: 16)) ?? Data((0..<16).map { _ in UInt8.random(in: 0...255) })
            let bytes = try TV.buildChatEnvelope(
                sessionId: session, messageId: messageId, kind: kind,
                text: kind == "remote_request" ? "" : trimmed,
                identity: identity, createdAt: nextStamp()
            )
            try await client.submitChatLine(bytes)
            await loadCouchChat()
        }
    }

    public func askForTVRemote() async { await postCouchChat(kind: "remote_request", text: "") }
    @discardableResult
    public func sendCouchChat(text: String) async -> Bool { await postCouchChat(kind: "text", text: text) }
}

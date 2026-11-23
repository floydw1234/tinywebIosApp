import Foundation

/// One season of one show on the Watch shelf.
public struct WatchSeasonGroup: Equatable {
    public var season: Int
    public var episodes: [NodeWatchItem]

    public init(season: Int, episodes: [NodeWatchItem]) {
        self.season = season
        self.episodes = episodes
    }
}

/// One show on the Watch shelf, grouped by season.
public struct WatchShowGroup: Equatable, Identifiable {
    public var showTitle: String
    public var seasons: [WatchSeasonGroup]

    public var id: String { showTitle }

    public init(showTitle: String, seasons: [WatchSeasonGroup]) {
        self.showTitle = showTitle
        self.seasons = seasons
    }

    public var episodes: [NodeWatchItem] { seasons.flatMap(\.episodes) }
}

/// Monotonic stamps for every signed record this device
/// publishes whose version is its timestamp (WatchProgress
/// `updated_at`, TvState/CouchSeat `updated_at`, CouchChat
/// `created_at`). The node rejects a submission whose stamp is
/// not strictly newer than the stored row — including a
/// different value stamped with the same second — and saves
/// routinely land in the same second. Every stamp from one
/// stamper is strictly greater than the previous one:
/// `next = max(now, lastUsed + 1)`, even when the wall clock
/// stands still or goes backwards. One shared instance per
/// device keeps stamps increasing across record types.
public struct MonotonicStamper {
    private var lastUsed: UInt64

    public init(lastUsed: UInt64 = 0) {
        self.lastUsed = lastUsed
    }

    /// The next stamp: `now` when it is ahead of every stamp
    /// already handed out, else one past the last stamp.
    public mutating func next(now: UInt64) -> UInt64 {
        let afterLast = lastUsed == UInt64.max ? UInt64.max : lastUsed + 1
        let stamp = max(now, afterLast)
        lastUsed = stamp
        return stamp
    }
}

/// The original WatchProgress name, kept for existing callers.
public typealias WatchProgressStamper = MonotonicStamper

/// Watch shelf derivation + progress-record construction.
/// Mirrors `Locations`: the WatchProgress record is signed by
/// the DEVICE key over TWPROG and carried in the clear
/// (content type 167).
public enum Watch {
    /// Playback at or past this fraction counts as watched.
    public static let watchedFraction: Double = 0.9

    /// Empty-shelf copy. Putting videos on the box is web only;
    /// this app only browses and plays what is already there.
    public static let emptyShelfMessage =
        "Movies and shows put on the family box from its web page will appear here."

    // MARK: Shelf grouping

    /// Movies on the shelf, in title order (item id breaks ties).
    public static func movies(items: [NodeWatchItem]) -> [NodeWatchItem] {
        items.filter { $0.kind == "movie" }.sorted(by: titleOrder)
    }

    /// Episodes grouped by show, then season. Shows in title
    /// order; seasons ascending; episodes by episode number,
    /// then title. Episodes with an empty show title group
    /// under their own title's show name if present, else "".
    public static func shows(items: [NodeWatchItem]) -> [WatchShowGroup] {
        let episodes = items.filter { $0.kind == "episode" }
        let byShow = Dictionary(grouping: episodes) { $0.show_title }
        return byShow.keys.sorted(by: titleOrderStrings).map { show in
            let showEpisodes = byShow[show] ?? []
            let bySeason = Dictionary(grouping: showEpisodes) { $0.season }
            let seasons = bySeason.keys.sorted().map { season in
                WatchSeasonGroup(
                    season: season,
                    episodes: (bySeason[season] ?? []).sorted {
                        if $0.episode != $1.episode { return $0.episode < $1.episode }
                        return titleOrder($0, $1)
                    }
                )
            }
            return WatchShowGroup(showTitle: show, seasons: seasons)
        }
    }

    private static func titleOrder(_ a: NodeWatchItem, _ b: NodeWatchItem) -> Bool {
        let byTitle = a.title.localizedCaseInsensitiveCompare(b.title)
        if byTitle != .orderedSame { return byTitle == .orderedAscending }
        return a.item_id < b.item_id
    }

    private static func titleOrderStrings(_ a: String, _ b: String) -> Bool {
        let order = a.localizedCaseInsensitiveCompare(b)
        if order != .orderedSame { return order == .orderedAscending }
        return a < b
    }

    // MARK: Continue watching

    /// Items this member started but has not finished:
    /// a progress row with watched == false and
    /// position_seconds > 0. Most recently updated first
    /// (item id breaks ties). Items with no matching item
    /// (or no progress row) never appear.
    public static func continueWatching(
        items: [NodeWatchItem], progress: [NodeWatchProgress]
    ) -> [(item: NodeWatchItem, progress: NodeWatchProgress)] {
        let byId = Dictionary(items.map { ($0.item_id, $0) }, uniquingKeysWith: { first, _ in first })
        return progress
            .filter { !$0.watched && $0.position_seconds > 0 }
            .compactMap { row in byId[row.item_id].map { (item: $0, progress: row) } }
            .sorted {
                if $0.progress.updated_at != $1.progress.updated_at {
                    return $0.progress.updated_at > $1.progress.updated_at
                }
                return $0.item.item_id < $1.item.item_id
            }
    }

    /// The caller's progress row for one item, if any.
    public static func progress(
        forItemId itemId: String, in progress: [NodeWatchProgress]
    ) -> NodeWatchProgress? {
        progress.first { $0.item_id == itemId }
    }

    /// Where playback should start for one progress row:
    /// the saved position when one exists and the item is
    /// not marked watched, else 0 (the beginning).
    public static func resumePositionSeconds(progress: NodeWatchProgress?) -> UInt64 {
        guard let progress, !progress.watched, progress.position_seconds > 0 else { return 0 }
        return progress.position_seconds
    }

    /// Progress-bar fraction in [0, 1]; 0 when the runtime is
    /// unknown or the position is not positive.
    public static func progressFraction(item: NodeWatchItem, progress: NodeWatchProgress?) -> Double {
        guard let progress, item.runtime_seconds > 0, progress.position_seconds > 0 else { return 0 }
        return min(Double(progress.position_seconds) / Double(item.runtime_seconds), 1)
    }

    /// Watched at ~90%: of `runtimeSeconds` when known, else
    /// of the player's duration when that is known.
    public static func isWatched(
        positionSeconds: UInt64, runtimeSeconds: UInt64, playerDurationSeconds: Double? = nil
    ) -> Bool {
        if runtimeSeconds > 0 {
            return Double(positionSeconds) >= watchedFraction * Double(runtimeSeconds)
        }
        guard let playerDurationSeconds, playerDurationSeconds.isFinite, playerDurationSeconds > 0 else {
            return false
        }
        return Double(positionSeconds) >= watchedFraction * playerDurationSeconds
    }

    // MARK: Record + envelope

    /// Builds the signed progress envelope for POST
    /// /content/submit, exactly like the location envelope:
    /// header v1, schema 1, timestamp = updated_at, sender =
    /// device pubkey, zero nonce, device key as ephemeral.
    public static func buildProgressEnvelope(
        itemId: Data,
        positionSeconds: UInt64,
        watched: Bool,
        identity: TinyWebIdentity,
        now: UInt64 = UInt64(Date().timeIntervalSince1970)
    ) throws -> Data {
        var record = WatchProgress(
            itemId: itemId,
            positionSeconds: positionSeconds,
            watched: watched,
            updatedAt: now,
            actorMemberPubkey: identity.member.publicKey,
            actorDevicePubkey: identity.device.publicKey
        )
        record.signature = try SodiumKit.signDetached(
            message: try Digests.watchProgressDigest(progress: record),
            secretKey: identity.device.secretKey
        )
        let payload = record.encoded()
        let header = EnvelopeHeader(
            version: 1,
            contentType: TinyWebContentType.watchProgress,
            schemaVersion: 1,
            timestamp: record.updatedAt,
            senderPubkey: identity.device.publicKey,
            recipientsPubkey: [],
            groupId: nil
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

    /// Convenience over a hex item id (16 bytes).
    public static func buildProgressEnvelope(
        itemIdHex: String,
        positionSeconds: UInt64,
        watched: Bool,
        identity: TinyWebIdentity,
        now: UInt64 = UInt64(Date().timeIntervalSince1970)
    ) throws -> Data {
        try buildProgressEnvelope(
            itemId: TinyWebHex.decode(itemIdHex),
            positionSeconds: positionSeconds,
            watched: watched,
            identity: identity,
            now: now
        )
    }

    /// The record inside a progress envelope built locally.
    public static func progress(inEnvelopeBytes bytes: Data) throws -> WatchProgress {
        try WatchProgress(decoding: Envelope(decoding: bytes).payloadCiphertext)
    }
}

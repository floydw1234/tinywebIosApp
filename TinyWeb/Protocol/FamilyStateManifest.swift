import Foundation

/// The one declared list of what a family stores on this phone
/// beyond its record: owner-keyed names for game secrets, blob
/// caches, TURN slots and the backup temp file, plus the single
/// eraser for a removed family's durable keys. No call site keeps
/// its own list.
///
/// What a family has in memory needs no list: it lives on that
/// family's own `AppModel`, which `PhoneModel` drops when the family
/// is forgotten and leaves alone when another comes on screen.
///
/// Durable per-family stores: the `FamilyRecord` itself belongs to
/// `FamilyStore` (the single writer; forget drops the record
/// through the existing `removeFamily`). Game secrets (Crazy Eights
/// salt; battleship salt+fleet) live in `UserDefaults` under
/// owner-keyed `v1` names built here. Already-scoped keys gain the
/// missing erase: photo-seen marker (`PhotoWallSeenStore`), house
/// last-entered badges (`HouseBadgeStore` prefix), missed-call marks
/// (`MissedCallStore` prefix), announcement dismiss, and parent
/// invite keys. Legacy global `eights.salt.<gameId>` /
/// `battleship.salt./fleet.<gameId>` keys are adopted one-way on
/// first read by the owning family (copied to the owner-keyed name,
/// legacy key deleted; a superseded legacy key is also deleted when
/// the owner-keyed value already exists) so committed in-flight
/// games keep their secret; writes only ever use the owner-keyed
/// format. Unadopted legacy keys have no owner and are not erased
/// on forget.
public enum FamilyStateManifest {

    /// How far a family's notices were read on this phone. Its
    /// neighborhoods' come from the family's box too.
    public static func noticesSeenKey(familyId: String) -> String {
        "notices.seen.v1.\(familyId)"
    }

    /// Something happened in this family since it was last on screen.
    static func newsWaitingKey(familyId: String) -> String {
        "notices.waiting.v1.\(familyId)"
    }

    // MARK: Game secrets (Crazy Eights salt; battleship salt+fleet)

    /// Owner-keyed Crazy Eights salt key. Game ids are lowercase hex
    /// (FoldedGame normalizes); family id is verbatim, matching the
    /// existing `photos.seen.v1.` precedent.
    public static func crazySaltKey(familyId: String, gameIdHex: String) -> String {
        "eights.salt.v1.\(familyId).\(gameIdHex.lowercased())"
    }

    /// Pre-manifest global Crazy Eights salt key (adoption read only).
    public static func legacyCrazySaltKey(gameIdHex: String) -> String {
        "eights.salt.\(gameIdHex.lowercased())"
    }

    /// Owner-keyed battleship salt key.
    public static func battleshipSaltKey(familyId: String, gameIdHex: String) -> String {
        "battleship.salt.v1.\(familyId).\(gameIdHex.lowercased())"
    }

    /// Owner-keyed battleship fleet key.
    public static func battleshipFleetKey(familyId: String, gameIdHex: String) -> String {
        "battleship.fleet.v1.\(familyId).\(gameIdHex.lowercased())"
    }

    /// Pre-manifest global battleship keys (adoption read only).
    public static func legacyBattleshipSaltKey(gameIdHex: String) -> String {
        "battleship.salt.\(gameIdHex.lowercased())"
    }

    public static func legacyBattleshipFleetKey(gameIdHex: String) -> String {
        "battleship.fleet.\(gameIdHex.lowercased())"
    }

    /// The value under [namespacedKey], adopting a pre-manifest
    /// [legacyKey] value on first read: copied to the owner-keyed
    /// name and the legacy key deleted, so the secret keeps exactly
    /// one home. When the owner-keyed value already exists, a
    /// superseded legacy key is deleted too. Null when neither key
    /// holds a value (fail-closed, exactly as the old readers).
    public static func namespacedOrAdoptLegacy(
        defaults: UserDefaults,
        namespacedKey: String,
        legacyKey: String
    ) -> String? {
        // Delete any superseded legacy key first so it can never be
        // adopted by a different family later; the owner-keyed value
        // (if any) is authoritative either way.
        let namespaced = defaults.string(forKey: namespacedKey)
        let legacy = defaults.string(forKey: legacyKey)
        if let namespaced {
            if legacy != nil { defaults.removeObject(forKey: legacyKey) }
            return namespaced
        }
        guard let legacy else { return nil }
        defaults.set(legacy, forKey: namespacedKey)
        defaults.removeObject(forKey: legacyKey)
        return legacy
    }

    /// Keys in [keys] owned by [familyId] under the v1 secret prefixes.
    public static func gameSecretKeysForFamily<S: Collection>(
        keys: S, familyId: String
    ) -> [String] where S.Element == String {
        keys.filter { key in
            key.hasPrefix("eights.salt.v1.\(familyId).")
                || key.hasPrefix("battleship.salt.v1.\(familyId).")
                || key.hasPrefix("battleship.fleet.v1.\(familyId).")
        }
    }

    // MARK: Parent invite keys

    /// Parent-invite persistence key for one family key + suffix
    /// (`id` / `createdAt`). The family key is the active family id,
    /// or the box URL when no family exists yet (AppModel owns that
    /// resolution; the format lives here, once).
    public static func parentInviteKey(familyKey: String, suffix: String) -> String {
        "parentInvite.v1.\(familyKey).\(suffix)"
    }

    /// Erases the persisted parent invite scoped to [familyId].
    public static func eraseParentInviteKeys(defaults: UserDefaults, familyId: String) {
        defaults.removeObject(forKey: parentInviteKey(familyKey: familyId, suffix: "id"))
        defaults.removeObject(
            forKey: parentInviteKey(familyKey: familyId, suffix: "createdAt"))
    }

    // MARK: Blob-image caches (poster / wall-photo bytes, device lists)

    /// Owner-keyed cache entry key: `<familyId>:<id>`. Ids are
    /// lowercased hex (blob ids, member pubkeys); family id verbatim.
    public static func blobCacheKey(familyId: String, blobId: String) -> String {
        "\(familyId):\(blobId.lowercased())"
    }

    /// Family id of a [blobCacheKey] key, or nil for legacy unkeyed
    /// entries (unreachable: reads only resolve owner-keyed names).
    public static func familyIdOfBlobCacheKey(_ key: String) -> String? {
        guard let colon = key.firstIndex(of: ":") else { return nil }
        let familyId = key[..<colon]
        return familyId.isEmpty ? nil : String(familyId)
    }

    /// Blob id of a [blobCacheKey] key, or nil for legacy keys.
    public static func blobIdOfBlobCacheKey(_ key: String) -> String? {
        guard let colon = key.firstIndex(of: ":") else { return nil }
        let blobId = key[key.index(after: colon)...]
        return blobId.isEmpty ? nil : String(blobId)
    }

    /// Removes exactly [familyId]'s entries from an owner-keyed
    /// cache. Legacy unkeyed entries have no owner, are unreachable
    /// by reads, and are left in place (they die with the process).
    public static func eraseBlobCacheEntries<V>(
        cache: inout [String: V], familyId: String
    ) {
        cache = cache.filter { familyIdOfBlobCacheKey($0.key) != familyId }
    }

    // MARK: Backup temp file

    /// The one pending-backup-save scratch file (fixed name, fixed
    /// home under the temporary directory). It holds one family's
    /// backup material, so the projection reset deletes it whenever
    /// the active family changes.
    public static let backupTempFileName = "tinyweb-backup.json"

    public static func backupTempFileURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent(backupTempFileName)
    }

    public static func deleteBackupTempFile() {
        try? FileManager.default.removeItem(at: backupTempFileURL())
    }

    // MARK: Neighborhood bookkeeping scope

    /// Prefix of every neighborhood scope key of one family.
    static func neighborhoodScopePrefix(familyId: String) -> String {
        "\(familyId).hood."
    }

    /// Stands in for the family id in the badge, photo-seen and
    /// announcement-dismiss stores of one of its neighborhoods.
    public static func neighborhoodScopeKey(
        familyId: String, hoodBaseURLString: String
    ) -> String {
        neighborhoodScopePrefix(familyId: familyId) + hoodBaseURLString
    }

    /// Whether this family's voice-lobby tip has done its job.
    public static func joinedLobbyKey(familyId: String) -> String {
        "hasJoinedLobbyOnce.\(familyId)"
    }

    // MARK: Erasing one family's durable state (forget)

    /// Erases exactly [familyId]'s durable manifest state from
    /// [defaults]: v1 game secrets, photo-seen marker, house
    /// last-entered badges, missed-call marks, announcement dismiss,
    /// location-sharing choice, voice-lobby tip, how far notices were
    /// read, and persisted parent invite. The `FamilyRecord` itself is
    /// erased by `FamilyStore.removeFamily` (its single writer);
    /// in-memory TURN/blob entries are erased by the caller through
    /// [TurnCaches] / [eraseBlobCacheEntries]. Unadopted legacy
    /// secrets are kept.
    public static func eraseFamilyDurableState(defaults: UserDefaults, familyId: String) {
        // Snapshot the key list first: `dictionaryRepresentation`
        // is a copy, so removing while iterating it is safe.
        let allKeys = Array(defaults.dictionaryRepresentation().keys)
        for key in gameSecretKeysForFamily(keys: allKeys, familyId: familyId) {
            defaults.removeObject(forKey: key)
        }
        defaults.removeObject(
            forKey: PhotoWallSeenStore(defaults: defaults).key(familyId: familyId))
        defaults.removeObject(
            forKey: AnnouncementDismissStore(defaults: defaults).key(familyId: familyId))
        defaults.removeObject(forKey: joinedLobbyKey(familyId: familyId))
        defaults.removeObject(forKey: noticesSeenKey(familyId: familyId))
        defaults.removeObject(forKey: newsWaitingKey(familyId: familyId))
        let badgePrefix = HouseBadgeStore(defaults: defaults).keyPrefix(familyId: familyId)
        let missedPrefix = MissedCallStore(defaults: defaults).keyPrefix(familyId: familyId)
        // Badge keys of its neighborhoods already share the family's
        // badge prefix; the two single-key stores need their own.
        let hoodScope = neighborhoodScopePrefix(familyId: familyId)
        let hoodPhotoPrefix = PhotoWallSeenStore(defaults: defaults).key(familyId: hoodScope)
        let hoodAnnouncementPrefix = AnnouncementDismissStore(defaults: defaults).key(familyId: hoodScope)
        let locationPrefix = LocationSharingStore(defaults: defaults).keyPrefix(familyId: familyId)
        for key in allKeys where key.hasPrefix(badgePrefix) || key.hasPrefix(missedPrefix)
            || key.hasPrefix(locationPrefix)
            || key.hasPrefix(hoodPhotoPrefix) || key.hasPrefix(hoodAnnouncementPrefix) {
            defaults.removeObject(forKey: key)
        }
        eraseParentInviteKeys(defaults: defaults, familyId: familyId)
    }

    // MARK: TURN caches

    /// TURN credentials cached per family id. The
    /// `TurnCredentialsResolver` keeps its TTL rules; ownership
    /// lives here so one family's credentials can never be served
    /// to another family's call setup. A nil family id (no active
    /// family) resolves to a dedicated slot that no signed client
    /// can populate.
    public final class TurnCaches {
        private var byFamily: [String: TurnCredentialsResolver] = [:]
        private let lock = NSLock()

        public init() {}

        public func cacheFor(familyId: String?) -> TurnCredentialsResolver {
            let key = familyId ?? ""
            lock.lock(); defer { lock.unlock() }
            if let existing = byFamily[key] { return existing }
            let created = TurnCredentialsResolver()
            byFamily[key] = created
            return created
        }

        public func eraseFamily(_ familyId: String) {
            lock.lock(); defer { lock.unlock() }
            byFamily.removeValue(forKey: familyId)
        }
    }
}

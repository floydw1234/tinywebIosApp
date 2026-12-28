import Foundation

/// Where a family's dataset lives: `home` is the family's own
/// box, `hosted` means this family's dataset lives on another
/// family's box, and `clan` is a clan record (arrives with clan
/// spaces). Nothing creates `hosted`/`clan` records yet — the
/// field exists so those records need no storage migration later.
public enum FamilyKind: String, Codable, Equatable {
    case home, hosted, clan
}

/// One family this phone belongs to: its box, its enrollment
/// bookkeeping, and this phone's keys *in that family*. Each
/// family gets its own fresh member/device keys when it is set
/// up or joined — certificates are per-household, so one
/// family's keys never sign for another.
public struct FamilyRecord: Codable, Equatable, Identifiable {
    public var id: String
    /// The family box base URL, exactly as the scanned code
    /// carried it (for example `https://box.example/api`).
    public var nodeURLString: String
    public var meta: EnrollmentMeta
    /// This phone's member seed in this family (32 bytes).
    public var memberSeed: Data?
    /// This phone's device seed in this family (32 bytes).
    public var deviceSeed: Data?
    public var kind: FamilyKind
    /// Node-side household name from `GET /household/config`
    /// (`household_name`), cached when that family's config is
    /// fetched so the switcher can name every family, not only
    /// the active one. Nil until the box names the household.
    public var householdName: String?
    /// This phone's membership kind in this family as the box
    /// last reported it (`membership_kind`: `resident`/`helper`),
    /// cached when roles load. Nil until roles are known.
    public var myMembershipKind: String?
    /// Neighborhoods this family belongs to (hood datasets on its
    /// box). Never modeled as separate family records.
    public var neighborhoodMemberships: [NeighborhoodMembership] = []
    /// Where this family's box last said it is; nil until it has.
    public var boxPlaces: BoxPlaces?

    public init(
        id: String = UUID().uuidString,
        nodeURLString: String,
        meta: EnrollmentMeta,
        memberSeed: Data? = nil,
        deviceSeed: Data? = nil,
        kind: FamilyKind = .home,
        householdName: String? = nil,
        myMembershipKind: String? = nil,
        neighborhoodMemberships: [NeighborhoodMembership] = []
    ) {
        self.id = id
        self.nodeURLString = nodeURLString
        self.meta = meta
        self.memberSeed = memberSeed
        self.deviceSeed = deviceSeed
        self.kind = kind
        self.householdName = householdName
        self.myMembershipKind = myMembershipKind
        self.neighborhoodMemberships = neighborhoodMemberships
    }

    private enum CodingKeys: String, CodingKey {
        case id, nodeURLString, meta, memberSeed, deviceSeed, kind
        case householdName, myMembershipKind, neighborhoodMemberships, boxPlaces
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        nodeURLString = try container.decode(String.self, forKey: .nodeURLString)
        meta = try container.decode(EnrollmentMeta.self, forKey: .meta)
        memberSeed = try container.decodeIfPresent(Data.self, forKey: .memberSeed)
        deviceSeed = try container.decodeIfPresent(Data.self, forKey: .deviceSeed)
        kind = try container.decodeIfPresent(FamilyKind.self, forKey: .kind) ?? .home
        householdName = try container.decodeIfPresent(String.self, forKey: .householdName)
        myMembershipKind = try container.decodeIfPresent(String.self, forKey: .myMembershipKind)
        neighborhoodMemberships = try container.decodeIfPresent(
            [NeighborhoodMembership].self, forKey: .neighborhoodMemberships) ?? []
        // Learned again from the box if it can't be read.
        boxPlaces = try? container.decodeIfPresent(BoxPlaces.self, forKey: .boxPlaces)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(nodeURLString, forKey: .nodeURLString)
        try container.encode(meta, forKey: .meta)
        try container.encodeIfPresent(memberSeed, forKey: .memberSeed)
        try container.encodeIfPresent(deviceSeed, forKey: .deviceSeed)
        try container.encode(kind, forKey: .kind)
        try container.encodeIfPresent(householdName, forKey: .householdName)
        try container.encodeIfPresent(myMembershipKind, forKey: .myMembershipKind)
        if !neighborhoodMemberships.isEmpty {
            try container.encode(neighborhoodMemberships, forKey: .neighborhoodMemberships)
        }
        try container.encodeIfPresent(boxPlaces, forKey: .boxPlaces)
    }

    /// This record once its box is at `to`, where it showed the certificate
    /// `pin`; its neighborhoods live on the same box and go with it.
    func moved(to: String, pin: String) -> FamilyRecord {
        var record = self
        record.nodeURLString = to + BoxBase.dataset(nodeURLString)
        record.meta.tlsCertSha256 = pin
        for index in record.neighborhoodMemberships.indices {
            let hood = record.neighborhoodMemberships[index].hoodBaseURLString
            record.neighborhoodMemberships[index].hoodBaseURLString = to + BoxBase.dataset(hood)
        }
        return record
    }

    /// This family's box URL, or `nil` when the stored string is
    /// blank/malformed — the unconfigured state. Never invents a
    /// host (CB-7): callers refuse wire/push visibly until a scan
    /// names this family's own box. Validation is the shared
    /// `EntryCode.validatedNodeURL` rule.
    public var nodeURL: URL? {
        EntryCode.validatedNodeURL(nodeURLString)
    }

    /// List label: this family's box + your display name in it.
    public var label: String { "\(nodeURLString) · \(meta.displayName)" }

    public var kindCaption: String? {
        switch kind {
        case .home: return nil
        case .hosted: return "Hosted family"
        case .clan: return "Clan"
        }
    }

    /// The dataset name when the node address is a hosted base
    /// (`<box URL>/d/<name>`), else nil. The name is one path
    /// segment after a `d` segment, exactly as the box routes it.
    public var hostedDatasetName: String? {
        Self.hostedDatasetName(forNodeURLString: nodeURLString)
    }

    public static func hostedDatasetName(forNodeURLString value: String) -> String? {
        guard let url = URL(string: value) else { return nil }
        return hostedDatasetName(forNodeURL: url)
    }

    public static func hostedDatasetName(forNodeURL url: URL) -> String? {
        let segments = url.pathComponents.filter { $0 != "/" && !$0.isEmpty }
        guard segments.count >= 2 else { return nil }
        for index in segments.indices.dropLast() where segments[index] == "d" {
            let name = segments[index + 1]
            if !name.isEmpty { return name }
        }
        return nil
    }

    /// Kind implied by a node address: a `/d/<name>` hosted base
    /// is a hosted family; anything else is a home family. Clan
    /// records are never inferred from an address.
    public static func kind(forNodeURL url: URL) -> FamilyKind {
        hostedDatasetName(forNodeURL: url) != nil ? .hosted : .home
    }

    /// Title for the switcher and Settings: the node-side
    /// household name when known, else your display name there.
    public var householdDisplayName: String {
        if let householdName {
            let trimmed = householdName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return meta.displayName
    }

    /// True for a clan (neighborhood) record. Clan records are
    /// reached exactly like home records — switch to the record
    /// and every loader talks to its node base — but the House
    /// re-aims at the clan dataset (see `NeighborhoodPolicy`).
    public var isClan: Bool { kind == .clan }

    /// True when the box last reported this phone as a helper
    /// in this family.
    public var isHelperMembership: Bool {
        myMembershipKind?.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() == "helper"
    }

    /// Plain caption for a helper membership, else nil.
    public var membershipCaption: String? {
        if isPending { return "Waiting to be let in" }
        return isHelperMembership ? "You help run this family" : nil
    }

    public var isEnrolled: Bool { meta.phase == .enrolled }
    public var isPending: Bool { meta.phase == .pending }
}

/// The persisted form of the whole store: every family plus
/// which one is on screen. `legacyFamilyId` names the record
/// created by migrating the old single enrollment, whose seeds
/// and meta still live in (and mirror to) the legacy accounts
/// so the migration moves nothing.
public struct FamilyPersistedState: Codable, Equatable {
    public var families: [FamilyRecord] = []
    public var activeFamilyId: String? = nil
    public var legacyFamilyId: String? = nil

    public init(
        families: [FamilyRecord] = [],
        activeFamilyId: String? = nil,
        legacyFamilyId: String? = nil
    ) {
        self.families = families
        self.activeFamilyId = activeFamilyId
        self.legacyFamilyId = legacyFamilyId
    }
}

/// Raw persistence for `FamilyPersistedState`. The production
/// implementation is the Keychain; tests use memory.
public protocol FamilyPersisting {
    func loadState() throws -> FamilyPersistedState?
    func saveState(_ state: FamilyPersistedState) throws
    /// Deletes the persisted record. The explicit erase path for a
    /// record that could not be opened; never called on a healthy
    /// open by any automatic flow.
    func eraseState() throws
}

public enum FamilyStoreError: Error, Equatable {
    case unknownFamily(String)
    case malformedState
}

/// The persisted family store is present but cannot be opened or
/// parsed. This is fatal, never an empty store: the caller must show
/// `blockingMessage` and must not write over the unreadable record or
/// act on an assumed identity. Technical detail stays in
/// `causeDescription` for logs only. Mirrors the Android slice's
/// `FamilyStoreOpenException` (shim-familystore-fatal-visible).
public struct FamilyStoreOpenException: Error, Equatable {
    public static let blockingMessage =
        "TinyWeb can't open the saved families on this phone. Nothing was erased. "
        + "Try again — if this keeps showing, erase the saved families and join again."

    /// Technical detail for log lines only; never shown.
    public let causeDescription: String

    public init(causeDescription: String) {
        self.causeDescription = causeDescription
    }

    public init(cause: Error) {
        self.causeDescription = "\(cause)"
    }
}

extension FamilyStoreOpenException: LocalizedError {
    public var errorDescription: String? { Self.blockingMessage }
}

/// Keychain persistence: one JSON item holding every family
/// (seeds included — the Keychain already held the single
/// enrollment's seeds the same way). The legacy single-enrollment
/// accounts are left in place and mirrored, never deleted.
public struct KeychainFamilyPersisting: FamilyPersisting {
    public static let familiesAccount = "families-v1"

    public init() {}

    public func loadState() throws -> FamilyPersistedState? {
        guard let data = try KeychainStore.load(account: Self.familiesAccount) else {
            return nil
        }
        return try JSONDecoder().decode(FamilyPersistedState.self, from: data)
    }

    public func saveState(_ state: FamilyPersistedState) throws {
        // Sorted keys, so the persisted bytes are a deterministic
        // function of the state: JSONEncoder's default key order is
        // not stable between encodes, which made stored bytes
        // impossible to compare meaningfully. Decoding is
        // order-agnostic, so existing blobs load exactly as before.
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(state)
        try KeychainStore.save(data: data, account: Self.familiesAccount)
    }

    public func eraseState() throws {
        try KeychainStore.delete(account: Self.familiesAccount)
    }
}

/// In-memory persistence for unit tests (no Keychain).
public final class InMemoryFamilyPersisting: FamilyPersisting {
    private var state: FamilyPersistedState?
    private let lock = NSLock()

    public init() {}

    public func loadState() throws -> FamilyPersistedState? {
        lock.lock(); defer { lock.unlock() }
        return state
    }

    public func saveState(_ newState: FamilyPersistedState) throws {
        lock.lock(); defer { lock.unlock() }
        state = newState
    }

    public func eraseState() throws {
        lock.lock(); defer { lock.unlock() }
        state = nil
    }
}

/// Every family on this phone plus the active one. Replaces
/// the old single-record store: an `EnrollmentManager` is
/// simply constructed per family over `store(for:)` (below),
/// which reads and writes that family's slice of this store,
/// so all enrollment logic stays single-family.
///
/// Migration: on first load, an existing single enrollment in
/// the legacy store becomes record #1 — same seeds, same meta,
/// active — and its scoped store keeps mirroring the legacy
/// accounts, so nobody re-enrolls and nothing moves.
public final class FamilyStore {
    private let persisting: FamilyPersisting
    private let legacyStore: EnrollmentStoring?
    private let lock = NSLock()
    private var state: FamilyPersistedState
    private var didMigrate = false
    private var storedOpenFailure: FamilyStoreOpenException?

    /// Non-nil only on a failed-open instance (see `failedOpen`):
    /// the persisted record could not be opened, reads see no
    /// families, and every write throws the stored
    /// `FamilyStoreOpenException` until `reopen()` succeeds or the
    /// record is explicitly erased with `eraseAll()`.
    public var openFailure: FamilyStoreOpenException? {
        lock.lock(); defer { lock.unlock() }
        return storedOpenFailure
    }

    /// Opens the persisted store. Absent store (the persisting
    /// layer returns nil — fresh install) loads as an empty family
    /// list. A present-but-unreadable store — any persisting throw:
    /// Keychain failure other than not-found, or a JSON decode
    /// failure with no record dropped — throws
    /// `FamilyStoreOpenException`; no empty substitute is produced.
    public init(
        persisting: FamilyPersisting = KeychainFamilyPersisting(),
        legacyStore: EnrollmentStoring? = nil
    ) throws {
        self.persisting = persisting
        self.legacyStore = legacyStore
        self.storedOpenFailure = nil
        do {
            self.state = try persisting.loadState() ?? FamilyPersistedState()
        } catch let failure as FamilyStoreOpenException {
            throw failure
        } catch {
            throw FamilyStoreOpenException(cause: error)
        }
    }

    private init(
        persisting: FamilyPersisting,
        legacyStore: EnrollmentStoring?,
        state: FamilyPersistedState,
        openFailure: FamilyStoreOpenException?
    ) {
        self.persisting = persisting
        self.legacyStore = legacyStore
        self.state = state
        self.storedOpenFailure = openFailure
    }

    /// A store whose persisted record could not be opened: it keeps
    /// the real persisting layer (so `reopen()` can succeed later)
    /// but refuses every write until then. App-level construction
    /// converts a throwing `init` into this so the app model can
    /// hold the instance behind its blocking gate — it never acts
    /// as a usable empty store.
    static func failedOpen(
        persisting: FamilyPersisting,
        legacyStore: EnrollmentStoring?,
        failure: FamilyStoreOpenException
    ) -> FamilyStore {
        FamilyStore(
            persisting: persisting, legacyStore: legacyStore,
            state: FamilyPersistedState(), openFailure: failure)
    }

    /// Marks this instance failed-open (used when migration at
    /// construction time proves the legacy record unreadable): any
    /// in-memory state is dropped so no assumed identity remains.
    func enterFailedOpen(_ failure: FamilyStoreOpenException) {
        lock.lock(); defer { lock.unlock() }
        state = FamilyPersistedState()
        storedOpenFailure = failure
        didMigrate = false
    }

    /// Re-reads the persisted record after a failed open (the
    /// blocking screen's Retry). Success replaces the state and
    /// clears the failure; failure stays failed-open and rethrows
    /// the open exception. A no-op on a healthy store.
    public func reopen() throws {
        lock.lock(); defer { lock.unlock() }
        guard storedOpenFailure != nil else { return }
        let loaded: FamilyPersistedState?
        do {
            loaded = try persisting.loadState()
        } catch let failure as FamilyStoreOpenException {
            storedOpenFailure = failure
            throw failure
        } catch {
            let failure = FamilyStoreOpenException(cause: error)
            storedOpenFailure = failure
            throw failure
        }
        state = loaded ?? FamilyPersistedState()
        storedOpenFailure = nil
        didMigrate = false
    }

    /// Deletes the persisted record at its owner and resets to the
    /// absent (fresh-install) state. This is the only path that
    /// discards an unreadable record; callers invoke it only from
    /// the explicit erase action behind the blocking gate.
    public func eraseAll() throws {
        lock.lock(); defer { lock.unlock() }
        try persisting.eraseState()
        state = FamilyPersistedState()
        storedOpenFailure = nil
        didMigrate = false
    }

    /// Production store: Keychain families + Keychain legacy.
    public convenience init() throws {
        try self.init(
            persisting: KeychainFamilyPersisting(),
            legacyStore: KeychainEnrollmentStore()
        )
    }

    /// In-memory store for tests and explicit dependency
    /// injection: its persistence only ever reads its own memory,
    /// so loading it cannot throw. Production never substitutes
    /// this for a failed open — a failed open enters the app
    /// model's blocking gate instead.
    public static func inMemory(legacyStore: EnrollmentStoring?) -> FamilyStore {
        try! FamilyStore(
            persisting: InMemoryFamilyPersisting(), legacyStore: legacyStore
        )
    }

    // MARK: Reading

    public var families: [FamilyRecord] {
        lock.lock(); defer { lock.unlock() }
        return state.families
    }

    public var activeFamilyId: String? {
        lock.lock(); defer { lock.unlock() }
        return state.activeFamilyId
    }

    public var activeRecord: FamilyRecord? {
        lock.lock(); defer { lock.unlock() }
        guard let activeId = state.activeFamilyId else { return nil }
        return state.families.first { $0.id == activeId }
    }

    public func record(id: String) -> FamilyRecord? {
        lock.lock(); defer { lock.unlock() }
        return state.families.first { $0.id == id }
    }

    public var hasEnrolledFamily: Bool {
        lock.lock(); defer { lock.unlock() }
        return state.families.contains { $0.isEnrolled }
    }

    // MARK: Migration

    /// Turns the legacy single enrollment (if any) into record
    /// #1. A no-op when families already exist, when it already
    /// ran, or when there is no legacy enrollment. The migrated
    /// record's node is `defaultNodeURL` — the box the app was
    /// already talking to, which is the only node the legacy
    /// enrollment ever named. Returns the migrated record.
    @discardableResult
    public func migrateIfNeeded(defaultNodeURL: URL) throws -> FamilyRecord? {
        lock.lock()
        let failure = storedOpenFailure
        let needsMigration = !didMigrate && state.families.isEmpty
        lock.unlock()
        if let failure { throw failure }
        guard needsMigration, let legacyStore else { return nil }
        // Absent legacy meta (nil) is a fresh install: no migration.
        // Present-but-unreadable legacy is the same fatal class as
        // an unreadable family record — it never migrates to "no
        // identity".
        let legacyMeta: EnrollmentMeta?
        do {
            legacyMeta = try legacyStore.loadMeta()
        } catch let failure as FamilyStoreOpenException {
            throw failure
        } catch {
            throw FamilyStoreOpenException(cause: error)
        }
        lock.lock(); defer { lock.unlock() }
        guard state.families.isEmpty, let legacyMeta else {
            didMigrate = true
            return nil
        }
        let record: FamilyRecord
        do {
            record = FamilyRecord(
                nodeURLString: defaultNodeURL.absoluteString,
                meta: legacyMeta,
                memberSeed: try legacyStore.loadMemberSeed(),
                deviceSeed: try legacyStore.loadDeviceSeed()
            )
        } catch let failure as FamilyStoreOpenException {
            throw failure
        } catch {
            throw FamilyStoreOpenException(cause: error)
        }
        let priorState = state
        state.families = [record]
        state.activeFamilyId = record.id
        state.legacyFamilyId = record.id
        do {
            try persisting.saveState(state)
        } catch {
            // Persist failure is not an open failure and migrates
            // nothing: restore the prior state so a retry really
            // retries, and let the raw error propagate.
            state = priorState
            throw error
        }
        didMigrate = true
        return record
    }

    // MARK: Writing

    /// Write refusal while failed-open. Callers hold `lock`.
    private func ensureOpenLocked() throws {
        if let storedOpenFailure { throw storedOpenFailure }
    }

    private func persistLocked() throws {
        // The one writer funnel refuses while failed-open: no write
        // path can overwrite an unreadable record with in-memory
        // defaults.
        try ensureOpenLocked()
        try persisting.saveState(state)
    }

    /// Adds a family and (by default) makes it the one on
    /// screen: a completed scan switches to the family it just
    /// set up or joined.
    @discardableResult
    public func addFamily(
        _ record: FamilyRecord, makeActive: Bool = true, fromLegacyAccounts: Bool = false
    ) throws -> FamilyRecord {
        lock.lock(); defer { lock.unlock() }
        try ensureOpenLocked()
        state.families.removeAll { $0.id == record.id }
        state.families.append(record)
        if makeActive { state.activeFamilyId = record.id }
        if fromLegacyAccounts { state.legacyFamilyId = record.id }
        try persistLocked()
        return record
    }

    /// Replaces one family's record (meta/seeds as the
    /// enrollment flow rewrites them).
    public func updateFamily(_ record: FamilyRecord) throws {
        lock.lock(); defer { lock.unlock() }
        try ensureOpenLocked()
        guard let index = state.families.firstIndex(where: { $0.id == record.id }) else {
            throw FamilyStoreError.unknownFamily(record.id)
        }
        state.families[index] = record
        try persistLocked()
        if state.legacyFamilyId == record.id, let legacyStore {
            if let memberSeed = record.memberSeed {
                try legacyStore.saveMemberSeed(memberSeed)
            }
            if let deviceSeed = record.deviceSeed {
                try legacyStore.saveDeviceSeed(deviceSeed)
            }
            try legacyStore.saveMeta(record.meta)
        }
    }

    /// Points the phone at another family already on it.
    public func setActive(id: String) throws {
        lock.lock(); defer { lock.unlock() }
        try ensureOpenLocked()
        guard state.families.contains(where: { $0.id == id }) else {
            throw FamilyStoreError.unknownFamily(id)
        }
        state.activeFamilyId = id
        try persistLocked()
    }

    /// Forgets one family on this phone (its node-side
    /// enrollment is untouched). When the active family goes,
    /// the first remaining family becomes active.
    public func removeFamily(id: String) throws {
        lock.lock(); defer { lock.unlock() }
        try ensureOpenLocked()
        let wasLegacy = state.legacyFamilyId == id
        state.families.removeAll { $0.id == id }
        if state.legacyFamilyId == id { state.legacyFamilyId = nil }
        if state.activeFamilyId == id {
            state.activeFamilyId = state.families.first?.id
        }
        try persistLocked()
        if wasLegacy { try legacyStore?.resetEnrollment() }
    }

    // MARK: Per-family enrollment store

    /// The `EnrollmentStoring` view of one family — the same
    /// seam `EnrollmentManager` already uses, scoped so the
    /// manager built over it can only see its own family.
    public func store(for familyId: String) -> EnrollmentStoring {
        FamilyRecordStore(familyStore: self, familyId: familyId)
    }

    fileprivate func loadMemberSeed(familyId: String) -> Data? {
        lock.lock(); defer { lock.unlock() }
        return state.families.first { $0.id == familyId }?.memberSeed
    }

    fileprivate func loadDeviceSeed(familyId: String) -> Data? {
        lock.lock(); defer { lock.unlock() }
        return state.families.first { $0.id == familyId }?.deviceSeed
    }

    fileprivate func loadMeta(familyId: String) -> EnrollmentMeta? {
        lock.lock(); defer { lock.unlock() }
        return state.families.first { $0.id == familyId }?.meta
    }

    fileprivate func saveMemberSeed(familyId: String, seed: Data) throws {
        try mutateRecord(familyId: familyId) { $0.memberSeed = seed }
    }

    fileprivate func saveDeviceSeed(familyId: String, seed: Data) throws {
        try mutateRecord(familyId: familyId) { $0.deviceSeed = seed }
    }

    fileprivate func saveMeta(familyId: String, meta: EnrollmentMeta) throws {
        try mutateRecord(familyId: familyId) { $0.meta = meta }
    }

    fileprivate func resetRecord(familyId: String) throws {
        lock.lock()
        do {
            try ensureOpenLocked()
        } catch {
            lock.unlock()
            throw error
        }
        let wasLegacy = state.legacyFamilyId == familyId
        state.families.removeAll { $0.id == familyId }
        if state.legacyFamilyId == familyId { state.legacyFamilyId = nil }
        if state.activeFamilyId == familyId {
            state.activeFamilyId = state.families.first?.id
        }
        do {
            try persistLocked()
        } catch {
            lock.unlock()
            throw error
        }
        lock.unlock()
        if wasLegacy { try legacyStore?.resetEnrollment() }
    }

    /// Every family on the box at `address` keeps what that box said of
    /// where it is.
    func boxSaid(_ places: BoxPlaces, at address: String) throws {
        for record in families where BoxBase.box(record.nodeURLString) == address {
            try mutateRecord(familyId: record.id) { $0.boxPlaces = places }
        }
    }

    /// The box at `from` is at `to` now: every family on it goes along.
    /// Returns the ones that did.
    func boxMoved(from: String, to: String, pin: String) throws -> [FamilyRecord] {
        let there = families.filter { BoxBase.box($0.nodeURLString) == from }
        for record in there {
            try mutateRecord(familyId: record.id) { $0 = $0.moved(to: to, pin: pin) }
        }
        return there.compactMap { record(id: $0.id) }
    }

    private func mutateRecord(
        familyId: String, change: (inout FamilyRecord) -> Void
    ) throws {
        lock.lock(); defer { lock.unlock() }
        try ensureOpenLocked()
        guard let index = state.families.firstIndex(where: { $0.id == familyId }) else {
            throw FamilyStoreError.unknownFamily(familyId)
        }
        change(&state.families[index])
        try persistLocked()
        if state.legacyFamilyId == familyId, let legacyStore {
            let record = state.families[index]
            if let memberSeed = record.memberSeed {
                try legacyStore.saveMemberSeed(memberSeed)
            }
            if let deviceSeed = record.deviceSeed {
                try legacyStore.saveDeviceSeed(deviceSeed)
            }
            try legacyStore.saveMeta(record.meta)
        }
    }
}

/// `EnrollmentStoring` scoped to one `FamilyRecord`. Every
/// save lands in the `FamilyStore` (and, for the migrated
/// record, mirrors to the legacy accounts).
public final class FamilyRecordStore: EnrollmentStoring {
    private let familyStore: FamilyStore
    public let familyId: String

    public init(familyStore: FamilyStore, familyId: String) {
        self.familyStore = familyStore
        self.familyId = familyId
    }

    public func saveMemberSeed(_ seed: Data) throws {
        try familyStore.saveMemberSeed(familyId: familyId, seed: seed)
    }

    public func loadMemberSeed() throws -> Data? {
        familyStore.loadMemberSeed(familyId: familyId)
    }

    public func saveDeviceSeed(_ seed: Data) throws {
        try familyStore.saveDeviceSeed(familyId: familyId, seed: seed)
    }

    public func loadDeviceSeed() throws -> Data? {
        familyStore.loadDeviceSeed(familyId: familyId)
    }

    public func saveMeta(_ meta: EnrollmentMeta) throws {
        try familyStore.saveMeta(familyId: familyId, meta: meta)
    }

    public func loadMeta() throws -> EnrollmentMeta? {
        familyStore.loadMeta(familyId: familyId)
    }

    /// Forgetting this family's sign-in removes its record.
    public func resetEnrollment() throws {
        try familyStore.resetRecord(familyId: familyId)
    }
}

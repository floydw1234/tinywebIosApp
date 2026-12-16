# Brief: shim-familystore-fatal-visible — iOS slice

If the persisted `FamilyStore` cannot be opened or parsed (the Keychain
`families-v1` item present but its JSON undecodable, or the Keychain read
failing for any reason other than not-found), the app must show a blocking
visible error and must NOT fall back to an in-memory store. Today
`FamilyStore.init` does throw on that failure — but
`AppModel.init()` catches it with `(try? FamilyStore()) ?? FamilyStore.inMemory(...)`,
every `migrateIfNeeded` call site swallows with `try?`, and
`syncActiveRecordFromManager` swallows its writes with `try?`: a corrupt
store is masked as a fresh first-run install, and follow-on enrollment
writes proceed on an assumed-empty identity. The Android slice
(`4ae49a9` in `~/wt-familystore-android`, brief
`briefs/BRIEF-familystore-fatal-android.md` there) is the semantic
reference; this slice mirrors it, adapted to the iOS store's ownership.

## Hierarchy and ownership

- **Persisted truth:** `FamilyStore` (`TinyWeb/Protocol/FamilyStore.swift`)
  is the sole owner of the on-disk multi-family record. One item
  (`KeychainFamilyPersisting`, Keychain account `families-v1`, one JSON
  `FamilyPersistedState` — families with seeds/meta plus the active and
  legacy ids), one reader (`loadState` in `init`), one writer funnel
  (`persistLocked` → `saveState`, reached by `addFamily` / `updateFamily` /
  `setActive` / `removeFamily` / `FamilyRecordStore` mutations /
  `resetRecord`). Absent-vs-unreadable is decided at this owner only:
  legitimate absence is exactly `KeychainStore.load` returning nil
  (`errSecItemNotFound` — fresh install), which loads as an empty family
  list. Anything present-but-unreadable — any other Keychain OSStatus, or
  a JSON decode failure (a malformed family record inside the blob fails
  the whole decode; no record is ever dropped) — throws
  `FamilyStoreOpenException` with the one blocking message; it never looks
  like absence. A store-helper `failedOpen` construction holds the real
  persisting but refuses every write (and refuses migration) until
  `reopen()` re-reads the record successfully, so no write path can
  overwrite an unreadable record from in-memory defaults; the only discard
  path is the existing explicit erase (`resetEnrollment`, which gains the
  owner-level `eraseAll` for the fatal screen).
- **Legacy single identity:** `KeychainEnrollmentStore` (same Keychain
  service, `enrollment-meta` / seed accounts) is read for migration only by
  `FamilyStore.migrateIfNeeded`. Absent legacy meta = fresh install, no
  migration. Present-but-unreadable legacy (decode/OSStatus throw from
  `loadMeta` / `loadMemberSeed` / `loadDeviceSeed`) throws the same
  `FamilyStoreOpenException` instead of migrating to "no identity".
  `didMigrate` is set only after the migrated record is persisted, so a
  failed migration stays retryable instead of being marked done.
  `EnrollmentManager.meta()` / `identity()` over a `FamilyRecordStore`
  read the store's in-memory state and cannot throw the open failure;
  over the legacy store they are only reached after migration has already
  applied the wrapping above.
- **Visible gate (foreground):** `AppModel` owns the consequence.
  Audit: `AppModel` already owns bootstrap, the shell route, and error
  surfacing (`errorMessage` is a dismissible banner — not a blocking gate;
  `configWarning` is the family-config load warning, unrelated). No
  store-fatal gate exists, so this slice adds exactly one —
  `AppModel.storeFatalMessage` (mirroring Android `UiState.storeFatalMessage`),
  owned by the same app model, checked first by `AppShell` in
  `TinyWebApp.swift`. Non-nil means the store could not be opened: the
  blocking full-screen error replaces every other shell (Retry re-opens
  via `retryStoreOpen()`; the only erase path is the existing explicit
  `resetEnrollment()`), `buildSignedClient()` refuses to create a wire
  identity, `surface(_:)` routes any `FamilyStoreOpenException` to the
  gate instead of a banner, and the gate stops every producer it owns
  (enrollment poll, call poll, game poll, parent-invite poll, joiner
  presence, location publishing) and clears `signedClient`. The gate does
  not live in a view, in `FamilyStore`, or in a second model.
- **Background readers** (all `AppModel`-owned on iOS — there is no
  separate push/location service process): the VoIP wake handler
  (`handleVoIPWake`, via `VoIPPushManager`), push registration
  (`registerPendingPushToken`), and location publishing
  (`publishCurrentLocation` / `publishLocationTombstone`) check the gate
  first and refuse (log + no wire, no identity use; a wake still returns
  the CallKit-mandated `.reportPlaceholder`). Both poll loops catch the
  fatal specifically and route it to the gate instead of their generic
  retry/log catches. None treats the fatal as zero families.
- **No format change:** same Keychain service/account, same JSON shape,
  same sorted-keys encoding. A store written by the previous build opens
  identically; a store that fails to open now blocks instead of being
  silently replaced. `FamilyStore.inMemory` remains only as the explicit
  test/DI constructor — it is no longer a production fallback.

Parity: the Android slice is done (`4ae49a9`); this worker changes iOS
only.

## ROUTES

No server or wire HTTP route changes. Verified read-only against the box
parser: `pub fn route(path: &str) -> Route` in
`~/TinywebRust/rust/src/api.rs` (line 1038 ff.) — no `route()` row is
added, removed, or altered by this slice, and no client call site that
follows a route changes its request. This is a local-store open/parse
failure gate only.

Store read/write call sites audited (iOS):

- Reads: `FamilyStore.init` → `KeychainFamilyPersisting.loadState` →
  `KeychainStore.load(families-v1)` + JSON decode; `migrateIfNeeded` →
  legacy `loadMeta` / `loadMemberSeed` / `loadDeviceSeed`;
  `AppModel.bootstrap` → `enrollmentManager.meta()`;
  `syncActiveRecordFromManager` → `meta()` / key-pair seed reads;
  `handleVoIPWake` → `enrollmentManager.identity()`;
  `FamilyRecordStore.load*` (in-memory state reads).
- Writes: `FamilyStore.persistLocked` → `saveState` (via `addFamily`,
  `updateFamily`, `setActive`, `removeFamily`, `mutateRecord`,
  `resetRecord`); `migrateIfNeeded` → `saveState` direct; legacy mirroring
  saves in `updateFamily` / `mutateRecord` (only after a successful
  persist); `AppModel.syncActiveRecordFromManager` `try?` writes;
  `switchFamily` → `setActive`; `resetEnrollment` → scoped reset /
  `removeFamily`; `submitScannedEntry` / founder setup → `addFamily`;
  `SimSeedImporter` → `addFamily` (DEBUG import; already logs + skips on
  failure — audited, no overwrite possible once writes refuse).
- Construction: `AppModel.init()` (`(try? FamilyStore()) ?? inMemory`
  fallback + `try? migrateIfNeeded` — both removed), designated
  `AppModel.init` in-memory branch (`try? migrateIfNeeded` — fatal
  conversion), `bootstrap()` `try? migrateIfNeeded` (becomes gate-routed),
  `TinyWebApp` `@StateObject AppModel()`.
- Background: `VoIPPushManager` wake/token hooks → `handleVoIPWake` /
  `registerPendingPushToken`; `LocationPublisher` via
  `applyLocationSharing` / `publishCurrentLocation` /
  `publishLocationTombstone` (wire only through `signedClient`, which the
  gate clears and refuses to rebuild); enrollment poll task, call poll
  task, game poll, parent-invite task.

Client files touched:

- `TinyWeb/Protocol/FamilyStore.swift` — new `FamilyStoreOpenException` +
  blocking message, strict owner wrapping in `init` / `migrateIfNeeded` /
  `reopen`, failed-open write refusal, `eraseAll` (+ `eraseState` on
  `FamilyPersisting`), `didMigrate` set only after a successful persist
- `TinyWeb/UI/AppModel.swift` — `storeFatalMessage` gate, `enterStoreFatal` /
  `retryStoreOpen`, bootstrap/convenience-init fatal conversion (in-memory
  fallback removed), `surface(_:)` fatal routing, `buildSignedClient` /
  wake / push-register / location-publish refusals, poll-loop fatal catches
- `TinyWeb/TinyWebApp.swift` — `AppShell` checks the gate first; blocking
  store-error screen (retry / erase)
- `TinyWebTests/FamilyStoreFatalTests.swift` (new)

# BRIEF: stale-manager-rebind — signed calls use the ACTIVE family's keys

Tag: `stalerebind-ios`. Branch `wt-stalerebind-ios` off spark iOS
main `751c504` ("docs: briefs live in the repo (Dec 10 workflow fix)").

## Base divergence — read this first

The backlog next-step named Mac main `efa2b92` as the intended base.
That base is **not on spark**; this work codes against spark
`751c504` and flags the divergence plainly:

- Mac `efa2b92` has a neighborhood founding client
  (`AppModel.foundNeighborhood(named:familyName:)`, Mac line ~3067)
  whose signed `POST /neighborhood/found` call reads
  `enrollmentManager.identity()` (Mac line ~3117) after an in-session
  save-then-found family switch. At spark `751c504` that client does
  not exist yet: no `foundNeighborhood`, no clan/hosted records are
  ever created (`FamilyKind.clan`/`.hosted` exist in
  `TinyWeb/Protocol/FamilyStore.swift` but nothing creates them).
  The founding paths at this base are `submitFounderSetup()` (gate)
  and the `.setup` case of `submitScannedEntry()` (Settings scan).
- Backlog line refs `AppModel ~810, ~1164` are Mac-line numbers
  (LobbySession identity closure; `sendVoiceNote` identity read).
  Spark equivalents are symbol-identical sites at different lines;
  the audit below is by symbol, with spark lines at `751c504`.
- Risk: when the Mac neighborhood founding code eventually lands on
  this lineage, its identity/signed-client reads must come through
  the accessor defined here, or the original 403 bug returns
  verbatim. This brief's ROUTES section is the contract that code
  will sign against.

## The bug

After founding/switching/forgetting a family **in-session**, signed
calls must use the ACTIVE family's keys. Today the enrollment
manager is only reliably rebuilt on paths that happen to call
`activateFamily(_:)`; other completion paths leave the stored
`enrollmentManager` (and closures that captured it) pointing at the
previous family's store, so `identity()`/`signedClient` sign with
the previous family's keys and the box answers 403
(`sig_auth_failed`). Certificates are per-household
(`FamilyStore.swift`): one family's keys never sign for another.

Gaps at spark `751c504` (verified by reading `AppModel.swift`):

1. `submitFounderSetup()` — on success it calls
   `syncActiveRecordFromManager()` then `buildSignedClient()`, but
   never rebinds `enrollmentManager` to the newly created record's
   scoped store. The manager stays over the legacy/unscoped store
   while `FamilyStore` gains record #1: two writers for one family's
   seeds/meta (legacy accounts vs `FamilyRecordStore`), which can
   diverge until a relaunch bootstrap happens to re-sync them.
   `groupSessions`' identity provider still captures the
   pre-founding manager object as well.
2. `syncActiveRecordFromManager()`'s create-record branch calls
   `familyStore.addFamily(record)` (makeActive=true) with no rebind
   after it — same gap reached from `createIdentityAndBegin()` and
   `handleEnrollmentCheck()`. (The `.setup`/`.invite` cases of
   `submitScannedEntry()` already route through `switchFamily(id:)`
   → `activateFamily(_:)` and are correct; they keep working.)
3. `resetEnrollment()` (forget) with no next family left: the record
   is removed and `signedClient`/`meta` cleared, but
   `enrollmentManager` remains scoped to the forgotten family id
   and `groupSessions`' provider still captures that manager.
4. Any future/missed path that changes `familyStore.activeFamilyId`
   without `activateFamily(_:)` leaves every direct
   `enrollmentManager.identity()` read signing for the wrong family
   indefinitely, in-session. There is no guard at the read site —
   ~50 direct `enrollmentManager.identity()` call sites in
   `AppModel.swift` plus captures in `LobbySession` wiring,
   bootstrap, `activateFamily`, and backup-key flows.

## ROUTES (copied from the box parser)

Source of truth: `~/TinywebRust/rust/src/api.rs` on spark — the
`Route` enum doc rows, the `route(path:)` match arms, and the
allowed-methods table. Verbatim rows for the neighborhood
found/admit family (the routes whose founder-signed calls are the
ones that 403 when signed with the previous family's keys):

Route enum docs (`api.rs` ~1024–1054):

```
    /// `GET /neighborhood/members` — member households of this dataset.
    NeighborhoodMembers,
    /// `POST /neighborhood/admit` — neighborhood founder admits a household.
    NeighborhoodAdmit,
    /// `POST /neighborhood/accept` — household founder accepts admission.
    NeighborhoodAccept,
    /// `POST /neighborhood/found` — neighborhood founder founds the clan.
    NeighborhoodFound,
    /// `GET /neighborhood/clan` — clan-config + member households.
    NeighborhoodClan,
    /// `POST /neighborhood/remove` — neighborhood founder removes a household.
    NeighborhoodRemove,
    /// `POST /neighborhood/withdraw` — household founder withdraws.
    NeighborhoodWithdraw,
    /// `POST /neighborhood/decline` — decline cleanup on the founding hood.
    NeighborhoodDecline,
    /// `POST /neighborhood/invite` — neighborhood founder issues a founding invite (Front Door, primary).
    NeighborhoodInvite,
    /// `POST /neighborhood/roster` — household founder pushes a refreshed signed family roster.
    NeighborhoodRoster,
    /// `POST /neighborhood/visit/knock` — visitor knocks on a host family's home.
    NeighborhoodVisitKnock,
    /// `POST /neighborhood/visit/admit` — host founder admits a knocked guest.
    NeighborhoodVisitAdmit,
    /// `POST /neighborhood/visit/deny` — host founder denies a knock.
    NeighborhoodVisitDeny,
    /// `POST /neighborhood/visit/leave` — guest leaves a visit.
    NeighborhoodVisitLeave,
    /// `POST /neighborhood/visit/revoke` — host founder revokes a visit.
    NeighborhoodVisitRevoke,
    /// `GET /neighborhood/visits` — visits by host family or by visitor.
    NeighborhoodVisits,
```

Path match arms (`route(path:)`, `api.rs` ~1160–1175):

```
        "/neighborhood/members" => Route::NeighborhoodMembers,
        "/neighborhood/admit" => Route::NeighborhoodAdmit,
        "/neighborhood/accept" => Route::NeighborhoodAccept,
        "/neighborhood/found" => Route::NeighborhoodFound,
        "/neighborhood/clan" => Route::NeighborhoodClan,
        "/neighborhood/remove" => Route::NeighborhoodRemove,
        "/neighborhood/withdraw" => Route::NeighborhoodWithdraw,
        "/neighborhood/decline" => Route::NeighborhoodDecline,
        "/neighborhood/invite" => Route::NeighborhoodInvite,
        "/neighborhood/roster" => Route::NeighborhoodRoster,
        "/neighborhood/visit/knock" => Route::NeighborhoodVisitKnock,
        "/neighborhood/visit/admit" => Route::NeighborhoodVisitAdmit,
        "/neighborhood/visit/deny" => Route::NeighborhoodVisitDeny,
        "/neighborhood/visit/leave" => Route::NeighborhoodVisitLeave,
        "/neighborhood/visit/revoke" => Route::NeighborhoodVisitRevoke,
        "/neighborhood/visits" => Route::NeighborhoodVisits,
```

Allowed methods (`api.rs` ~1298–1305):

```
        "/neighborhood/members" => "GET, OPTIONS",
        "/neighborhood/admit" | "/neighborhood/accept" => "POST, OPTIONS",
        "/neighborhood/found" | "/neighborhood/remove" | "/neighborhood/withdraw"
        | "/neighborhood/decline" | "/neighborhood/invite" | "/neighborhood/roster" => "POST, OPTIONS",
        "/neighborhood/clan" => "GET, OPTIONS",
        "/neighborhood/visit/knock" | "/neighborhood/visit/admit" | "/neighborhood/visit/deny"
        | "/neighborhood/visit/leave" | "/neighborhood/visit/revoke" => "POST, OPTIONS",
        "/neighborhood/visits" => "GET, OPTIONS",
```

No box changes: the box already verifies these routes against the
dataset's enrolled founder/member keys. The fix is entirely
client-side: always sign with the active family's keys.

## Hierarchy fit (who owns what)

Existing ownership, unchanged by this work:

- **`FamilyStore` owns the active-family record** — the family list,
  `activeFamilyId`, per-family seeds/meta (`FamilyRecordStore` is
  its scoped `EnrollmentStoring` view). It is the only writer of
  "which family is active".
- **`EnrollmentManager` is per-family plumbing** — one manager over
  one scoped store; `managerForFamily(store:nodeURL:)` derives a
  sibling for another family (transport/API key/clock copied,
  TLS pin read from that family's own meta). It owns no
  active-family state of its own.
- **`AppModel` owns the derived session state**: the stored
  `enrollmentManager`, `groupSessions`, `configuration`,
  `signedClient`, `meta`. These are a *cache* of the active record,
  rebuilt whenever the active record changes.
- **`GroupSessionManager` / `LobbySession`** receive identity only
  through provider closures handed to them by `AppModel`; they
  must never capture a manager directly except as the rebound
  pair built together with it (see below).

The missing piece is a single owner for the cache's validity:

- **One guarded accessor in `AppModel` owns identity and
  signed-client access, keyed to the active family record.**
  `currentEnrollmentManager()` first guarantees the stored manager
  is scoped to `familyStore.activeRecord` (rebinding via the one
  private `rebindEnrollmentManager(to:)` when it is not and an
  active record exists), then returns it. `activeIdentity()` and
  `activeSignedClient()` are built on it. No direct
  `enrollmentManager.identity()` call sites remain outside this
  accessor; `FeatureHostServices.enrollmentManager`/`client` also
  route through it.
- `rebindEnrollmentManager(to:)` is the **only** post-init place
  that replaces `enrollmentManager`; it replaces `groupSessions`
  in the same beat (provider bound to the new manager over that
  family's own state file) and refreshes `configuration`/`meta`
  from the record, so manager + group sessions can never point at
  different families. `activateFamily(_:)`,
  `switchFamily(id:)`, bootstrap, and the
  founding/joining/forgetting completions all funnel through it
  (eager rebind on completion, guard rebind on any missed path).
- When no active record exists, the accessor returns the current
  (unscoped/legacy) manager unchanged — that is the
  pre-first-family gate state, where there is no family to key to
  yet — **except** a manager still scoped to a `FamilyRecordStore`
  (a forgotten family's leftover): `activeIdentity()` then throws
  `EnrollmentError.keysNotLoaded` instead of ever returning the
  forgotten family's keys. Fail closed, no silent fallback.
- `syncActiveRecordFromManager()` keeps its one job — mirroring
  the current manager's seeds/meta into the registry (legacy →
  record) — and reads the raw current manager for exactly that
  reason. It runs *before* the eager rebind on completion paths;
  the rebind then makes the scoped record the only writer.

No-shortcuts check (William, Dec 16, 2026): no special case fitted
to one setup (the guard keys off `activeFamilyId` for every
family), no cross-scope state borrowed because it is nearby (the
accessor reads `FamilyStore`, the owner of active state, not a
UI-adjacent copy), no second writer/format (rebind ends the
legacy-vs-scoped dual write by scoping the manager to the record
at founding completion), no silent fallback (stale scoped manager
with no active family throws), no copy-pasted rule (one rebind
function, one guard). If a completion path is missed, the guard —
not a per-call-site patch — catches it.

## Direct `identity()` call-site audit (spark `751c504`)

Every `enrollmentManager.identity()` / captured-`manager.identity()`
site in `TinyWeb/` is converted to the accessor. Backlog-named
sites by symbol (Mac lines in parentheses):

- `AppModel.init` — LobbySession identity closure (Mac ~810;
  spark ~770): reads `self.enrollmentManager.identity()` live.
  → `self.activeIdentity()` (via `try?`).
- `AppModel.sendVoiceNote` (Mac ~1164; spark ~1070). → accessor.
- Founding path (Mac `foundNeighborhood`, absent at this base):
  at spark base the equivalents are `submitFounderSetup()`,
  `submitScannedEntry()`, `createIdentityAndBegin()`,
  `handleEnrollmentCheck()` — each gets the eager rebind on
  completion; their internal manager uses go through
  `currentEnrollmentManager()`.
- All remaining `AppModel` direct reads (~45 sites: voice notes,
  presence approval, backup keys, TV, announcements, locations,
  watch, games, chats, groups, calls, photo wall, chores, lobby,
  VoIP wake probe): `try enrollmentManager.identity()` →
  `try activeIdentity()`; `try?` variants keep their `try?`.
- Captured-manager sites: bootstrap group-sessions provider,
  `activateFamily` group-sessions provider (both move inside
  `rebindEnrollmentManager(to:)`), `startJoinerPresence`
  sign-proof closure (sourced from
  `currentEnrollmentManager()` at start; advertiser is stopped by
  `activateFamily` on switch), backup-key flows
  (`let manager = enrollmentManager` → accessor at entry; the
  existing `familyGeneration` guard still drops stale completions).
- Enrollment-operation sites (`meta()`, `setupFounder`, `begin`,
  `check`, `pollUntilApproved`, `setupStatus`, presence-challenge,
  approve, TLS heal, `reset`): sourced from
  `currentEnrollmentManager()` so they act on the active family.
  `syncActiveRecordFromManager()` is the one deliberate raw read
  (legacy→record mirror, runs pre-rebind); `submitScannedEntry()`
  temp-manager derivation uses the accessor as its template source.
- `FeatureHostServices.enrollmentManager` (FeatureHost.swift:12):
  → `model.currentEnrollmentManager()`; `.client` →
  `model.activeSignedClient()` (nil when not enrolled).

Outside `AppModel` there are no other `identity()` call sites in
`TinyWeb/` (only doc comments). `EnrollmentManager`'s own internal
`identity()` uses (inside `Enrollment.swift`/`BackupKeys.swift`)
are the owner's own reads over its scoped store and stay.

## Tests (`TinyWebTests/MultiFamilyTests.swift`)

Proving a post-switch/post-founding signed call uses the new
family's keys, all through stub transports (no network):

1. **Stale-manager guard (the regression)**: build a model whose
   manager is scoped to family A while `FamilyStore`'s active
   record is family B (the missed-rebind state), with no
   bootstrap/switch call. `activeIdentity()` and
   `activeSignedClient()` must return B's member/device keys and
   B's box URL — before the fix they return A's.
2. **Founding completion**: zero families → gate
   `submitFounderSetup()` against a stub `/setup/founder` →
   active identity + signed client carry the founder keys, and
   the current manager is scoped to the new record (no legacy
   dual-write left).
3. **Switch A→B→A through the accessor**: after
   `switchFamily(id:)`, `activeIdentity()` pubkeys match the
   newly active record each time (extends the existing
   state-leak test's signed-client assertions to the accessor).
4. **Forget**: `resetEnrollment()` with a remaining family →
   accessor identity is the remaining family's; forgetting the
   last family → `activeIdentity()` throws (no stale keys).

## Verification constraints

Static verification only on this Linux host: Swift cannot compile
here, there is no simulator pass, and the Mac test suite gates any
merge. Verification here is: completes-before-code commit of this
brief, grep audits proving zero direct
`enrollmentManager.identity()` sites remain in `TinyWeb/UI/`,
accessor/rebind funnel review, and test-code review against the
existing stub harnesses. The report states plainly that compiling
and running the suite is owed on Mac. No merges, no pushes. No
touching floyd/prod. Scratch nodes only on ports >18000 (none are
needed; all tests use stub transports).

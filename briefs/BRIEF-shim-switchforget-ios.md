# Brief: One per-family state manifest owns switch + forget clearing (shim-switch-forget-manifest, iOS slice; mirrors Android 7728692)

Mirror of Android `FamilyStateManifest` (~/tw-android-switchforget,
7728692; review MERGE-WITH-NOTES Dec 16, 2026,
~/worker-logs/review-switchforget-android-report.md). Audit basis:
Android brief CS-7/T6/CB-4/T9 (briefs/BRIEF-shim-switch-forget-manifest-
android.md) plus the iOS audit rows in ~/worker-logs/audit-ios.md
(blob caches + salts keyed without a family owner). The dispatch
named ~/workspace/tinywebrust/shim-audit-2026-12-15.md; that path does
not exist on this host (the directory holds only backlog.yaml and
guest-visits-brief.md), so every finding below was re-verified
directly against iOS main 751c504 on Dec 16, 2026.

Verified omissions in current iOS code (751c504):
- `clearPerFamilyUIState` (AppModel.swift:1316) resets only a subset:
  38 of 121 `@Published` fields are never assigned there —
  `monitoringFlagCounts` (:2670), `isChangingFamilyMonitoring` (:224),
  remote-invite founder fields (:227-234), chores (:638-646),
  photo-wall error/failed/posting fields (:5056-5067), call fields
  (:514-522, :585-587), group-call mesh fields (:653-658, :5281),
  game-room lobby fields (:671-673), `missedNotes`/`voiceNoteOffer`
  (:521-522), and loader/presentation state (`isLoading`,
  `loaderErrors`, `loaderErrorKinds`, `errorMessage`,
  `warningMessage`, :259-453). Switch (`switchFamily` :1398 ->
  `activateFamily` :1360) therefore leaks the previous family's
  monitoring counts, chores, call/lobby projection, and errors into
  the new family, and tears down no call/group/lobby engine.
- Forget is `resetEnrollment` (:2000; UI entry JoinPeopleViews:450
  "Leave this family"). It removes the record through
  `FamilyStore.removeFamily` (FamilyStore.swift:323) but erases no
  durable per-family keys — including already-scoped keys that were
  only ever left behind: `photos.seen.v1.<familyId>`
  (PhotoPosts.swift:205), `house.lastEntered.v1.<familyId>.<room>`
  (House.swift:68), `calls.missed.v1.<familyId>.<memberHex>`
  (Protocol/Calls.swift MissedCallStore), announcement-dismiss
  (House.swift:128), and `parentInvite.v1.<familyKey>.<suffix>`
  (AppModel.swift:791).
- Caches keyed without a family owner: `posterCache` (AppModel:486,
  written after `await` at :3031 with no generation re-check),
  `wallPhotoImageCache` (:5068, written :5252, failed-set mutated
  after `await`), `householdDeviceCache` (:599, member-keyed only,
  written :3726). A fetch started under the old family can repopulate
  the new family's cache under a colliding blob id.
- TURN: one `TurnCredentialsResolver` for all families (:588,
  resolved :4284); its `clear()` has no callers, so one box's relay
  credentials are served to another family's calls after a switch.
- Game salts surviving reset: Crazy Eights `eights.salt.<gameId>`
  (read :5630, write :5645) and battleship
  `battleship.salt./fleet.<gameId>` (read :5540-5541, write
  :5552-5553) live in global `UserDefaults.standard` with no family
  component and are erased by neither switch nor forget.
- `LobbySession` re-resolves `clientProvider()`/`identityProvider()`
  on every call (leave, heartbeat, signals in Calls/LobbySession.swift),
  so a leave landing after a switch posts to the new family's box
  signed by the new identity. Android fixed this by capturing the
  joined client/identity at join.
- Backup temp file `tinyweb-backup.json` (AppModel:3856) has one
  fixed path, is only nilled on switch (:1326), and is never deleted.

## Hierarchy fit / ownership

One declared per-family state manifest is the single list of what a
family owns. `FamilyStateManifest` (new file
TinyWeb/Protocol/FamilyStateManifest.swift) is its durable half: it
alone builds owner-keyed names for game secrets, blob caches, TURN
slots, and the backup temp file; it alone erases a removed family's
durable keys (`eraseFamilyDurableState`); legacy global salt/fleet
keys are adopted through it one-way (copy to owner-keyed name, delete
legacy key, writes only ever produce the new format). The projection
half is `AppModel.resetPerFamilyProjection` (the renamed
`clearPerFamilyUIState`) inside AppModel.swift: every `@Published`
field is classified there exactly once — reset to its declaration
default (108 fields), rebuilt/re-derived by `activateFamily`
(enrollmentManager, groupSessions, signedClient, meta, statusText),
or a declared keeper (displayNameDraft, deviceLabelDraft,
selectedFeatureId, locationPreferences, remoteJoinLink/Error/
Preview/PreviewFailed). The split across two files is forced by
Swift access control: most fields are `public private(set)`, whose
setters are unreachable from an extension in another file; widening
121 setters was rejected. One manifest, two halves, cross-referenced
in both files' docs — not two owners. Private (non-published) state
is classified in the manifest docs: blob-image caches and
`householdDeviceCache` become owner-keyed and survive a switch
(unreachable under another family's reads), dying on forget;
`lastReactionUpdatedAt`, `refreshStepErrors`, `couchChatCursor`
reset with the projection; `monotonicStamper` and
`pendingPushTokenHex` are declared keepers; call/group/lobby
machinery stays engine-owned (below).

Lying-still-in-scope owners keep their jobs: `FamilyStore` stays the
single writer of the persisted `FamilyRecord` (untouched; forget
removes the record through the existing `removeFamily`).
`GroupSessionManager.resetAllState` stays the group-state-file owner
(already called on forget at AppModel:2029; per-family files already
exist via `groupStateFile(for:)`) — the manifest does not duplicate
file deletion. Location sharing preference keys
(`location.sharing.v1.*`) are device-global by design (this phone's
standing opt-in; publisher stop/start stays at the existing call
sites) and are a declared keeper, never erased per family. Engine
teardown that is not a state list (stopping pollers, ending call
machines, closing WebRTC/lobby engines, stopping the voice-note
player, cancelling TV standby) stays invoked from the existing
projection/activate sites that already stop engines; the manifest
owns which state resets around them. `switchFamily` (async) awaits
graceful network leaves (lobby leave, group leave, 1:1 end signal)
before `activateFamily` rebuilds anything; `resetEnrollment` (sync)
captures client+identity+addressing synchronously and posts ends
from that captured snapshot, and `LobbySession` captures the joined
client/identity at join so its leave always targets the joined box.

New owner-keyed formats (single builders in the manifest; family id
verbatim, matching the existing iOS `photos.seen.v1.` /
`house.lastEntered.v1.` precedent; game/blob ids lowercased hex,
matching FoldedGame's lowercasing at GameFold.swift:511):
`eights.salt.v1.<familyId>.<gameId>`,
`battleship.salt.v1.<familyId>.<gameId>`,
`battleship.fleet.v1.<familyId>.<gameId>`, blob caches as
`<familyId>:<blobId>`. Legacy adoption is one-way copy+delete only:
a missing owner-keyed secret with no legacy key stays missing
(readers fail closed with nil exactly as today). Unadopted legacy
keys have no owner and are not erased on forget (erasing by guess
could destroy another family's in-flight secret; random 16-byte
game ids bound the collision risk). There is no chat-media
byte/file cache on this base (no such symbols; ChatViews has no blob
imaging) — the poster/wall-photo blob caches are the equivalent
state here and are owner-keyed; the separate wt-chatmedia-ios branch
must adopt these builders when its cache lands (named follow-up, not
built here). iOS has no forget-inactive entry point and no
erase-all; `eraseFamilyDurableState(defaults:familyId:)` takes an
explicit id so any future forget route uses the same single eraser.

## Task

1. Add `FamilyStateManifest` as above, covering at minimum:
   monitoring, TV/watch, games including salts/fleets, blob media,
   TURN cache, badges, chores, remote invite, photo-wall errors,
   call/group-call/lobby projections, loader errors.
2. Route switch and forget through the manifest: `switchFamily` and
   `activateFamily` reset the projection through it (no per-call-site
   field lists remain — `resetEnrollment`'s private
   `clearPersistedParentInvite` call and invite-nil assignments are
   subsumed by manifest erase + projection reset); forgetting the
   active family additionally erases that family's durable manifest
   state and TURN/blob entries. Owner-key `posterCache`,
   `wallPhotoImageCache`, `householdDeviceCache` at read, write, and
   erase, with generation guards on post-await writes.
3. Tests mirroring the Android behavioral set, adapted to the iOS
   harness (MultiFamilyTests fixtures): seed projection fields and
   prove reset/keep/re-derive across a switch; prove salt/fleet key
   building, one-way adoption (copy+delete), fail-closed reads, and
   per-family erase leaving the other family intact; prove TURN
   per-family isolation and erase. This host has no Swift toolchain
   (Dec 16 probe: no swift/swiftc/xcodebuild) — run static
   probes/grep checks foreground only; nothing is compiled here and
   the Mac suite gates merge.
4. Preserve all wire shapes and happy-path behavior (see ROUTES).

No shortcuts per William's Dec 16 rule: no special-case clear lists
at call sites, no cross-family cache borrowing, no second
writer/format for a record, no silent fallback when a secret is
absent, no copy-pasted key formats outside the manifest builders.

## ROUTES: none (copied from the box parser before coding; no wire change)

Source: `~/TinywebRust/rust/src/api.rs` `route()` (line 1038) and
`allowed_methods_for` (from line 1227), read Dec 16, 2026. Only routes
whose response data the manifest caches are listed. Verdict: **no
wire change** — this slice changes only local clearing/keying on iOS;
no request/response field, method, or route is added or altered.

Box parser rows (verbatim) for covered data:

- `"/family/visibility" => Route::FamilyVisibility` — `GET, PUT, OPTIONS`.
  Caches `familyVisibility*` / `familyMonitoring` fields.
- `"/monitoring/conversations" => Route::MonitoringConversations`,
  `"/monitoring/thread" => Route::MonitoringThread`,
  `"/monitoring/messages" => Route::MonitoringMessages`,
  `"/monitoring/flags" => Route::MonitoringFlags` — all `GET, OPTIONS`.
  Cache `monitoringFlagCounts` and family-monitoring fields.
- `"/family/monitoring" => Route::FamilyMonitoring` — `GET, PUT, OPTIONS`.
  Caches `familyMonitoring`.
- `"/watch/items" => Route::WatchItems` (`GET, OPTIONS`),
  `"/watch/items/<id>" => Route::WatchItem` (`DELETE, OPTIONS`),
  `"/watch/progress" => Route::WatchProgress` (`GET, OPTIONS`),
  `"/watch/stream-token" => Route::WatchStreamToken`
  (`POST, OPTIONS`). Cache `watchItems/watchProgress` + poster blobs.
- `"/watch/tv" => Route::WatchTv`, `"/watch/couch" => Route::WatchCouch`,
  `"/watch/chat" => Route::WatchChat` — all `GET, OPTIONS`.
  Cache `tvState/couchSeats/couchChatLines` and TV fields.
- `"/games" => Route::Games`, `"/game-chat" => Route::GameChat` —
  `GET, OPTIONS`. Cache `games/openGameIdHex/gameChatLines`.
  Game moves/commitments/reveals ride `POST /content/submit`
  (`Route::ContentSubmit`); salts and fleets are never sent except as
  commitments/reveals inside those records.
- `"/calls/turn-credentials" => Route::CallTurnCredentials` —
  `GET, OPTIONS`. Caches TURN credentials in memory only (the cache
  this brief owner-keys).
- Chat data behind badges: `"/messages/recent"`,
  `"/messages/conversations"`, `"/messages/conversation"`,
  `"/messages/submit"` and blob fetch `GET /blobs/<id>`
  (`Route::Blob`, prefix match in `route()`). Badges are computed
  locally from recent messages + per-family `lastEntered` in
  `HouseBadgeStore`; blob bytes are fetched locally.
- `"/photo-posts" => Route::PhotoPosts`,
  `"/photo-comments" => Route::PhotoComments` — `GET, OPTIONS`
  (manifest keeps them declared, plus the local-only `photos.seen`
  marker erase on forget).

Family switching itself has no route (purely local); forgetting is
local sign-in removal (`FamilyStore` record drop), node-side
enrollment untouched. This brief adds no route.

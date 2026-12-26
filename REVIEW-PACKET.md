# REVIEW PACKET — wt-family-neighborhoods-ios @ c634ce7f

STATIC REVIEW ONLY. Nothing in this packet was compiled, installed, or
test-run by the reviewer. This branch was never built in Xcode and no
tests were run (Linux Swift type-check only, per c634ce7f). The reviewer
ran no simulator suite, edited no product code, and merged nothing. Every
verdict below is CONDITIONAL on the Xcode build + full-suite gate
(backlog `ios-family-neighborhoods-xcode-build`). Trio unit under review:
server `ae45729` in `~/tw-family-neighborhoods` + Android `56e2349` in
`~/android-family-neighborhoods` + iOS `c634ce7f` here. Backlog intent:
`hood-apps-no-box-discovery` — each family's box owns its neighborhood
membership; neighborhoods refer to families (not per-member rosters);
the signed roster table is dropped server-side (schema steps 5-7); the
app reads the family's neighborhoods from the box-side family record.

---

## 1. FIRST LINES — SHORTCUT CHECK (BLOCKER)

**BLOCKER S1 — The per-phone local neighborhood list is not gone. It is
a second writer for the box-owned record, with a silent fail-open
fallback.** NO SHORTCUTS is a standing rule (William, Dec 16, 2026).

What the branch does well first, so the blocker is precise: the roster
machinery is fully deleted with no second format left behind —
`RosterPushModel.swift` (deleted), `FamilyRosterBuilder`,
`Digests.neighborhoodRosterDigest` (`TWNBHROSTER`), and
`Client.pushNeighborhoodRoster` / `POST /neighborhood/roster` all have
zero remaining references on `c634ce7f`, matching the server's removal
of `handle_neighborhood_roster` and `identity::neighborhood_roster_digest`
at `ae45729`. `AppModel.rosterPush`, the `RosterPushHost` /
`LettingInHost.rosterPush` / `PeopleHost.rosterPush` requirements, and
every `pushFamilyRosterToNeighborhoods()` call site are gone. That part
has one owner removed cleanly, not shimmed.

The blocker is what remains for the neighborhood list itself:

1. **Persisted per-phone list still exists and is still what the UI
   reads between refreshes.** `FamilyRecord.neighborhoodMemberships`
   (`TinyWeb/Protocol/FamilyStore.swift:39`, Codable, persisted) is
   unchanged as storage. `AppModel.activeFamilyNeighborhoodMemberships`
   (`TinyWeb/UI/AppModel.swift:973`) reads it directly, and tiles,
   Front Door, and hood models consume that value. The box list only
   reaches the screen after `GET /family/neighborhoods` succeeds and
   `FrontDoorModel.take(_:askedWith:)` reconciles it.
2. **Three local writers, one box writer.** The box-authoritative
   writer is `FrontDoorModel.take` (`TinyWeb/UI/FrontDoorModel.swift:108`,
   whole-list replace via `FamilyRecord.memberships(listedByBox:)`,
   `TinyWeb/Protocol/NeighborhoodMembership.swift:62`). But
   `FrontDoorModel.upsertNeighborhoodMembership` (`FrontDoorModel.swift:83`)
   still writes locally on founding (`FrontDoorModel.swift:228`), on
   invite acceptance (`FrontDoorModel.swift:294`), and on both joining
   routes (`TinyWeb/UI/JoiningModel.swift:225,266`, including a staged
   record written before the box registers anything), and
   `FrontDoorModel.forget` (`FrontDoorModel.swift:123`) removes locally.
   The founding/accept upserts are backed by server replies
   (`neighborhood_dataset`), so they are not invented data — but the
   record the user sees after founding or accepting is the phone's
   write, not the box's list, until the next refresh overwrites it.
   That is a second writer for a record whose stated owner is the box.
3. **Silent fallback masks the broken path.** `AppModel.loadNeighborhoods`
   (`AppModel.swift:1666`) swallows HTTP 404 with no error recorded
   (`// A box from before it kept this list`), keeping every saved row.
   The parallel path `rereadPermissions(with:)` (`AppModel.swift:1840`)
   likewise drops a failed read silently (`reread` returns nil). The
   type's own contract says the opposite: `FamilyNeighborhoodsResponse`
   is "the whole list or a failure, never part of it: what it does not
   list leaves the phone" (`NeighborhoodMembership.swift:40`). On 404
   nothing leaves the phone, forever, with no surface. Because the trio
   must land together and pre-change neighborhoods "must be created
   again" (server `ae45729` message), the old-box case this special
   case serves is the case the landing plan already discards.

Required to clear S1: either (a) delete the local writers and the 404
keep so the box list is the only writer and a failed list read is
surfaced like other refresh failures, or (b) get an explicit ruling
that a box-reconciled cache with optimistic founding/accept writes and
a fail-open 404 keep is the intended paradigm — in which case the
intent sentence "no per-phone private neighborhood list" should be
rewritten to say so. As written, the branch does not meet "actually
gone," and meets "no longer the source" only on the happy path.

**BLOCKER S2 — Notice clearing can erase the only copy of a notice for
a family whose box never answered (silent fallback in new code).**
`PhoneModel.handleNotice` (`TinyWeb/UI/PhoneModel.swift`, new) clears
the generic push placeholder when `answers.allSatisfy({ $0.1 != nil })
|| answers.contains(where: { $0.1?.isEmpty == false })`. The comment
says the push's words "stay up while they may be about a family whose
box did not answer," but the second clause defeats it in the mixed
case: family A's box unreachable (`nil`), family B returns one notice
→ placeholder cleared, and if the push was about A its generic
notification is gone with nothing shown in its place. One unreachable
box must not be masked by another box's success. Fix: clear only when
every family answered, or track the placeholder per family.

Non-blocker shortcut notes (checked, not flagged as blockers):
`NeighborhoodMemberRow.familyName` returns `"A family"` for a blank
`household_name` (`NeighborhoodFounding.swift:55`) — a display label
for "not yet heard from," matching the server's "empty when it has not
been heard from" (`neighborhood_member_json`); it invents no state.
`VoIPPushManager.noticeTokenHex` stores the alert token on the call
manager (`PushWake.swift`, new) — nearby-state borrowing, but
`WakesModel` is the single registrar for both tokens, so ownership
stays readable. `AppDelegate` owning `PhoneModel`
(`TinyWeb/UI/NoticeCenter.swift`, new; `TinyWebApp.swift`) moves the
single owner so background pushes can reach it; that follows the
paradigm rather than violating it. No layering violation found:
protocol types stay in `Protocol/`, feature models in `UI/`, and the
new `GET /family/neighborhoods` step is owned by
`AppModel.performRefreshAll` / `rereadPermissions`, not duplicated.

---

## 2. FIRST LINES — NAME-SIGNING FINDING (mandatory)

**The acceptance this app builds DEPARTS from William's Dec 22, 2026
Group 2 ruling (KEYS ONLY). It is justified by the new model and is
not a regression to household-name signing — but it contradicts the
literal ruling and needs William's explicit re-ruling before merge.**

Exact constructions:

| Digest | iOS main (keys-only, `7860d934`) | This branch (`c634ce7f`) | Server `ae45729` |
|---|---|---|---|
| Accept | `SHA256("TWNBHACCEPT\0" ‖ nf(32) ‖ hf(32) ‖ accepted_at u64 LE)` | `SHA256("TWNBHACCEPT\0" ‖ nf(32) ‖ SHA256(neighborhood_name UTF-8) ‖ hf(32) ‖ box_node(32) ‖ accepted_at u64 LE)` | Identical to branch (`identity::neighborhood_accept_digest`) |
| Admit | `SHA256("TWNBHADMIT\0" ‖ nf(32) ‖ hf(32) ‖ admitted_at u64 LE)` | Unchanged, keys-only | Unchanged, keys-only |
| Founding | `SHA256("TWCLANFOUND\0" ‖ nf ‖ SHA256(household_id) ‖ SHA256(neighborhood_name) ‖ founded_at LE)` | Unchanged (already signed the neighborhood name) | Unchanged |

Branch sources: `Digests.neighborhoodAcceptDigest`
(`TinyWeb/Protocol/Digests.swift:1031`), callers
`NeighborhoodFoundingCrypto.clanFoundSignatures` and `.acceptSignature`
(`NeighborhoodFounding.swift:570,623`), fed the neighborhood name from
the invite (`invite.neighborhood_name`, `FrontDoorModel.swift:261`) and
the box key from unsigned `GET /node/info` → `node_pubkey`
(`Client.nodeInfo`). Server verification:
`verify_neighborhood_accept(neighborhood_founder, neighborhood_name,
household_founder, box_node_pubkey, accepted_at, sig)` in
`handle_frontdoor_accept` (family's own box, `frontdoor/routes.rs:918`)
and `handle_neighborhood_found` / `handle_neighborhoods_create`
(founding box verifies against its own node key). The reviewer
recomputed both branch known-answer vectors independently with
`python3`/`hashlib` from the byte layout above: `47b33a…6604`
(nf=`0x11×32`, name=`"Maple Clan"`, hf=`0x22×32`, box=`0x33×32`,
at=`1_800_000_000`) and `36dbbf…5c5a` (nf=`0xAA×32`, box=`0xCC×32`,
at=`1_700_086_401`) both match the iOS tests and `identity.rs:1577`
exactly. The admit vector `29a8f3…2f4a` still matches the keys-only
value on main, confirming admit did not move.

Why this is not the regression the ruling removed: the Dec 22 change
(`7860d934`, "neighborhood approvals sign keys, not names") removed
`SHA256(household_name)` from admit and accept because "it may change
its name" — the **family's** name is an unsigned label. This branch
signs no family name anywhere: `household_name` and
`founding_household_name` are deleted from every wire body (see §4),
the family name now travels only as the box's unsigned
`household_name` display field, and admit stays keys-only. What the
acceptance newly signs is the **neighborhood's** name — which is not
a mutable label in this model: `NeighborhoodIdentity` derives the
shared dataset name from founder + name + household_id, `ClanConfig`
is written once at founding, no rename path exists on the server
branch, and the founding digest already signed the same name before
the ruling. The added `box_node(32)` is a key, and the new model
needs it signed: neighborhoods refer to families by founder key plus
the box that speaks for them, the roster table that used to attest
membership is gone, and `finish_join` (`neighborhood/routes.rs:308`)
pairs boxes only when `box.at.node_pubkey == acceptance.box_node_pubkey`.
An unsigned box key would let any acceptance redirect a family's
pairing. Server `ae45729` makes the identical change and declares the
break ("Neighborhoods made before this must be created again").

Residual risk to name for the re-ruling: signing the name makes every
acceptance worthless if a neighborhood name ever becomes editable,
and it permanently splits accept (name+box signed) from admit
(keys-only) — an asymmetry a future reader will misread as a bug.
The ruling should record why accept differs from admit.

---

## 3. Diff summary vs intent

Single commit `c634ce7f` on `90de8bbd` (= current `main` tip;
merge-base is the parent, so this packet reviews exactly one commit,
31 files, +702/−686). In scope and aligned with the intent:

- **Box-owned membership read:** new `GET /family/neighborhoods`
  (`Client.getFamilyNeighborhoods`), `FamilyNeighborhood` /
  `FamilyNeighborhoodsResponse`, `FamilyRecord.memberships(listedByBox:)`,
  `FrontDoorModel.take`, refresh steps in `AppModel` (subject to S1).
- **Roster deletion:** `RosterPushModel.swift` deleted; `FamilyRosterBuilder`,
  `neighborhoodRosterDigest`, `pushNeighborhoodRoster`, all roster-push
  triggers in `PeopleModel` / `LettingInModel` / `NeighborhoodModel`
  removed; `isFamilyFounder` deleted with its last consumer.
- **Names off the wire:** `founding_household_name` removed from
  `ClanConfig`, `foundNeighborhood`, founding UI flow; `household_name`
  removed from `admitNeighborhoodMember` / `admitHousehold`; display
  switched to derived `familyName` (`FoundingViews`, `NeighborhoodModel`,
  `Street`).
- **Notices (second half of the commit, in the server intent):** dual
  push tokens (`PushPlatform.calls="apns"` / `.notices="apns-alert"`),
  `POST /push/notices` (`Client.takeNotices`, `Notices.swift`),
  `NoticeCenter.swift` (`SystemNoticeCenter` + `AppDelegate`),
  `PhoneModel.handleNotice` / `noticeTokenUpdated`, per-family read
  cursor `FamilyStateManifest.noticesSeenKey` (cleared on forget),
  `Info.plist` +`remote-notification`. Title says "and notices are
  shown" — not scope creep against the server commit, which builds
  the same notice path.

Out of scope / flag: nothing unrelated found. No game, call-media, or
settings behavior changes; `TinyWebApp` only re-homes `PhoneModel`
under `AppDelegate`. The one intent gap is S1: "no per-phone private
neighborhood list" is implemented as a reconciled cache, not a removal.

---

## 4. Field-by-field contract check vs server `ae45729` (`rust/src/api.rs` + route modules)

Every changed write path was read against the server branch's actual
parser, not its docs. "Server reads" lists exactly what the handler
extracts; extra iOS fields would be ignored by `serde_json` lookups,
missing required fields are 400s as noted.

| iOS write (`Client.swift`) | Server parser | Field check | Digest / signature check |
|---|---|---|---|
| `POST /push/register` {`platform`, `token`, `environment`, `device_pubkey?`} via `PushWake.registerBody` | `push/routes.rs:handle_push_register`; `push_platform` requires `platform ∈ PUSH_PLATFORMS` | `platform` now `"apns"` or `"apns-alert"` (`PushPlatform`); both in server `["apns","apns-alert","fcm"]` (`push.rs:37`). `token` non-empty, `environment ∈ {sandbox,production}` with server default `sandbox` — matches `PushWake.apnsEnvironment`. OK | Signed TWREQUEST + enrolled-device resolution (`resolve_push_device`); iOS always sends `device_pubkey` — matches the multi-device 400 rule. OK |
| `POST /push/unregister` {`platform:"apns"`, `device_pubkey?`} (unchanged shape) | `handle_push_unregister` deletes per `(device, platform)` | Only the call token is ever unregistered. The `apns-alert` row is never deleted on token invalidation (`WakesModel.pushTokenInvalidated` clears only `.calls`). Orphaned alert row on the box. NOTE, not a mismatch | OK as far as it goes |
| `POST /push/notices` {`after:Int64`?} (`takeNotices`; `{}` first time) | `push/routes.rs:handle_push_notices`: `after` absent/null → None, `i64` → Some, anything else 400 `"Invalid after"` | iOS omits the key when nil and sends a JSON number otherwise. Response `{notices:[{id,title,text,created_at}], latest}` vs iOS `NoticesResponse{notices:[NodeNotice{id,title,text}], latest}` — `created_at` ignored by Decodable. OK | Signed, enrolled. Server marks returned rows delivered and windows a first ask to the last hour (`push::notices_for`) — the phone's cursor (`noticesSeenKey`) plus `latest` round-trips correctly on paper. UNPROVEN live |
| `GET /family/neighborhoods` (signed, no body) | `family/routes.rs:handle_family_neighborhoods` returns `{neighborhoods:[{dataset, name, status}]}`; store errors are 500, never an empty list | iOS `FamilyNeighborhood{dataset, name}` ignores `status`. Server emits `"active"` (resident member) or `"waiting"` (founder, still pending); iOS shows both as full memberships and builds hood models for them. Contract-compatible JSON, semantic loss. NOTE (see Risks) | Signed member auth; helpers excluded server-side (`lives_here` / founder rules). OK |
| `POST /neighborhoods/create` {`neighborhood_name`, `household_id`, `founded_at`, `signature`, `admit_signature`, `accept_signature`} (`foundNeighborhood`; `founding_household_name` deleted) | `api/datasets.rs:handle_neighborhood_found_create` reads exactly those six; `ClanConfig` (`neighborhood/tables.rs:116`) has no `founding_household_name` and `to_json_value` emits five fields | Exact match. iOS `ClanConfig` decode drops the same field; old payloads carrying it still decode (extra key), new payloads break old apps (required key) — trio-only landing. `household_id` must equal requester hex; iOS sends `memberPubkeyHex`. OK | `signature` over `TWCLANFOUND` (already signs neighborhood name — unchanged); `admit_signature` keys-only (unchanged); `accept_signature` over NEW accept digest verified against the founding box's own node key. iOS fetches that key as `node_pubkey` from unsigned `GET /node/info` on its own box, which for founding is the same box. OK |
| `POST /neighborhood/admit` {`neighborhood_founder_pubkey`, `household_founder_pubkey`, `admitted_at`, `admit_signature`} (`household_name` deleted) | `neighborhood/routes.rs:handle_neighborhood_admit` reads exactly those four | Exact match; no name read or stored. OK | Keys-only admit digest, verified `verify_neighborhood_admit`; signer must be dataset founder. Unchanged from main. OK |
| `POST /frontdoor/inbox/accept` {`invite_id`, `accepted_at`, `accept_signature`} (`family_roster` deleted) | `frontdoor/routes.rs:handle_frontdoor_accept` reads exactly those three; then forwards `household_name` + `box` itself to `POST /d/<dataset>/neighborhood/accept` | Exact match. Server still refuses an unnamed family itself (`invite.invited_household_name.is_empty()` → 400 "Give your family a name first"); iOS guards the same condition locally in `acceptFrontDoorInvite`. The direct `POST /neighborhood/accept` parser (`neighborhood/routes.rs:459`) still requires `household_name` — but that body is built by the family's box, never by this app. OK | Verified `verify_neighborhood_accept(invite.neighborhood_founder, invite.neighborhood_name, requester, own_node, …)`. iOS signs `invite.neighborhood_name` + `node_pubkey` of its own box from `nodeInfo()` — the same key the server checks. OK |

Unchanged-but-relevant: `remove`/`withdraw`/`decline`/`invite` bodies
and digests are untouched and still keys-only. No changed write sends
a family name, a member list, or a roster in any field.

---

## 5. Test-source audit (nothing run; source read only)

Changed test files: `FoundingTests` (+/− net −306 lines),
`NeighborhoodModelTests` (+75), `PhoneModelTests` (+81),
`PushWakeTests`, `CapabilitiesTests`, `DeviceRevokeTests`,
`HoodRemovalPurgeTests`, `HoodTileTests`, `StreetTests`.

**Added / extended:**
- `NeighborhoodModelTests.testEveryPhoneInTheFamilyShowsTheNeighborhoodsTheBoxLists` — box list creates, renames-in-place (model identity preserved), and removes memberships via `refreshAll` / `refreshPermissions`. The core intent test.
- `testABoxThatCannotListNeighborhoodsTakesNoneAway` — malformed bodies (`{}`, missing/empty `dataset`) and a broken route keep saved rows and record a loader error. Good negative coverage; note it enshrines the fail-open behavior flagged in S1.
- `testAListFromBeforeANeighborhoodWasFoundedDoesNotRemoveIt` — stale-answer guard in `take` (`askedWith` id comparison).
- `PhoneModelTests.testANoticeShowsWhatEachBoxSaysOnce` — both boxes asked, each notice shown once, on-screen family suppressed and consumed; `testTheNoticeTokenReachesEveryFamily` — alert token registered to every family's box.
- `PushWakeTests` — `PushPlatform` raw values pinned (`apns` / `apns-alert`), alert register body asserted.
- `StreetTests.testAFamilyNotHeardFromIsStillShown` — blank `household_name` → `"A family"`.
- `FamilyChangesStayHomeTests` (replaces `RosterPushTriggerTests`) — role change, member removal, and letting someone in produce **no** `/d/` traffic. Directly asserts the new ownership.
- Digest vectors updated to the new accept construction (see §2; independently recomputed and matching server `identity.rs`).

**Deleted:** `RosterDigestTests` (3), `FamilyRosterBuilderTests` (4),
and roster-push trigger tests (role-change push, removal push,
non-founder silence, no-clan silence, failure/retry, stale-roster
abort, multi-clan fan-out). These delete coverage of deleted behavior
— correct, not a weakening. **One real coverage loss:** the accept
test in `FoundingRecordTests` dropped its `rolesStatus=500` arm
("nothing is signed from a list the box did not confirm") because the
roster fetch it guarded no longer exists; the replacement asserts the
exact accept body keys (`{invite_id, accepted_at, accept_signature}`,
"who is in the family is not sent"), which is the right new assertion,
but no test now covers "accept proceeds when the family's roles
cannot be read" — that path is simply gone from the code.

**Weakened / skipped:** No `XCTSkip`, `xfail`, or disabled test added.
`CapabilitiesTests.testNoScreenWorksOutWhoMayDoWhat` strengthened
(`isFamilyFounder` now forbidden everywhere; allowlist deleted) and
`DeviceRevokeTests` / `HoodRemovalPurgeTests` migrated from
`isFamilyFounder` to `myFamilyRole`. Fixture `clan_config` JSON across
four files drops `founding_household_name`, tracking the server shape.

**Known-answer vectors:** Admit vector unchanged and still correct.
Both new accept vectors were recomputed by the reviewer from the raw
byte layout (domain, raw keys, `SHA256(name)`, u64 LE) and match iOS
and server literals independently — the expected values are not
self-referential.

---

## 6. Risks and never-live-proven paths — all UNPROVEN

Nothing on this branch is compiled, installed, or live-proven. In
particular:

- **UNPROVEN** — Xcode build of all 31 files, including `NoticeCenter.swift`
  (`UNUserNotificationCenterDelegate` conformance, `@MainActor`
  isolation) and the `AppDelegate` re-homing of `PhoneModel`. Linux
  type-check against Apple-module stand-ins cannot prove this.
- **UNPROVEN** — End-to-end founding, invite acceptance, and founder
  admission against a real `ae45729` box: `node_pubkey` retrieval,
  new accept verification, box pairing in `finish_join`, and the
  recreated-neighborhood requirement (old neighborhoods are invalid;
  no migration path is in this diff).
- **UNPROVEN** — `GET /family/neighborhoods` reconciliation against a
  real box with multiple neighborhoods, a pending (`waiting`) family,
  and two phones in one family; the dropped `status` field means a
  waiting family is displayed as joined (see §4).
- **UNPROVEN** — Notice delivery: APNs alert-token registration,
  background `didReceiveRemoteNotification` wake, placeholder
  replacement, tap-to-family switching, 24-hour notice expiry vs the
  per-phone cursor, and the S2 mixed-failure clearing case.
- **UNPROVEN** — Upgrade behavior: a phone with saved
  `neighborhoodMemberships` meeting a recreated (or not yet recreated)
  neighborhood; the 404 keep (S1) can pin stale rows indefinitely.
- **UNPROVEN** — The full XCTest suite, including the rewritten
  `FoundingTests`; test source was read, never executed.

---

## 7. Verdict

**DO-NOT-MERGE** (conditional on the Xcode gate in all cases).

Blockers: **S1** (per-phone list remains a second writer with a silent
404 fail-open; §1), **S2** (mixed-failure notice clearing erases an
unanswered family's only notification; §1), and the **name-signing
departure** (§2), which is justified by the new model but contradicts
the standing Dec 22 KEYS ONLY ruling and must be re-ruled by William
before it lands. The contract (§4), roster removal, and digest vectors
are otherwise clean and server-matched.

For the trio as a unit: this packet blocks the unit, not just the iOS
leg. Server `ae45729` and Android `56e2349` must not land without this
app (old apps cannot verify the new acceptance; new neighborhoods
require recreation), and this app must not land without the Xcode
build + full suite passing (`ios-family-neighborhoods-xcode-build`)
and the three blockers resolved or explicitly ruled on.

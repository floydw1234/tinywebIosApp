# REVIEW PACKET 2 — wt-family-neighborhoods-ios @ 12a562ad (re-review, Round 2)

## 1. FIRST LINES — SHORTCUT CHECK (BLOCKER SECTION)

**Verdict of this section: NO SHORTCUT BLOCKER FOUND in the Round-2 fix
(12a562ad).** The two Round-1 shortcut blockers (S1, S2) are removed by
deleting the shortcut, not by patching around it — see §2 for the
blocker-by-blocker evidence. What follows is the paradigm check behind
that statement.

STATIC REVIEW ONLY. This branch has never been compiled here. The
reviewer ran no Xcode build, no simulator suite, and no test binary;
nothing below claims a compile or a test pass. Every verdict in this
packet is **CONDITIONAL on the Xcode build + full-suite gate**
(backlog `ios-family-neighborhoods-xcode-build`). Diff reviewed:
`90de8bbd..12a562ad` (iOS main 90de8bbd → fix tip 12a562ad; Round-1 tip
was c634ce7f, fix commits f389a4aa, 567c1f48, 12a562ad). Server contract
checked against `~/tw-family-neighborhoods` at **6af9059**. No code was
edited, nothing was merged, nothing was committed by this review.

Paradigm check (project rule, William Dec 16, 2026 — state ownership,
what a record means, what else a touched function carries):

- **State ownership — one owner, now actually one.** The record "which
  neighborhoods this family is in" is owned by the family's own box
  (`GET /family/neighborhoods`). At 12a562ad the phone has exactly one
  writer of the persisted copy of that record:
  `FrontDoorModel.loadNeighborhoods()`
  ([FrontDoorModel.swift:91](/home/william/ios-family-neighborhoods/TinyWeb/UI/FrontDoorModel.swift:91))
  assigns `record.neighborhoodMemberships = rows` at
  [FrontDoorModel.swift:101](/home/william/ios-family-neighborhoods/TinyWeb/UI/FrontDoorModel.swift:101)
  only from the box's answer, via the pure projection
  `FamilyRecord.memberships(listedByBox:)`
  ([NeighborhoodMembership.swift:61](/home/william/ios-family-neighborhoods/TinyWeb/Protocol/NeighborhoodMembership.swift:61)).
  Every Round-1 local writer is deleted, not bypassed:
  `upsertNeighborhoodMembership` has zero references in `TinyWeb/` or
  `TinyWebTests/`; founding
  ([FrontDoorModel.swift:199](/home/william/ios-family-neighborhoods/TinyWeb/UI/FrontDoorModel.swift:199)),
  accept
  ([FrontDoorModel.swift:267](/home/william/ios-family-neighborhoods/TinyWeb/UI/FrontDoorModel.swift:267)),
  decline
  ([FrontDoorModel.swift:343](/home/william/ios-family-neighborhoods/TinyWeb/UI/FrontDoorModel.swift:343)),
  and both staged joining routes (`JoiningModel`, diff
  c634ce7f..12a562ad) now re-ask the box instead of writing a row first.
  `FrontDoorModel.forget`, `NeighborhoodModel.forgetNeighborhoodLocally`,
  and the "Dissolve / Delete from this phone" local-forget surface are
  gone — there is no longer a phone-only way to make a neighborhood
  disappear, which is exactly right: the box would have resurrected it.
- **What a record means — the neighborhood is its ID, the family is its
  founder key, the name is a label.** `ClanConfig` now carries
  `neighborhood_id` (32-byte hex) instead of `household_id` /
  `founding_household_name`
  ([NeighborhoodFounding.swift:14](/home/william/ios-family-neighborhoods/TinyWeb/Protocol/NeighborhoodFounding.swift:14)),
  matching the server's `ClanConfig::to_json_value` at 6af9059
  (`neighborhood_name`, `neighborhood_founder_pubkey`,
  `neighborhood_id`, `founded_at`, `signature`). Approvals sign the ID
  (full trace in §4). The display fallbacks that remain —
  `NeighborhoodMemberRow.familyName` → `"A family"`
  ([NeighborhoodFounding.swift:61](/home/william/ios-family-neighborhoods/TinyWeb/Protocol/NeighborhoodFounding.swift:61))
  and `NeighborhoodMembership.displayLabel` → `"Neighborhood"`
  ([NeighborhoodMembership.swift:24](/home/william/ios-family-neighborhoods/TinyWeb/Protocol/NeighborhoodMembership.swift:24))
  — invent no state; they label a blank the box itself sends. Not
  shortcuts.
- **What else a touched function carries — checked, two honest
  couplings, neither borrowed-state.** (a) The neighborhood-box member
  list may only *hint* that the family is out;
  `NeighborhoodStaleCheck.isGone`
  ([NeighborhoodFounding.swift:102](/home/william/ios-family-neighborhoods/TinyWeb/Protocol/NeighborhoodFounding.swift:102))
  triggers `FrontDoorModel.askIfLeft`
  ([FrontDoorModel.swift:110](/home/william/ios-family-neighborhoods/TinyWeb/UI/FrontDoorModel.swift:110)),
  which asks the *family's own box* and only that answer removes the
  row. If that ask throws, `loadNeighborhoodMembers` surfaces
  `neighborhoodMembersError` and keeps the row
  ([NeighborhoodModel.swift:124](/home/william/ios-family-neighborhoods/TinyWeb/UI/NeighborhoodModel.swift:124)).
  Cross-scope state is consulted, never borrowed as truth. (b) The
  stale-answer guard in `loadNeighborhoods`
  (`neighborhoodsAsked`/`neighborhoodsTaken`,
  [FrontDoorModel.swift:93](/home/william/ios-family-neighborhoods/TinyWeb/UI/FrontDoorModel.swift:93))
  drops a box answer that arrives after a newer question was answered.
  That is sequencing of the one owner's answers, not a second writer.
- **Silent failure / fail-open defaults — the Round-1 instances are
  gone; the remaining defaults fail closed.** No `404` special case
  exists in `AppModel.swift`, `FrontDoorModel.swift`,
  `NeighborhoodModel.swift`, or `NeighborhoodMembership.swift` (the only
  `404` in AppModel is a status-to-text mapping at line 266). A failed
  list read throws before any mutation (§2, §6). Signature helpers turn
  a bad hex decode into a thrown `invalidPubkey` via `try?` + `guard`
  ([NeighborhoodFounding.swift:595](/home/william/ios-family-neighborhoods/TinyWeb/Protocol/NeighborhoodFounding.swift:595)),
  and the digest layer re-checks length (§4) — a failure stops the
  operation, it never substitutes a value.
- **Duplicated rules / second format — none introduced.** The roster
  format deleted in Round 1 stays deleted (no `TWNBHROSTER`,
  `FamilyRosterBuilder`, `pushNeighborhoodRoster`, or
  `POST /neighborhood/roster` references). `FamilyNeighborhoodsResponse`
  ([NeighborhoodMembership.swift:42](/home/william/ios-family-neighborhoods/TinyWeb/Protocol/NeighborhoodMembership.swift:42))
  is the single decoding of the box's list, and it rejects a listed
  neighborhood with an empty `dataset` as corrupt data
  ([NeighborhoodMembership.swift:50](/home/william/ios-family-neighborhoods/TinyWeb/Protocol/NeighborhoodMembership.swift:50))
  rather than skipping the row.
- **Layering — clean.** Protocol types stay in `Protocol/`
  (`Digests`, `NeighborhoodFounding`, `NeighborhoodMembership`,
  `Client`), feature models in `UI/`, and the refresh step is owned by
  `AppModel.performRefreshAll`
  ([AppModel.swift:1600](/home/william/ios-family-neighborhoods/TinyWeb/UI/AppModel.swift:1600)),
  not duplicated per view.

Non-blocker notes carried to §7: the founding digest still hashes the
neighborhood *name* (server-mandated creation record, not an approval —
§4); `admit` does not carry the box node key (server-mandated — §4);
the permissions re-read path logs a failed neighborhoods read instead
of surfacing it (the refresh path does surface it — §6).

---

## 2. BLOCKER-BY-BLOCKER VERDICTS (Round 1 → Round 2)

### S1 — per-phone neighborhood list as second writer + silent 404 fail-open: **FIXED**

Round 1 (c634ce7f) had three local writers (`upsertNeighborhoodMembership`
on founding/accept/joining, `forget` on decline/forget) against one box
writer (`take`), plus `AppModel.loadNeighborhoods` swallowing HTTP 404
so a missing box answer quietly behaved as "no neighborhoods changed,
keep everything, forever."

At 12a562ad:

1. **The local writers are deleted.** `grep` for
   `upsertNeighborhoodMembership`, `forgetNeighborhoodLocally`, and
   `func forget` in `TinyWeb/` finds only unrelated family/file
   forgetting (`PhoneModel.forgetFamily`, `BackupModel`). Founding no
   longer writes a row from the create reply: it calls
   `try await loadNeighborhoods()` after the box confirms
   ([FrontDoorModel.swift:199](/home/william/ios-family-neighborhoods/TinyWeb/UI/FrontDoorModel.swift:199)).
   Accept does the same
   ([FrontDoorModel.swift:267](/home/william/ios-family-neighborhoods/TinyWeb/UI/FrontDoorModel.swift:267)),
   as does decline
   ([FrontDoorModel.swift:343](/home/william/ios-family-neighborhoods/TinyWeb/UI/FrontDoorModel.swift:343)).
   The joining flow no longer stages a membership row before the box
   registers anything (JoiningModel diff c634ce7f..12a562ad removes both
   `upsertNeighborhoodMembership` calls; the staged record itself is
   removed on failure).
2. **The sole remaining writer is the box answer.**
   `loadNeighborhoods()` is the only assignment to
   `neighborhoodMemberships` in `UI/`
   ([FrontDoorModel.swift:101](/home/william/ios-family-neighborhoods/TinyWeb/UI/FrontDoorModel.swift:101)).
   The only other writer in the codebase is the one-time legacy
   migration `NeighborhoodMembershipStore.migrateLegacyClanRecords`
   ([NeighborhoodMembership.swift:85](/home/william/ios-family-neighborhoods/TinyWeb/Protocol/NeighborhoodMembership.swift:85)),
   which converts pre-existing clan family records into rows on the
   matching home family at store migration time. It does not run on
   refresh, founding, or joining, and it does not compete with the box:
   the next box answer replaces the whole list. This is a data
   migration, not a second writer for the record — noted here so the
   claim "one writer" is exact rather than absolute.
3. **The 404 fail-open is gone.** `FrontDoorModel.loadNeighborhoods`
   throws (`BoxRequestError.notConnected` when there is no signed
   client, otherwise whatever `getFamilyNeighborhoods` throws)
   ([FrontDoorModel.swift:91](/home/william/ios-family-neighborhoods/TinyWeb/UI/FrontDoorModel.swift:91)).
   `TinyWebClient.getFamilyNeighborhoods`
   ([Client.swift:2181](/home/william/ios-family-neighborhoods/TinyWeb/Protocol/Client.swift:2181))
   is a plain `performJSON` GET with no status-code carve-out, so a
   404 from an old box is a `TinyWebClientError.node` throw like any
   other failure. The mutation (`record.neighborhoodMemberships = rows`)
   happens only after a successful decode. §6 covers surfacing.
4. **Reads come from the box record only.** The UI reads the persisted
   copy between refreshes, but that copy is now exclusively the last
   box answer (plus the one-time migration). `InviteAnswers.of` no
   longer consults a saved phone list to decide what an invite offers
   ([NeighborhoodFounding.swift:220](/home/william/ios-family-neighborhoods/TinyWeb/Protocol/NeighborhoodFounding.swift:220)
   area, diff 90de8bbd..12a562ad) — the Round-1 "Add to this phone"
   state, which existed only because the phone kept its own list, is
   deleted with it.

### S2 — handleNotice mixed-failure clearing: **FIXED**

Round 1 cleared the generic push placeholder when *any* family
answered with news, even if another family's box never answered — the
one case where the push might have been about the silent family.

At 12a562ad, `PhoneModel.handleNotice`
([PhoneModel.swift:268](/home/william/ios-family-neighborhoods/TinyWeb/UI/PhoneModel.swift:268))
clears the placeholder only when **no off-screen family is
unanswered**:

```swift
if !answers.contains(where: { $0.0 != onScreen && $0.1 == nil }) {
    await noticeCenter.clear(familyId: nil)
} else if isAppActive {
    noticeCenter.showUnknown()
}
```

([PhoneModel.swift:288](/home/william/ios-family-neighborhoods/TinyWeb/UI/PhoneModel.swift:288))

The mixed case (A answers with news, B unreachable → `nil`) now keeps
the push's own words; if the app is in the foreground — where iOS never
showed the push — the phone puts up its own generic notice instead
(`SystemNoticeCenter.showUnknown`, "Something new in TinyWeb",
[NoticeCenter.swift:47](/home/william/ios-family-neighborhoods/TinyWeb/UI/NoticeCenter.swift:47)
area). The on-screen family is correctly excluded from the veto: it
shows its own news, so the push cannot have been "about" it in any way
the placeholder needs to preserve. The presentation rule changed
consistently with it: `willPresent` suppresses only actual push
triggers, so the locally posted `showUnknown` is not swallowed by the
delegate that used to distinguish them by `userInfo` key.

### Round-1 name-signing departure, re-checked under the Dec 23 ruling: **FIXED**

Round 1's accept signed the neighborhood *name*. At 12a562ad the accept
construction signs the 32-byte neighborhood ID plus the family's box
node key and never the name; the admit/remove/withdraw constructions
likewise sign the ID and never the name. Full field-by-field trace in
§4, including the two places where a literalist reading of the ruling
and the server's construction differ (founding name hash; admit has no
box key) — both are server-mandated, so the app matches the box it must
talk to. No code path in the accept/approval flow compares a
neighborhood ID or name against `""` or silently defaults on failure
(§4).

---

## 3. TEST-SOURCE AUDIT (nothing compiled, nothing run)

**No test was executed for this packet.** The counts and claims below
are from reading the test sources at 12a562ad. They state what the
tests *would* prove if the Xcode gate runs them green.

Exact test-method counts (`grep -c 'func test'`) in the touched areas:

| File | Test methods |
|---|---|
| [FoundingTests.swift](/home/william/ios-family-neighborhoods/TinyWebTests/FoundingTests.swift) | 27 |
| [NeighborhoodModelTests.swift](/home/william/ios-family-neighborhoods/TinyWebTests/NeighborhoodModelTests.swift) | 12 |
| [PhoneModelTests.swift](/home/william/ios-family-neighborhoods/TinyWebTests/PhoneModelTests.swift) | 8 |
| [HoodRemovalPurgeTests.swift](/home/william/ios-family-neighborhoods/TinyWebTests/HoodRemovalPurgeTests.swift) | 14 |
| [P5NeighborhoodTests.swift](/home/william/ios-family-neighborhoods/TinyWebTests/P5NeighborhoodTests.swift) | 9 |

(Whole suite at 12a562ad: 1033 `func test` methods across
`TinyWebTests/*.swift` by the same count. That is a source count, not
a run count.)

What the neighborhood/accept tests would prove, if run:

- **Digest known-answer vectors are independently anchored.**
  `testApprovalDigestsAreTheBoxesOwn`
  ([FoundingTests.swift:9](/home/william/ios-family-neighborhoods/TinyWebTests/FoundingTests.swift:9))
  pins all five constructions (founding, admit, accept, remove,
  withdraw) to hard-coded hex for fixed keys/ID/timestamp, and asserts
  an empty ID throws. This reviewer recomputed all five with an
  independent Python/hashlib implementation of the `identity.rs`
  layouts: all five match the literals in the test, and the founding /
  admit / accept literals also match the server's own pinned vectors
  at `~/tw-family-neighborhoods/rust/src/identity.rs:1591`. The vectors
  are not the app agreeing with itself.
  `testRemainingFoundingDigestVectors`
  ([FoundingTests.swift:49](/home/william/ios-family-neighborhoods/TinyWebTests/FoundingTests.swift:49))
  pins decline and the remote-invite founder digest the same way.
- **S1 failure modes are now covered in the corrected direction.**
  `testEveryPhoneInTheFamilyShowsTheNeighborhoodsTheBoxLists`
  ([NeighborhoodModelTests.swift:261](/home/william/ios-family-neighborhoods/TinyWebTests/NeighborhoodModelTests.swift:261))
  drives a non-founding phone through list-add and list-remove answers
  via `refreshAll`/`refreshPermissions` and asserts the rows and the
  hood model follow the box. `testABoxThatCannotListNeighborhoodsTakesNoneAway`
  ([NeighborhoodModelTests.swift:290](/home/william/ios-family-neighborhoods/TinyWebTests/NeighborhoodModelTests.swift:290))
  answers with `{}`, a missing-`dataset` row, an empty-`dataset` row,
  and a broken route, and asserts the saved rows survive **and**
  `loaderErrors["Neighborhoods"]` is set — this is the Round-1 test
  rewritten: the same "takes none away" behavior, but now with the
  error surfaced instead of swallowed, which is the honest-failure
  half of S1. `testAListFromBeforeANeighborhoodWasFoundedDoesNotRemoveIt`
  ([NeighborhoodModelTests.swift:310](/home/william/ios-family-neighborhoods/TinyWebTests/NeighborhoodModelTests.swift:310))
  covers the stale-answer guard: a held (pre-founding) answer arriving
  late must not remove a neighborhood a newer answer listed, and a
  subsequent fresh empty answer still removes it.
  `testWithdrawingTakesTheNeighborhoodOffOnlyOnceTheBoxAgrees`
  ([NeighborhoodModelTests.swift:332](/home/william/ios-family-neighborhoods/TinyWebTests/NeighborhoodModelTests.swift:332))
  covers withdraw in three stages — hood refuses, hood accepts but the
  family box cannot answer (row stays, error shown), family box lists
  it gone (row goes). `HoodRemovalPurgeTests` (14 tests, renamed in
  Round 2 from the local-forget tests) covers the same ownership from
  the hood side: `testLosingTheNeighborhoodKeepsSingleFamilyRecord`,
  `testNeighborhoodStaysWhileTheFamilysBoxListsIt`, and the
  `testReconcile…` family. The deleted Round-1 tests
  (`testLocalForget…` ×3) are gone with the deleted feature; nothing
  was skipped or weakened to hide them — the replacement tests assert
  the opposite behavior.
- **S2 failure mode is covered.**
  `testAFamilyWhoseBoxIsOffKeepsThePushsOwnWords`
  ([PhoneModelTests.swift:287](/home/william/ios-family-neighborhoods/TinyWebTests/PhoneModelTests.swift:287))
  is the mixed-failure case by construction: family A answers with a
  notice, family B's box is off; it asserts A's notice shows, the
  placeholder is **not** cleared, and — with the app active — the
  generic `showUnknown` fires exactly once, then clears once B has
  answered. `testANoticeShowsWhatEachBoxSaysOnce`
  ([PhoneModelTests.swift:249](/home/william/ios-family-neighborhoods/TinyWebTests/PhoneModelTests.swift:249))
  covers the all-answered clear, the per-family cursor (each notice
  once), and the on-screen exclusion.
- **Request shapes are pinned, not just digests.**
  `FoundingRequestShapeTests` pins the founding-invite body to the
  exact `parse_founding_payload` key set including `neighborhood_id`
  ([FoundingTests.swift:81](/home/william/ios-family-neighborhoods/TinyWebTests/FoundingTests.swift:81)),
  and the founding/accept flows in `FoundingTests` run against
  `PretendBox` end-to-end at source level.

Coverage gaps and weaknesses (would not be proven even by a green run):

1. **No test answers `/family/neighborhoods` with a real HTTP 404.**
   The honest-failure tests use malformed bodies and PretendBox's
   `broken` route (a transport-level failure). The 404-from-an-old-box
   path is the same `performJSON` throw by construction, so this is a
   small gap, but the exact Round-1 regression shape (404 → error
   surfaced, rows kept) is not pinned by a status-specific test.
2. **No test covers the `status` field.** The server sends
   `status: active|waiting` per neighborhood; the app decodes only
   `dataset` and `name` (§5). No test would catch a regression where a
   merely-`waiting` neighborhood is presented identically to an active
   one — currently benign because the server only returns `waiting` to
   the founder who accepted, but it is untested behavior, not verified
   behavior.
3. **No negative digest test for a wrong-length neighborhood ID
   through the `…Signature` helpers** (only through `Digests`
   directly). The helpers rely on `Digests.require32` to throw; a test
   would have to be written against the helper to pin that the throw
   is not accidentally swallowed by a future `try?`.
4. **The post-success `loadNeighborhoods` failure UX is untested**:
   founding/accept/decline call `try await loadNeighborhoods()` inside
   the same `do/catch` that sets `foundingError`, so a successful
   founding followed by a failed list read presents a founding error
   for an operation that succeeded on the box. No test pins either
   behavior; see §7.
5. `P5NeighborhoodTests` (9 tests) and `StreetTests` (20) were barely
   touched in Round 2 (3 and 8 changed lines respectively); they carry
   Round-1 coverage forward unchanged and add nothing for S1/S2.

---

## 4. DIGEST VERIFICATION (William's Dec 23, 2026 ruling)

Ruling: *a neighborhood gets a random 32-byte ID when founded; every
approval signs that ID plus the family's box key; no approval signs a
neighborhood's name; the name is only a label.*

**ID creation.** `NeighborhoodFoundingCrypto.makeNeighborhoodId()`
returns `SodiumKit.randomBytes(count: 32)`
([NeighborhoodFounding.swift:557](/home/william/ios-family-neighborhoods/TinyWeb/Protocol/NeighborhoodFounding.swift:557)
area). Founding generates it on the phone before any signature
([FrontDoorModel.swift:172](/home/william/ios-family-neighborhoods/TinyWeb/UI/FrontDoorModel.swift:172)
area, diff c634ce7f..12a562ad) and sends it as `neighborhood_id` hex.
It is not derived from the name, the founder key, or the dataset —
`f389a4aa` removed the old stand-in (`householdId = memberPubkeyHex`).

**The constructions, field by field** (all in
[Digests.swift:989](/home/william/ios-family-neighborhoods/TinyWeb/Protocol/Digests.swift:989)–1117;
server equivalents in `~/tw-family-neighborhoods/rust/src/identity.rs`
at 6af9059):

| Digest | App construction | Signs name? | Signs box key? |
|---|---|---|---|
| Accept `TWNBHACCEPT\0` | nf (32) ‖ id (32) ‖ hf (32) ‖ box_node (32) ‖ accepted_at u64 LE ([Digests.swift:1039](/home/william/ios-family-neighborhoods/TinyWeb/Protocol/Digests.swift:1039)) | **No** | **Yes** — `boxNodePubkey` |
| Admit `TWNBHADMIT\0` | nf (32) ‖ id (32) ‖ hf (32) ‖ admitted_at u64 LE ([Digests.swift:1017](/home/william/ios-family-neighborhoods/TinyWeb/Protocol/Digests.swift:1017)) | **No** | No (see below) |
| Remove `TWNBHREMOVE\0` | nf (32) ‖ id (32) ‖ hf (32) ‖ removed_at u64 LE ([Digests.swift:1062](/home/william/ios-family-neighborhoods/TinyWeb/Protocol/Digests.swift:1062)) | **No** | No |
| Withdraw `TWNBHWITHDR\0` | nf (32) ‖ id (32) ‖ hf (32) ‖ removed_at u64 LE ([Digests.swift:1082](/home/william/ios-family-neighborhoods/TinyWeb/Protocol/Digests.swift:1082)) | **No** | No |
| Decline `TWNBHDECLIN\0` | nf (32) ‖ hf (32) ‖ SHA256(invite_id) ‖ declined_at u64 LE ([Digests.swift:1102](/home/william/ios-family-neighborhoods/TinyWeb/Protocol/Digests.swift:1102)) | **No** | No |
| Founding `TWCLANFOUND\0` | nf (32) ‖ id (32) ‖ SHA256(neighborhood_name) ‖ founded_at u64 LE ([Digests.swift:998](/home/william/ios-family-neighborhoods/TinyWeb/Protocol/Digests.swift:998)) | Yes — creation record (see below) | n/a |

**Accept/approval compliance.** The acceptance a family signs —
`neighborhoodAcceptDigest`, produced by
`NeighborhoodFoundingCrypto.acceptSignature`
([NeighborhoodFounding.swift:613](/home/william/ios-family-neighborhoods/TinyWeb/Protocol/NeighborhoodFounding.swift:613)
area) from `invite.neighborhood_id`, the family founder key, and the
box node key fetched from `nodeInfo` — signs exactly *ID + household
founder key + box node key + timestamp*, and no name in any form (no
raw name, no name hash). The founder's approval
(`neighborhoodAdmitDigest` via `admitSignature`,
[NeighborhoodFounding.swift:595](/home/william/ios-family-neighborhoods/TinyWeb/Protocol/NeighborhoodFounding.swift:595)
area) signs *ID + household founder key + timestamp*, no name. Remove
and withdraw sign the ID, no name. This matches the ruling for every
approval, and byte-for-byte matches the server's
`neighborhood_accept_digest` / `neighborhood_admit_digest` /
`neighborhood_remove_digest` / `neighborhood_withdraw_digest` /
`neighborhood_decline_digest` at 6af9059 — including decline, which on
both sides signs the invite ID rather than the neighborhood ID (the
invite is the thing being declined; the server resolves it to the
neighborhood).

Two literalist divergences, both server-mandated and therefore **notes,
not app blockers**:

1. **Founding signs the name hash.** `clanFoundingDigest` includes
   `SHA256(neighborhood_name)`. Founding is the creation of the
   neighborhood record, not an approval of a family, and the server's
   `clan_founding_digest` at 6af9059 is identical — the box would
   reject any app that omitted it (`verify_clan_founding` in
   `handle_neighborhood_found_create` and `handle_neighborhood_found`).
   If William's "NO approval signs a name" is intended to extend to
   the founding record itself, the change must be made on the server
   first and the app will follow; as an app-only change it would break
   the contract in §5. The name in the founding digest also cannot be
   changed after the fact — renaming a neighborhood does not re-found
   it — so the practical exposure is "the founding name is bound,"
   not "approvals can be replayed under a new name."
2. **Admit carries no box node key.** The ruling's "ID plus the
   family's box key" is literally true of *accept* (the family's own
   signature). *Admit* is the neighborhood founder's signature, made
   before the family's box is necessarily known to the founder, and
   the server's admit digest has no box field. The app matches the
   server. A ruling that requires a box key in admit is a server +
   app change, not an app fix.

**No `""` comparisons, no silent defaults in the flow.** `grep` for
`== ""` / `!= ""` across `Digests.swift`, `NeighborhoodFounding.swift`,
`FrontDoorModel.swift`, `JoiningModel.swift`, and
`NeighborhoodModel.swift` finds **no comparisons against the empty
string at all** in the accept/approval path (the `== ""` hits in the
repo are in unrelated group/session ID length guards in
`Digests.swift:445`). The neighborhood ID reaches every digest as
`Data` checked by `require32(..., .invalidNeighborhoodIdLength)`
([Digests.swift:1005](/home/william/ios-family-neighborhoods/TinyWeb/Protocol/Digests.swift:1005))
— a wrong-length ID throws `DigestError.invalidNeighborhoodIdLength`;
it is never padded, truncated, or replaced. At the hex boundary, the
`…Signature` helpers decode `neighborhoodIdHex` without an explicit
count check in their `guard`, but a decode failure throws
`invalidPubkey` and a wrong-length decode throws from `require32`
inside the digest — fail-closed both ways (the inconsistency is
cosmetic: the error *name* differs, the failure does not). The box
node key is guarded by `!boxNode.isEmpty` with an explicit user-facing
error (`"Your box did not say who it is…"`,
[FrontDoorModel.swift:170](/home/william/ios-family-neighborhoods/TinyWeb/UI/FrontDoorModel.swift:170)
and the accept twin at line 227) — surfaced, not defaulted.
`FrontDoorInvite.neighborhood_id` is a non-optional `String`
([NeighborhoodFounding.swift:135](/home/william/ios-family-neighborhoods/TinyWeb/Protocol/NeighborhoodFounding.swift:135)
area): an invite without an ID fails decoding instead of defaulting to
the founder key as Round 1's `?? invite.neighborhood_founder_pubkey`
did — that fallback is deleted. `approveFamily`'s
`?? ""` + `guard !family.isEmpty, !name.isEmpty`
([FrontDoorModel.swift:282](/home/william/ios-family-neighborhoods/TinyWeb/UI/FrontDoorModel.swift:282))
defaults a missing value only to immediately reject it with a shown
error; nothing is signed or sent. The founding-invite signature
(`NeighborhoodInviteBuilder`, [NeighborhoodFounding.swift:700](/home/william/ios-family-neighborhoods/TinyWeb/Protocol/NeighborhoodFounding.swift:700)
area) now puts `neighborhoodIdHex` in the remote-invite digest's
household slot, matching the server's `verify_founding_invite`
(household_id = hex of neighborhood_id) — the invite, too, is bound to
the ID, not the name.

---

## 5. CONTRACT CHECK vs SERVER PARSER @ 6af9059

Server sources: `~/tw-family-neighborhoods/rust/src/api/datasets.rs`
(neighborhoods/create), `rust/src/neighborhood/routes.rs` (admit /
accept / remove / withdraw / decline), `rust/src/frontdoor/routes.rs`
(invite / frontdoor accept / decline), `rust/src/family/routes.rs`
(family neighborhoods), `rust/src/identity.rs` (digests). "Changed"
means changed in `90de8bbd..12a562ad`.

| # | App write path (12a562ad) | Server parser @ 6af9059 | Verdict |
|---|---|---|---|
| 1 | `POST /neighborhoods/create` — `foundNeighborhood` ([Client.swift:2411](/home/william/ios-family-neighborhoods/TinyWeb/Protocol/Client.swift:2411)): `neighborhood_name`, `neighborhood_id`, `founded_at`, `signature`, `admit_signature`, `accept_signature` | `handle_neighborhood_found_create` (datasets.rs:1231): requires `neighborhood_name` (trimmed, non-empty, ≤80), `neighborhood_id` via `json_hex_32` (400 otherwise), `founded_at` (defaults to now if absent — app always sends), three 64-byte hex signatures; verifies founding + admit + accept digests (accept against this box's own node key) | **MATCH.** `household_id` and `founding_household_name` removed on both sides. The app's founding accept signature is computed over this box's node key from `nodeInfo`, which is what the server verifies against (`self.primary.node_key()`). |
| 2 | `POST /neighborhood/admit` — `admitNeighborhoodMember` ([Client.swift:2497](/home/william/ios-family-neighborhoods/TinyWeb/Protocol/Client.swift:2497)): `neighborhood_founder_pubkey`, `household_founder_pubkey`, `admitted_at`, `admit_signature` (via `admitHousehold`, [NeighborhoodPlumbing.swift:46](/home/william/ios-family-neighborhoods/TinyWeb/UI/NeighborhoodPlumbing.swift:46) area) | `handle_neighborhood_admit` (neighborhood/routes.rs:221): exactly those four fields; signature verified against the *held* neighborhood ID from the dataset, not a body field | **MATCH.** `household_name` removed on both sides. The ID travels inside the signature only, by design on both sides. |
| 3 | `POST /frontdoor/inbox/accept` — `acceptFrontDoorInbox` ([Client.swift:2573](/home/william/ios-family-neighborhoods/TinyWeb/Protocol/Client.swift:2573)): `invite_id`, `accepted_at`, `accept_signature` | `handle_frontdoor_accept` (frontdoor/routes.rs:822): exactly those three; verifies `neighborhood_accept_digest(nf, invite.neighborhood_id, requester, own node, accepted_at)` from the *stored invite*; forwards `household_name` from the stored invite (not the body) to `/neighborhood/accept` | **MATCH.** `family_roster` removed on both sides (the neighborhood now asks the family's box). Note the server still requires the stored invite's `invited_household_name` to be non-empty (400 "Give your family a name first") — that is invite-delivery state, not a field this body must carry. |
| 4 | `POST /neighborhood/remove` — `removeNeighborhoodMember` ([Client.swift:2450](/home/william/ios-family-neighborhoods/TinyWeb/Protocol/Client.swift:2450)): `neighborhood_founder_pubkey`, `household_founder_pubkey`, `removed_at`, `signature`, optional `peer_node_pubkey` | `handle_neighborhood_remove` + `neighborhood_remove_body` (neighborhood/routes.rs:987): same four required, `peer_node_pubkey` read optionally via `json_hex_32` | **MATCH** (unchanged in Round 2 except the signature now covers the ID, via `removeSignature` with `hood.neighborhood_id`; the wire shape is unchanged and the server verifies against its held ID). |
| 5 | `POST /neighborhood/withdraw` — `withdrawNeighborhoodMember` ([Client.swift:2474](/home/william/ios-family-neighborhoods/TinyWeb/Protocol/Client.swift:2474)): same four fields as remove | `handle_neighborhood_withdraw` (neighborhood/routes.rs:1040): same body parser as remove | **MATCH** (same Round-2 note as #4 — ID enters via the signature). |
| 6 | `POST /frontdoor/inbox/decline` — `declineFrontDoorInbox` ([Client.swift:2590](/home/william/ios-family-neighborhoods/TinyWeb/Protocol/Client.swift:2590)): `invite_id`, `neighborhood_founder_pubkey`, `household_founder_pubkey`, `declined_at`, `signature` | `handle_frontdoor_decline` (frontdoor/routes.rs:1067): reads `invite_id`, `declined_at`, `signature`; verifies the decline digest; forwards the same triple to the hood decline handler | **MATCH.** The two pubkey fields the app sends are not read by this handler (harmless extra fields in a JSON object read by key); the signature covers them via the digest. |
| 7 | `POST /neighborhood/invite` + `POST /frontdoor/inbox/redeem` — `FoundingInvitePayload.body()` / `redeemBody` ([NeighborhoodFounding.swift:368](/home/william/ios-family-neighborhoods/TinyWeb/Protocol/NeighborhoodFounding.swift:368) area): `invite_id`, `neighborhood_name`, `neighborhood_dataset`, `neighborhood_founder_pubkey`, `neighborhood_id`, `founding_box_url`, `target_box_url`, `member_families[{household_founder_pubkey, household_name}]`, `expires_at`, `verifier_hash`, `sealed_payload`, `signature`, optional `invited_household_founder_pubkey` / `invited_household_name`; redeem adds `word_key` | `parse_founding_payload` (frontdoor/routes.rs:73) + `handle_neighborhood_invite` (frontdoor/routes.rs:316, checks `held.id == invite.neighborhood_id`): requires `neighborhood_id` via `json_hex_32` (payload rejected without it), all other fields as the app sends them; `invited_household_name` defaults to `""` server-side when omitted, matching the app's omit-when-empty | **MATCH.** `household_id` → `neighborhood_id` on both sides; sealed payload carries `neighborhood_id` in place of `household_id` on both sides. |
| 8 | `GET /family/neighborhoods` (read) — `getFamilyNeighborhoods` ([Client.swift:2181](/home/william/ios-family-neighborhoods/TinyWeb/Protocol/Client.swift:2181)) decodes `{neighborhoods: [{dataset, name}]}` | `handle_family_neighborhoods` (family/routes.rs:540): answers `{neighborhoods: [{dataset, name, status}]}`; 500 (never an empty list) on store error | **MATCH with a dropped field:** the app ignores `status` (`active`/`waiting`). Decoding tolerates the extra key, so nothing breaks; the consequence is presentational (a `waiting` neighborhood the server deliberately shows only to the accepting founder renders like an active one on that founder's phone). Flagged as a note in §7, not a contract break. |
| 9 | Deleted: `POST /neighborhood/roster`, `family_roster` on accept, roster digest | Server at 6af9059 has no `handle_neighborhood_roster` and no roster digest (removed at ae45729, schema steps 5–7) | **MATCH.** No dangling references on the app side. |
| 10 | Push (changed in the same branch, non-neighborhood): `POST /push/register` with `platform` (`apns` / `apns-alert`, [PushWake.swift:62](/home/william/ios-family-neighborhoods/TinyWeb/Calls/PushWake.swift:62) area) and `POST /push/notices` with optional `after` ([Client.swift:1996](/home/william/ios-family-neighborhoods/TinyWeb/Protocol/Client.swift:1996) area) | Routes exist at 6af9059 (`api/paths.rs:344`); register reads `platform`/`token`/`environment`/`device_pubkey`; notices reads `after` | **MATCH** at field level as far as static reading reaches; the notice *content* contract is the server's `NoticesResponse` shape and was not a Round-1/2 blocker. Included for completeness of "every write path this branch changes." |

No app write path sends a field the parser rejects, omits a field the
parser requires, or signs a digest the parser computes differently.
Every signature requirement above was checked against the digest table
in §4, not just the JSON keys.

---

## 6. PER-PHONE LIST GONE AS A WRITER; loadNeighborhoods FAILS HONESTLY

**Per-phone list as writer: GONE.** Evidence is §2/S1: the only
assignment to `FamilyRecord.neighborhoodMemberships` in the UI layer is
[FrontDoorModel.swift:101](/home/william/ios-family-neighborhoods/TinyWeb/UI/FrontDoorModel.swift:101),
fed exclusively by `GET /family/neighborhoods`. Founding, accepting,
declining, joining (both routes), withdrawing, and hood-side removal
reconciliation all reach the list only by re-asking the family's box
(withdraw and reconcile ask *first* and remove only on the box's
answer). The local-forget feature — the purest form of the per-phone
list as writer — is deleted outright, UI included. The persisted list
on the phone is a cache of the box's last answer (plus the one-time
legacy migration, §2), which is what "the family's own box record lists
its neighborhoods; no per-phone lists" requires: the phone holds a
copy, it does not hold an opinion.

**loadNeighborhoods on failure: honest, not fail-open.** The chain:

1. `FrontDoorModel.loadNeighborhoods()` throws on no-client, transport
   error, HTTP error (404 included — no carve-out anywhere in the
   chain), and decode error, and mutates nothing before the throw
   ([FrontDoorModel.swift:91](/home/william/ios-family-neighborhoods/TinyWeb/UI/FrontDoorModel.swift:91)).
   A failed answer can neither clear nor keep-by-default: the saved
   rows simply remain, explicitly as "the last answer stays."
2. On the refresh path, `AppModel.loadNeighborhoods`
   ([AppModel.swift:1669](/home/william/ios-family-neighborhoods/TinyWeb/UI/AppModel.swift:1669))
   records the error into `RefreshStepContext`, which composes into
   the standard `"Some things could not be loaded: Neighborhoods…"`
   banner and a `loaderErrors["Neighborhoods"]` entry — the same
   surface as every other failed refresh step, and the behavior the
   rewritten test asserts
   ([NeighborhoodModelTests.swift:290](/home/william/ios-family-neighborhoods/TinyWebTests/NeighborhoodModelTests.swift:290)).
   The Round-1 `// A box from before it kept this list` 404 swallow has
   no counterpart at 12a562ad.
3. One softer path, noted not blocked: the permissions re-read
   (`rereadPermissions`, [AppModel.swift:1833](/home/william/ios-family-neighborhoods/TinyWeb/UI/AppModel.swift:1833))
   routes the same throwing call through `reread`, which logs and
   returns nil on failure. It cannot corrupt the list (the throw
   precedes mutation), but a failure that occurs *only* on that path
   is logged, not banner-surfaced, until the next full refresh. This
   is the generic `reread` contract for all permissions re-reads, not
   a neighborhoods special case.

The server side of the contract supports this reading:
`handle_family_neighborhoods` returns 500 on store error with the
comment "Never answered as an empty list: a phone would forget them
all" (family/routes.rs:530 area) — box and phone now agree that "no
answer" and "empty answer" are different statements.

---

## 7. RISKS + NEVER-LIVE-PROVEN PATHS (UNPROVEN)

Everything in this branch is UNPROVEN live. Nothing was compiled,
installed, or run against a real box by this review, and per the
request history the branch itself has only had Linux Swift
type-checking. Specifically:

- **UNPROVEN — Xcode build and full suite.** The gate
  `ios-family-neighborhoods-xcode-build` is still owed. Swift
  type-checking does not prove the Xcode target compiles (asset
  catalogs, entitlements, PushKit/CallKit registration), links, or
  that any of the 1033 source-counted tests pass. The verdict in §8 is
  conditional on this gate.
- **UNPROVEN — founding with a real 32-byte ID end-to-end.** No live
  founding against a box at 6af9059 was observed. The digest vectors
  agree three ways (app test literals, server `identity.rs` literals,
  this reviewer's independent recomputation), but the signed round
  trip (create → clan config stored → family list reflects it) has
  never been executed.
- **UNPROVEN — accept-before-admit and admit-before-accept orderings
  against the live box**, including the `awaiting_founder` presentation
  of the ignored `status` field (§5 #8): a waiting neighborhood will
  appear in the founder's list with no visual distinction from an
  active one until the hood dataset syncs. Benign by server design
  (only the accepting founder sees `waiting`), never exercised live.
- **UNPROVEN — old-box behavior.** Against a box without
  `/family/neighborhoods`, every refresh will now record a
  "Neighborhoods could not be loaded" error indefinitely (by design —
  the trio lands together and old neighborhoods "must be created
  again" per the server landing note). Correct per the paradigm, but
  the user-facing consequence (a permanent refresh banner on a mixed
  fleet) has never been seen live.
- **Risk — post-success list failure reads as operation failure.**
  Founding/accept/decline run `try await loadNeighborhoods()` inside
  the `do/catch` that sets `foundingError`
  ([FrontDoorModel.swift:199](/home/william/ios-family-neighborhoods/TinyWeb/UI/FrontDoorModel.swift:199),
  [FrontDoorModel.swift:267](/home/william/ios-family-neighborhoods/TinyWeb/UI/FrontDoorModel.swift:267),
  [FrontDoorModel.swift:343](/home/william/ios-family-neighborhoods/TinyWeb/UI/FrontDoorModel.swift:343)).
  If the box mutation succeeded but the list read then fails, the user
  is told the founding/accept/decline failed; the next successful
  refresh silently corrects the list. Not a correctness or ownership
  defect — the box's record is right — but a misleading surface, and
  untested (§3 gap 4). Worth a follow-up, not a blocker.
- **Risk — `FrontDoorInvite.neighborhood_id` is non-optional.** Any
  inbox payload from a pre-6af9059 box (or a stored row written by an
  older build) that lacks `neighborhood_id` will fail to decode the
  invite rather than default it. Fail-closed and consistent with the
  trio-lands-together plan, but a mixed-fleet inbox would show a
  decode failure where Round 1 showed a (wrong) default. UNPROVEN
  against any real stored data.
- **UNPROVEN — push/notice delivery.** `handleNotice`'s corrected
  clearing logic, the new `apns-alert` token registration, and
  `showUnknown` foreground behavior have only source-level tests
  (PhoneModelTests with a fake shade). No APNs delivery, no background
  wake, and no CallKit interaction was exercised.
- **UNPROVEN — migration.** `migrateLegacyClanRecords` converting real
  on-disk family stores from pre-branch builds has never run against a
  real store in this review; a bad conversion would only be caught by
  the owed Xcode suite plus device testing.

---

## 8. FINAL VERDICT

**MERGE-WITH-NOTES (conditional on the Xcode gate)** — S1 and S2 are
fixed by deleting the second writer and the mixed-failure clear rather
than patching them, the accept/approval constructions sign the 32-byte
neighborhood ID (plus the box node key on accept) and never the name in
exact agreement with the server at 6af9059, and every changed write
path matches that server's parser field-by-field; the notes are the
server-mandated founding name hash and admit-without-box-key (§4), the
dropped `status` field (§5 #8), the log-only re-read path (§6), and the
post-success error surface (§7), none of which block this app merging
once the Xcode build + full suite passes.

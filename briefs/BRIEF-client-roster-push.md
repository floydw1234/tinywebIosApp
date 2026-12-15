# BRIEF — Client roster push, iOS slice

Repo: tinywebIosApp. Work in worktree `~/ios-rosterpush`, branch
`wt-rosterpush` (from HEAD `f91de70`, the founding lineage). The merge
to Mac main happens later; this slice does not merge, push, or install.

Problem: today the server derives a family's neighborhood roster at
founding/accept time (`record_family_home` in `api.rs`). When the
family's membership changes afterwards (member added, member removed,
role change), the copy stored in the hood dataset goes stale, so hood
access for new members never appears and removed members keep it. This
slice makes the founder's phone push the refreshed roster.

## CONTRACT (copied from the server parser — field-by-field, no invented names)

Source of record: `~/TinywebRust/rust/src/api.rs` —
`handle_neighborhood_roster`, `parse_family_roster_body`,
`family_roster_json`; digest in `~/TinywebRust/rust/src/identity.rs` —
`neighborhood_roster_digest` / `verify_neighborhood_roster`
(`NEIGHBORHOOD_ROSTER_DOMAIN`). Server is not changed by this slice.

### Route

- `POST /neighborhood/roster` on the hood dataset. From the app:
  `POST <hoodBase>/neighborhood/roster`, where `hoodBase` is
  `<primary base>/d/<dataset>` (default dataset `hood`), built with the
  existing `NeighborhoodFoundingURLs.hoodBase(from:dataset:)`.
- Hood dataset only: on a non-neighborhood dataset the server answers
  `404 {"error":"Not Found in the neighborhood"}`.

### Request body (exact fields the parser reads)

Top level (JSON object):

| Field | Type | Parser | Failure |
|---|---|---|---|
| `household_founder_pubkey` | string, hex, 64 chars (32 bytes) | `json_hex_32(&body, "household_founder_pubkey")` | `400 {"error":"Missing or invalid household_founder_pubkey"}` |
| `family_roster` | object, required | `body.get("family_roster")`; absent or `null` → error | `400 {"error":"Missing or invalid family_roster"}` |

`family_roster` object:

| Field | Type | Parser | Failure |
|---|---|---|---|
| `member_pubkeys` | array of strings, each hex 64 chars (32 bytes); count 1…256 | `raw.get("member_pubkeys")` array; each entry `hex_decode_32` | `400 {"error":"Missing or invalid family_roster.member_pubkeys"}` |
| `updated_at` | JSON number, unsigned 64-bit | `raw.get("updated_at").as_u64()` | `400 {"error":"Missing or invalid family_roster.updated_at"}` |
| `signature` | string, hex decoding to exactly 64 bytes | `raw.get("signature")` → `hex_decode` filtered to `len == 64` | `400 {"error":"Missing or invalid family_roster.signature"}` |

No other body fields are read. A body that is not valid JSON answers
`400 {"error":"Invalid JSON body"}`.

### Digest and signature (exact)

```
digest = SHA256(
    "TWNBHROSTER\0"              // 12 bytes: TWNBHROSTER + NUL (NEIGHBORHOOD_ROSTER_DOMAIN)
 || household_founder             // 32 raw bytes
 || member_count (u64 LE)         // count AFTER sort + dedup
 || member pubkeys (32 bytes each, sorted ascending byte order, deduplicated)
 || updated_at (u64 LE)
)
signature = Ed25519 sign(digest) with the household founder's MEMBER
            secret key, hex-encoded (128 chars) in `family_roster.signature`.
```

The server verifies with `verify_neighborhood_roster(household_founder,
member_pubkeys, updated_at, signature)`; on failure it answers
`401 {"error":"Invalid family roster signature"}`. Because the digest
sorts and deduplicates, the client sends the member list already
sorted and deduplicated; the wire order then equals the digest order.

### Authorization and freshness (server-enforced)

- The household must already be a member of that neighborhood: the
  server looks up `neighborhood_member_get(household_founder)` and
  requires `status == "active"`, else
  `403 {"error":"Only a member household founder may push a family roster"}`.
  A store error answers `500 {"error":"Internal error"}`.
- Freshness: if a roster is already stored and the pushed
  `updated_at <= existing.updated_at`, the push is refused with
  `409 {"error":"Family roster is not newer than the stored roster"}`.
  The client must therefore send a fresh `updated_at` (unix seconds,
  `UInt64(Date().timeIntervalSince1970)`) on every push, including
  retries.

### Success response

`200` with `family_roster_json`:

```json
{
  "household_founder_pubkey": "<hex 64>",
  "member_pubkeys": ["<hex 64>", ...],
  "updated_at": 0,
  "signature": "<hex 128>"
}
```

### Authentication note

`handle_neighborhood_roster` does not call `authenticate` and does not
require TWREQUEST headers — the founder body signature above is the
only proof (same body-signature pattern as admit/accept; the server's
own test pushes with a bare request). The iOS client still sends the
request signed (TWREQUEST, `signed: true`) like its sibling hood
mutations (`admit`/`remove`/`withdraw`); those headers are ignored by
this handler and harmless.

### Roster content (what the list must contain)

The server's own derivation (`primary_family_member_pubkeys`) is:
active, non-removed members whose membership kind is Resident —
helpers never propagate to a neighborhood. The client mirrors that
from its loaded `GET /family/roles` state (`familyRoles`): every entry
whose `membershipKind` is not `helper`, with the household founder
always included (the stored roster always includes the founder when
written via the API). Role itself is not part of the roster — only
member pubkeys are.

## Build (iPhone only this slice)

1. **Roster building + signing (pure, testable).** Add
   `Digests.neighborhoodRosterDigest(householdFounderPubkey:memberPubkeys:updatedAt:)`
   byte-identical to `identity::neighborhood_roster_digest`, a roster
   builder that turns `[FamilyMemberRole]` + founder hex into the
   sorted, deduplicated resident member hex list, and a payload
   builder that signs the digest with the founder member key and
   emits exactly `{household_founder_pubkey, family_roster:
   {member_pubkeys, updated_at, signature}}`.
2. **Client route.** Add `TinyWebClient.pushNeighborhoodRoster(...)`
   posting that body to `/neighborhood/roster` on a hood-dataset
   client, decoding the `family_roster_json` success shape.
3. **Trigger points.** When the signed-in founder manages their home
   family and a membership change completes, push the current roster
   to every neighborhood the family belongs to (every local clan
   record, `families.filter { $0.isClan }`):
   - member added: a join approval completes (`approveNearbyJoin`);
   - member removed: `removeFamilyMember` succeeds;
   - role change: `setFamilyRole` completes and roles are re-fetched.
   The push runs after the change and after roles are re-fetched, so
   the roster reflects the box's confirmed state. No clan records →
   no push, no error.
4. **Founder only.** Never push from a non-founder account:
   `isFamilyFounder` must be true and the active family must not be a
   clan record (you manage the home family, you push to its
   neighborhoods). Non-founders get no push and no push UI.
5. **Failure surface, never silent.** A failed push (any neighborhood)
   sets a visible error in People & permissions with the server's
   reason and a Retry button that re-pushes the current roster. A
   successful push clears it. The membership change itself still
   succeeds — the roster error is shown alongside, not instead of it.
6. Follow the House design language (Liquid Glass, existing view
   patterns). No new tabs.

## Proof bar

Unit tests for: digest vectors matching the server (one vector
recomputed by hand in the test from the byte layout), roster building
(sort/dedup, helper exclusion, founder inclusion, invalid-key
rejection), the signing payload (exact body keys, signature verifies
against the digest), and the push trigger points (founder pushes to
each clan after role change/removal/approval; non-founder and
no-clan cases push nothing; a failed push surfaces with retry).
Existing suite stays green with exact counts. Build/test with
`xcodebuild` on this machine if it can; if the toolchain cannot run
here, say so plainly in the report and leave the suite run for the Mac.

## Report

Write `~/worker-logs/rosterpush-ios-report.md`: what was built, the
ROUTES table (exact request fields checked field-by-field against
`api.rs`/`identity.rs`), test counts, deviations from this brief,
risks/unproven paths, and the note that the merge to Mac main happens
later. Commit on `wt-rosterpush`. Do not merge, do not push, do not
install.

# BRIEF — hide removed families from the iOS app (record stays on the box)

Backlog: `hood-removed-families-hidden-in-apps` (p2). Branch: `wt-hoodhide-removed`
in tinywebIosApp. Decision recorded in ~/workspace/tinywebrust/design-decisions-log.md
(2026-12-22 13:33 entry).

## The decision (William, Dec 22, 2026, verbatim)

"Hide removed families from the app entirely (record stays on the box)".

Context: William removed the Lab family from the Dev neighborhood, and the
neighborhood UI then showed "Lab — removed". He chose: the app stops displaying
families whose membership status is `removed`, everywhere a neighborhood's
family list is shown — the neighborhood home family list AND the Front Door
family-management list.

The record does NOT change. The signed removal record (tombstone) stays on the
box permanently: it is the founder-signed proof of removal, and roster sync
re-verifies it. The box API keeps returning the tombstone. Only the app's
display derivation filters it out.

## The one owner

`NeighborhoodMembersViewState.make` in `TinyWeb/UI/NeighborhoodModel.swift` is
the single place both surfaces derive what they may show
(`NeighborhoodMembersSurface.neighborhoodHome` via House.swift,
`.frontDoor` via FoundingViews.swift). The filter belongs THERE, at the shared
derivation — not in either view, and not in the stored `neighborhoodMembers`
state.

Inside `make`, derive the display list once — the member rows whose
`status != "removed"` — and build every field of the returned state from that
list (`members`, and `removableMembers` which already only admits
active/pending rows). Both surfaces get the same rule because both call `make`.

Do NOT filter the raw state: `NeighborhoodStaleCheck`, the street
(`Street.houses`, already active-only), admission completion, and roster
pushes all consume the full roster including tombstones, and must keep doing
so — a removed family's tombstone is exactly what the stale check and sync
reason about. Before changing anything, verify every consumer of the view
state's `members` uses it for display/management UI only; if any non-display
logic consumes it, STOP and report that instead of silently changing its
behavior.

## ROUTES (copied from the box parser, TinywebRust rust/src/api/paths.rs)

The two responses whose `members` rows feed `make` (the model merges both
before deriving the view state). Neither route changes; both keep returning
removed rows.

- `GET /neighborhood/members` — Route::NeighborhoodMembers — "member households of this dataset."
- `GET /neighborhood/clan` — Route::NeighborhoodClan — "clan-config + member households."

## Test

Add a test (alongside the existing view-state tests in
TinyWebTests/FoundingTests.swift) proving: a roster containing an `active`
family, a `pending` family, and a `removed` family derives, for BOTH surfaces,
a view state whose `members` contains the active and pending families and not
the removed one. Gate: GitHub CI iOS Tests run on the branch must pass.

## No shortcuts (William, Dec 16, 2026)

No shortcuts or weak shims: no special cases fitted to one setup, no
cross-scope state borrowed because it is nearby, no second writer or second
format for a record, no silent fallback masking a broken path, no copy-pasted
rule where one owner belongs (in particular: NO per-screen/per-view filter —
one filter at the one owner). If the only way to make it work is a shortcut,
the model is wrong — fix the model and say so in the report.

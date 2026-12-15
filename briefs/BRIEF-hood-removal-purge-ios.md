# Brief: Neighborhood removal purge (iOS app side)

Worktree: `~/ios-purge` on branch `wt-purge`, based on app main
`e34b593`. Backlog item: `hood-removal-purge` (app side only; the
coordinator builds on the Mac — no Xcode in this worktree).

## Problem (verified live by William, Dec 15, 2026)

The phone shows a neighborhood that no longer exists on the box,
and there is no way to remove it from the phone:

- The Withdraw button renders only when the box member list shows
  his family active (`AppModel.canWithdrawFromNeighborhood` reads
  `neighborhoodMembers`). When the box has lost the neighborhood,
  the member list never shows his family active, so the button
  never appears.
- As neighborhood founder he has no dissolve/delete action at all.
- The stale local neighborhood record also hides the "Start a
  neighborhood" card (`FrontDoorView` shows `FoundNeighborhoodCard`
  only when no local family record `isClan`), so he cannot found a
  new neighborhood either.

## Fix

### 1. Local forget (no server round-trip)

Whenever the app displays a neighborhood (the active local family
record `isClan`), the neighborhood membership area
(`NeighborhoodMembersCard` at the Front Door) offers a local-forget
action:

- Wording: "Delete this neighborhood from this phone"; for the
  neighborhood founder, "Dissolve neighborhood". The behavior is
  identical either way.
- The action is shown whenever a neighborhood is displayed. It is
  NOT gated on the box member list, founder status on the box, or
  `canWithdrawFromNeighborhood`.
- On confirm it removes, locally and immediately:
  - the local neighborhood (clan) `FamilyRecord` from `FamilyStore`;
  - every cached neighborhood surface for it: the member list,
    the cached neighborhood config/name, and — when the neighborhood
    was the active family — the per-family surfaces loaded from it
    (people, bulletin/groups and messages, photos, events and
    RSVPs), reusing the existing per-family teardown, plus that
    record's on-disk group-session state file.
- Afterwards the neighborhood is gone from the phone, the phone
  switches to the next remaining family (its home family), and the
  "Start a neighborhood" card returns (its gate is: family founder,
  not in a neighborhood, and no local neighborhood record).
- If a server endpoint exists for the action (see ROUTES), it is
  fired best-effort AFTER the local removal, using the identity,
  client and founder keys captured before the removal. Its failure
  must never block or roll back the local forget, and is not shown
  as an error.

### 2. Reconcile on load

When the app loads the neighborhood member list / neighborhood
state from the box (`AppModel.loadNeighborhoodMembers`), and the
box answers successfully but reports no such neighborhood — the
neighborhood state has no neighborhood config — or this family is
not on the member list as an active or pending member, the app
drops the stale local neighborhood record the same way as the
local forget.

- Reconcile only ever runs on successful box answers. A failed
  load (offline, box error) never removes anything.
- The removal is applied on load, but it is not a silent vanish:
  a plain-language notice is left where the user will see it
  (the founding notice, which the returned "Start a neighborhood"
  card shows): the neighborhood is no longer on the box, so it was
  removed from this phone, and they can start or join one again.

### 3. Copy

All user-facing copy is plain and jargon-free. The word is
"neighborhood"; "clan" never appears in user-facing strings (it
stays only as the internal storage/code name).

## ROUTES

Route strings copied from `TinyWeb/Protocol/Client.swift` (the
hood calls run on the neighborhood dataset base built by
`NeighborhoodFoundingURLs.hoodBase`, e.g. `<box>/api/d/hood`).
No route is invented; the local forget itself needs none of them.

Calls the changed code makes:

- `GET /neighborhood/members` — `TinyWebClient.getNeighborhoodMembers()`
  in `TinyWeb/Protocol/Client.swift`:
  loads the member list; a successful answer drives reconcile.
- `GET /neighborhood/clan` — `TinyWebClient.getNeighborhoodClan()`
  in `TinyWeb/Protocol/Client.swift`:
  loads the neighborhood config; a successful answer with no
  neighborhood config drives reconcile.
- `POST /neighborhood/withdraw` — `TinyWebClient.withdrawNeighborhoodMember(...)`
  in `TinyWeb/Protocol/Client.swift`:
  the best-effort server call fired after a local forget. There is
  no dissolve/remove-own-neighborhood route in `Client.swift`
  (`POST /neighborhood/remove` removes another family and is not
  used here), so withdraw is the closest existing endpoint; its
  failure is ignored by design.

## Tests

New unit tests (TinyWebTests) cover:

- local forget removes the local neighborhood record and unblocks
  founding (no neighborhood record remains, the home family is
  active again, the "Start a neighborhood" gate passes);
- reconcile drops the record when the box says there is no
  neighborhood (and when this family is not a member), leaving the
  plain-language notice;
- local forget succeeds while the best-effort server call fails.

## Out of scope

- Any server/box change (a true dissolve endpoint, box-side
  cleanup). The phone-side forget must work with the box exactly
  as it is today, including a box that has lost the neighborhood.
- Changing withdraw/remove semantics for the healthy case; the
  existing Withdraw and Remove flows stay as they are.

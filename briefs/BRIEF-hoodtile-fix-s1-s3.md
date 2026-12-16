# Brief: hoodtile re-review fixes S1–S3 (model level)

Source packet: `~/worker-logs/review-hoodtile-recheck-report.md` — fresh
re-review of `wt-hoodtile` @ `82d739b`, verdict CHANGES-REQUESTED (BLOCKED
on shortcuts S1–S3). This brief fixes exactly those three blockers, at the
model level, per the packet's fix direction. Tile/switcher behavior the
re-review passed is not touched. No new flags fitted to one case.

## S1 — Hood refresh consults one step-list rule owned by AppModel

Today `performRefreshAll()` re-aims `signedClient` at the hood and still
runs Family settings (`GET /household/config`) and Household members
(`GET /household/devices`), while `NeighborhoodLoadSet` sits unused as a
second copy of the rule. Fix: `performRefreshAll()` builds its step list
from the view context (`isInNeighborhoodView`, captured at entry) — hood
mode drops the Family-settings and Household-members steps; home mode is
unchanged. `NeighborhoodLoadSet` is deleted (no dead second copy); the
fitted tests are replaced by transport assertions on the real paths
(`/household/config`, `/household/devices` not called in hood mode), and
`keepingCachedClanHouseholdName` goes with the step that needed it.

## S2 — Leaving the hood view is symmetric with entering

Today `enterNeighborhood` swaps the global `signedClient` and refreshes,
but `leaveNeighborhoodView()` only restores the backup client — hood
state stays on the home screens. Fix: new AppModel-owned
`leaveNeighborhoodViewAndReloadHome()` = restore home client + clear
hood-only caches + reload home state (`refreshAll()`), mirroring
`switchFamily` / `removeLocalNeighborhoodMembership`. The synchronous
`leaveNeighborhoodView()` stays as the internal restore primitive for
callers that already reload or tear down themselves (`switchFamily`,
`activateFamily` via `clearPerFamilyUIState`, `removeLocal…`). A
`drainInFlightRefresh()` in AppModel keeps a context switch's reload from
being satisfied by the previous context's coalesced refresh.

## S3 — Migration failure surfaces loudly

Today bootstrap runs `try? …migrateLegacyClanRecords…` in silence. Fix:
`do/catch` — on failure, surface a plain-words `errorMessage` (via
`FriendlyError`) naming the failed move and the reopen-to-retry, and
re-surface it after the launch `refreshAll()` whose success tail would
otherwise clear it. Bootstrap continues; migration retries next launch.

## Hierarchy fit — who owns what

AppModel is the single owner of `signedClient`, `homeSignedClientBackup`,
`isInNeighborhoodView`, `activeNeighborhoodMembership`, `inFlightRefresh`,
and the refresh step list. `NeighborhoodMembership` stays a pure record
on the home `FamilyRecord` (enrollment keys, box URL, memberships);
`NeighborhoodMembershipStore.migrateLegacyClanRecords` stays the throwing
migration; AppModel.bootstrap owns surfacing its failure. Hood-only
published caches (`neighborhoodMembers`, `cachedClanConfig`) are cleared
by the leave-and-reload path that exits the hood context. No state moves
across scopes; no second writer or second copy of any rule is added.

Out of scope (packet's non-blocking notes, deferred — user scoped this
fix to S1–S3 exactly): `NeighborhoodPolicy.isClan` parameter rename,
`neighborhoodName` duplicated truth, first-membership home load.

## Verification

Swift cannot compile on this Linux host — plainly: no Swift compile, no
Mac run, no simulator here. Scripted probes run foreground with exact
counts. The full `TinyWebTests` suite on a Mac gates any merge.

## ROUTES

Verbatim excerpts from the box parser, `~/TinywebRust/rust/src/api.rs`
(`route()` path mappings, lines 1146 / 1150 / 1199–1220; methods
1337–1347). This fix adds no routes and changes no client paths; the
hood refresh simply stops calling `/household/config` and
`/household/devices` against the hood dataset.

```rust
        "/household/devices" => Route::HouseholdDevices,
        "/household/config" => Route::HouseholdConfig,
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
        "/frontdoor/inbox/deliver" => Route::FrontdoorDeliver,
        "/frontdoor/inbox/redeem" => Route::FrontdoorRedeem,
        "/frontdoor/inbox" => Route::FrontdoorInbox,
        "/frontdoor/inbox/accept" => Route::FrontdoorAccept,
        "/frontdoor/inbox/decline" => Route::FrontdoorDecline,
        "/frontdoor/inbox/declined" => Route::FrontdoorDeclined,
        "/neighborhood/members" => "GET, OPTIONS",
        "/neighborhood/admit" | "/neighborhood/accept" => "POST, OPTIONS",
        "/neighborhood/found" | "/neighborhood/remove" | "/neighborhood/withdraw"
        | "/neighborhood/decline" | "/neighborhood/invite" | "/neighborhood/roster" => "POST, OPTIONS",
        "/neighborhood/clan" => "GET, OPTIONS",
        "/neighborhood/visit/knock" | "/neighborhood/visit/admit" | "/neighborhood/visit/deny"
        | "/neighborhood/visit/leave" | "/neighborhood/visit/revoke" => "POST, OPTIONS",
        "/neighborhood/visits" => "GET, OPTIONS",
        "/frontdoor/inbox" => "GET, OPTIONS",
        "/frontdoor/inbox/deliver" | "/frontdoor/inbox/redeem" | "/frontdoor/inbox/accept"
        | "/frontdoor/inbox/decline" | "/frontdoor/inbox/declined" => "POST, OPTIONS",
```

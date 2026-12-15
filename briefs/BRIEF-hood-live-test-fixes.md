# Brief: Hood live-test fixes (Williams live test, Dec 15, 2026)

Worktree: `~/ios-hoodux` on branch `wt-hoodux`, based on `HEAD` of
`~/ios-founding-review` (`wt-foundingios`, founding lineage).
Note: the wave-1 branches (`wt-street`, `wt-foundingnext`,
`wt-rosterpush`, `wt-wording`) are not merged into this base; the
Mac merge happens later. Fix 4 therefore cherry-picks the Street
slice (`181d564`, `21a11ac` — both rooted directly on this base)
into this worktree so the porch fix lands on the code Williams
tested; the Mac merge must take this worktree's Street files (or
resolve in favour of the no-porch model) instead of re-adding the
porch entry points.

## Fix 1 — Invite gate

Williams ruling: neighborhood invites check NEIGHBORHOOD founder
status only; family (household) founder status must not matter.
`AppModel.inviteFamilyToNeighborhood` currently pre-gates on
`isFamilyFounder` ("Only a family founder can invite another
family.") before it ever checks the neighborhood founder key on
the clan config. Remove the family-founder pre-gate (and its copy);
the existing clan-config check ("Only the neighborhood founder
can send invites.") becomes the one gate. `showsNeighborhoodInviteTools`
must likewise not require family-founder status on the home side.
Accept/decline/redeem of an invite by the invited family are out
of scope and keep their current gates.

## Fix 2 — Front Door placement

House design: Front Door = join + founder inbox + membership.
The invite / membership-adding UI must live at the Front Door, not
the home screen. Currently `HouseView` (home) embeds
`NeighborhoodMembersCard` in clan context, and that card nests the
invite card; `FrontDoorView` only shows the invite card in home
context. Move `NeighborhoodMembersCard` from `HouseView` to
`FrontDoorView` (clan context), remove the home-screen entry, keep
the flow itself (roster, remove, withdraw, invite) identical.

## Fix 3 — Bulletin label

In the neighborhood, the bulletin board is labeled "Living Room".
It must read as the bulletin board, not a room from the house.
The neighborhood card and the bulletin screen title read
"Bulletin Board" in clan context; the home (household) context
keeps "Living Room". The bulletin flow itself does not change.

## Fix 4 — Street

Remove per-house porch photo/chat entry points: houses carry NO
separate photos/chat; the bulletin board is the one shared chat
place. `StreetEntryPoint` (porch / community board / block-party
board) is removed; a house presents knock/visit only (its header
and a visit, with shared chat on the Bulletin Board). The user's
own house is not presented as a visitable porch entry: it shows on
the Street marked as yours but is not a tappable visit link.

## Trace — family-configuration load errors in neighborhood context

`refreshFamilyConfig` runs against the active family's signed
client, so in clan context `GET /household/config` goes to the hood
dataset base. Determine whether that targeting is wrong (fix it) or
whether the failures are the known server auth issue (separate
server fix in flight). Evidence goes in `~/worker-logs/hoodux-report.md`;
do not retarget to the primary (home) base without evidence, since
the home config carries the home household's name and app gates.

## Tests

- Invite gate: neighborhood founder who is NOT family founder can
  invite; non-neighborhood-founder cannot.
- Front Door placement: invite/membership UI is at the Front Door,
  not the home screen (model/placement assertions as runnable here).
- Bulletin label: clan bulletin reads "Bulletin Board".
- Street model: no porch spaces; own house not visitable.
- Existing suite green where runnable here. Swift/XCTest cannot
  run on this Linux host (no `swift`/`xcodebuild`); the Mac run is
  owed and must be stated in the report.

Deliverables: commits on `wt-hoodux` in `~/ios-hoodux`, report at
`~/worker-logs/hoodux-report.md`.

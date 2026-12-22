# Brief: hood-family-management-to-front-door — iOS slice (Wave 6, Dec 22, 2026)

Backlog: hood-family-management-to-front-door (p2). William's decision, Dec 21, 2026, made while testing on his iPhone: the neighborhood home screen shows a member-families section with Withdraw and Dissolve buttons and Invite — that management belongs in the Front Door, not on the neighborhood home screen. The Front Door is where founder and joining business lives (the founder inbox already sits there); the neighborhood home is for being in the neighborhood.

This wave slice is iOS only. Android mirrors after iOS lands (recorded as the remaining work — do NOT touch Android in this branch).

## ROUTES (verified against the box parser, rust/src/api/paths.rs, Dec 22, 2026)

No new routes, no changed routes, no changed request/response shapes. The management actions already ride:
- GET /neighborhood/members => Route::NeighborhoodMembers (paths.rs:230, 365)
- GET /neighborhood/clan => Route::NeighborhoodClan (paths.rs:238, 369)
- POST /neighborhood/invite => Route::NeighborhoodInvite (paths.rs:246, 373)
- POST /neighborhood/remove => Route::NeighborhoodRemove (paths.rs:240, 370) — dissolve/remove of a member family
- POST /neighborhood/withdraw => Route::NeighborhoodWithdraw (paths.rs:242, 371)

Field-check every call you move against the existing client code that already sends it (TinyWeb/Protocol/NeighborhoodFounding.swift, NeighborhoodMembership.swift) — the moved UI must send byte-identical requests through the same model functions.

## Hierarchy / ownership

- The Front Door owns founder/joining business: its model is TinyWeb/UI/FrontDoorModel.swift and its cards live in TinyWeb/UI/FoundingViews.swift (FrontDoorInboxCard and the founding cards are already there). The member-family management block moves to a Front Door card owned by that same model surface — reuse the existing NeighborhoodModel/Founding model functions for the actual actions; do not copy-paste a second implementation of invite/withdraw/remove into the Front Door.
- The neighborhood home (TinyWeb/UI/NeighborhoodViews.swift, StreetViews.swift) keeps SHOWING the member families (who is in the neighborhood) but loses the management controls: no Invite field/button, no Withdraw, no Dissolve/Remove buttons on that screen.
- Who can do what does not change: only the neighborhood founder sees/uses invite and remove; a household founder sees/uses withdraw for their own family — exactly the gates the current UI applies, moved with the controls. If the current gate is enforced in the view rather than the model, move the gate with the control and say so in the report.

## Work

1. Move the member-families management block (invite, withdraw, dissolve/remove) from the neighborhood home screen to a Front Door card, wired to the same model functions.
2. Neighborhood home keeps the read-only member list.
3. Update/extend the existing tests (TinyWebTests/FoundingTests.swift, NeighborhoodModelTests.swift) for the moved surface; add a test that the neighborhood home model/view state exposes no management actions and the Front Door does.

## Tests

You are on Linux: the Swift suite cannot run here. Say so plainly; do static verification (every moved call site matches the protocol functions it used before; no orphaned references to removed UI). The suite runs later on GitHub CI / Mac — that gate is recorded, not yours to clear.

## No shortcuts

No shortcuts or weak shims — no special cases fitted to one setup, no cross-scope state borrowed because it is nearby, no second writer or second format for a record, no silent fallback masking a broken path, no copy-pasted rule where one owner belongs; if the only way to make it work is a shortcut, the model is wrong — fix the model (ownership, hierarchy, the shared gate) and say so in the report.

## Report

Write ~/worker-logs/hoodfrontdoor-report.md: what moved, which files, the gate locations, test changes, and that the Swift suite is unrun (Linux). Touch /tmp/hoodfrontdoor.done only when the work is complete.

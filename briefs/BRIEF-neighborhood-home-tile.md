# Brief: the neighborhood is a home-screen tile, not a family

## Decision (William, Dec 15, 2026)

A neighborhood is not a family and must not live in the family switcher. The
current build creates a pseudo-family ("clan") record for the neighborhood and
switches the whole app into it on founding (AppModel `ensureClanFamilyRecord`,
`switchTo: true`; the founding notice literally says "Switched to the
neighborhood"). That bends the family model: once "in" the clan record, the app
runs the ordinary house load-set against the neighborhood dataset (the box logs
refusals of house-only routes, e.g. GET /household/devices "absent in the
neighborhood"), and per-family state has to be special-cased around a record
that is not a family.

Settled design (~/workspace/tinywebrust/neighborhood-founding-ux.md): the
neighborhood is a tile on the family's home screen. Tapping it opens the
neighborhood view while the app stays in the current family — same identity,
same box; the neighborhood is the hood dataset on the family's own box, reached
in family context. The family switcher switches families (boxes) only.

## Work

1. Remove the clan-as-family record: no FamilyRecord is created for a
   neighborhood; `ensureClanFamilyRecord` and the founding `switchTo` go away.
   Founding a neighborhood stays in the founding family and reports success in
   place ("<name> is ready" — no "switched").
2. Home screen gains a neighborhood tile (shown when the active family belongs
   to at least one neighborhood; label = the neighborhood's name). Tapping it
   pushes the neighborhood view.
3. The neighborhood view loads ONLY neighborhood features (members, bulletin
   board, neighborhood events/watch/calls as already scoped to the hood
   dataset) using the active family's signed client against the hood base URL —
   it must not trigger the house load-set (no /household/* calls).
4. Membership state (which neighborhoods this family is in, their names/ids)
   lives on the family record or a small dedicated store keyed by family —
   never as a family record. Migration: an existing clan record on disk from
   the current build is converted to membership state on first launch and the
   pseudo-record removed (keys for it, if any were stored, are dropped — the
   hood is reached with the family's own keys).
5. Multi-neighborhood: the tile opens a list when the family is in more than
   one neighborhood; a single neighborhood goes straight in.
6. Tests: founding does not change the active family and creates no family
   record; the neighborhood view's load set contains no house-only routes;
   migration of a legacy clan record. Existing suites stay green.

## Depends on

wt-managerfix (manager rebind) merges first — same AppModel territory. Rebase
this branch on it before coding if it has landed.

## ROUTES

App-side only. Server routes unchanged: the hood dataset is reached at the
family box's /d/hood base with the family's signatures, as today.

## Out of scope

Android parity (follows after iOS proves it). Server changes of any kind.

# Brief: sign-in manager goes stale when the active family changes in-session

## Live failure (Dec 15, 2026, William's founding test)

William forgot his old dev family in the app, founded a fresh family on the dev
box, then tried to found a neighborhood. The box refused: "Only the neighborhood
founder may found the neighborhood." Force-quitting and relaunching the app made
the identical action succeed — proving the in-session state, not the data, was
wrong.

## Root cause (read from the code, Mac main efa2b92)

`AppModel.enrollmentManager` is rebuilt for the active family only in the
app-launch bootstrap (~AppModel.swift line 1310: `managerForFamily` when the
manager's store familyId differs from the active record). Nothing rebuilds it
when the active family changes mid-session — founding completes, a family is
forgotten, or (audit this too) `switchFamily` runs. Call sites that use
`enrollmentManager.identity()` directly — `foundNeighborhood` (AppModel ~3110),
plus the sites near lines 810 and 1164 — then sign with the PREVIOUS family's
keys while the UI shows the new family.

## Fix requirements

1. One guarded accessor on AppModel that returns an EnrollmentManager bound to
   the CURRENT active family (rebinding via `managerForFamily` when the
   manager's familyId differs), and route identity/signed-client access through
   it — including `foundNeighborhood`, the ~810 and ~1164 call sites, and
   `primarySignedClient`/`signedClient` if they don't already pass the guard at
   line ~1310's function.
2. Rebind eagerly at the moments the active family changes: setup/founding
   completion, `switchFamily`, and forget-family completion — so no caller can
   observe a stale manager even transiently.
3. GroupSessionManager's identityProvider must follow the rebound manager (the
   bootstrap rebuilds it alongside; do the same wherever you rebind).
4. Tests: a unit test that simulates founding/switching to a second family and
   asserts the identity used afterwards is the NEW family's member key, without
   relaunching. Existing suites stay green (build the full scheme; note the Mac
   runs the suite — on this Linux box, at minimum keep the code compiling by
   inspection and the tests written correctly; flag anything unverifiable).

## Paradigm note

Per-family state must never leak across families (same class as the
template-pin leak fixed in the hosted-trust build). Do not patch the one call
site in foundNeighborhood; fix the ownership — the manager belongs to the
active family, always.

## ROUTES

No server routes change. This is app-side identity binding only.

## Out of scope

The neighborhood home-tile rework (removing the clan-as-family record) is a
separate brief that builds on this one; do not remove the clan record here.

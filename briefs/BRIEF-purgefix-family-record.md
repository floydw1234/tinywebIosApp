# Brief: purge fix — local forget must not delete the family record

## Bug (live-found by William, Dec 15 2026)
forgetNeighborhoodLocally / the load-time reconcile call removeLocalNeighborhoodRecord(id:),
which calls familyStore.removeFamily(id:) on the ACTIVE FAMILY record (a neighborhood is a
property of a family record: record.isClan). Deleting a neighborhood therefore deleted the
whole Floyd Dev family enrollment record from the phone: every screen now says this phone
isnt part of the family yet, no family data loads, founding is gated off. The box was never
touched (founder + iPhone device still active server-side).

## Fix
- removeLocalNeighborhoodRecord must CLEAR the neighborhood state on the family record —
  isClan/clan membership, cachedClanConfig, neighborhood members, group-session state for
  the neighborhood — and KEEP the family record, its enrollment, and its per-family data.
- The family stays active if it was active; no switch to a next family, no signedClient
  teardown, no Not enrolled yet state.
- The reconcile path (NeighborhoodStaleCheck) gets the same corrected behavior.
- After the forget, the Start a neighborhood card must show for the same family
  (isFamilyFounder reload semantics preserved).

## ROUTES
iOS-only change; no box routes touched. Server contract unchanged
(POST /neighborhood/withdraw stays best-effort, fired after the local clear).

## Tests
- Update HoodRemovalPurgeTests: after a local forget, the family record still exists,
  is still active, enrollment/client state intact, neighborhood surfaces cleared,
  founding card available.
- A reconcile-triggered forget gets the same assertions.
- Full suite green.

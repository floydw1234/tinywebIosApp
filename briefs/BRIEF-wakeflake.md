# Brief: ios-wake-test-flake (Wave 5, Dec 21, 2026)

Backlog: ios-wake-test-flake. iPhone test
`PhoneModelTests.testWakeRingsTheFamilyThatCalled`
(`TinyWebTests/PhoneModelTests.swift`) failed once and passed on
rerun (flagged by Claude, Dec 19, 2026). Diagnose the
timing/ordering/shared-state assumption that can intermittently
fail, and fix it at the owner — the test's synchronization or the
model's ordering guarantee, whichever actually owns the race. No
retries, sleeps, or longer timeouts to mask it. If the root cause
is in product code, say so plainly and fix the smallest owning
place. If the cause cannot be determined from the code, write the
diagnosis, the evidence, and the exact instrumentation that would
settle it, and do not change code just to look busy.

## Hierarchy and ownership

The state this task touches is owned in exactly one place at each
level, and the fix must stay at the level that owns the race:

- `PhoneModel` (`TinyWeb/UI/PhoneModel.swift`) is the top of the
  model tree and the only thing that knows there is more than one
  family. It owns `model` (the family on screen), `callModel` (a
  family not on screen that has a live call), the per-family
  `models` cache, and `handleVoIPWake()`, which asks every family's
  box at once and rings the family whose box holds the live invite.
- Each family's `AppModel` owns its own `WakesModel`
  (`fetchWakeSignals` / `ringFromWake`: the two halves of one
  family's wake) and its own `CallsModel` (`callPhase`, `ring`,
  `endFromCallKit` / `declineCall`, `teardownCall`). A call phase
  change in any family is reported to the one `PhoneModel` via
  `AppModel.callPhaseChanged()` → `PhoneModel.callPhaseChanged(in:)`,
  which is the single writer of `callModel`.
- `VoIPPushManager` (`TinyWeb/Calls/PushWake.swift`) owns the
  PushKit registry and CallKit provider. Its `onEnd` hook is a
  fire-and-forget `((String) -> Void)?` because the CallKit
  delegate it serves is synchronous and cannot await; `PhoneModel`
  installs the hook and hops to the main actor from it. The wake
  *decision* logic itself (`PushWake.evaluate`) is pure and separately
  tested in `PushWakeTests`.
- The test owns its synchronization. `PhoneModelTests` already
  establishes the in-file pattern for this: the sibling test
  `testLateLocationsLandInTheFamilyThatAsked` waits on a condition
  (`while boxes.heldCount() == 0 { await Task.yield() }`) rather
  than assuming a duration. The stub `Boxes` transport and per-family
  clients are test-owned fixtures, not product state.

So: if the race is the test assuming an async, fire-and-forget
chain has finished within a fixed duration, the test owns the fix
(wait on the state the chain is supposed to produce). If a model
level can be shown to deliver the invite/decision to the wrong
family, drop it, or reorder it against its own guarantee, that
model level owns the fix and the test stays as the witness.

## Routes

ROUTES: none — test/model-internal; no box write paths are
touched. The stub transport in the test already intercepts
`/calls/signals`, `/users`, and `/locations`; the change neither
adds nor alters any wire path, request shape, or box route.

## Constraints

- NO SHORTCUTS RULE (verbatim in substance, mandatory): no
  shortcuts or weak shims — no special cases fitted to one setup,
  no cross-scope state borrowed because it is nearby, no second
  writer or second format for a record, no silent fallback masking
  a broken path, no copy-pasted rule where one owner belongs; if
  the only way to make it work is a shortcut, the model is wrong —
  fix the model (ownership, hierarchy, the shared gate) and say so
  in the report.
- The Swift suite cannot run on Linux (no Xcode): verify with
  static probes (grep-based checks written and run), and state
  plainly that the suite is unrun and owed on GitHub CI / Mac. No
  Mac simulator runs, ever.
- Commit all work on `wt-wakeflake`. Never merge. Do not touch
  floyd/prod.
- Write the report to `~/worker-logs/wakeflake-report.md` and
  touch `/tmp/wakeflake.done` only when the task is complete (a
  diagnosis-only outcome with no code change is a valid completion
  if the report proves the investigation).

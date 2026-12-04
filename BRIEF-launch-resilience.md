# Brief: iOS launch resilience — parallel refresh + transport retry

## Why (evidence, Dec 3 2026 network-robustness investigation)

`AppModel.refreshAll()` runs 13 loader steps STRICTLY SERIALLY
(`await refreshStep(...)` × 13, several steps multi-request — ~20+
requests per launch), and there is NO retry anywhere in the client
(only comments mention the word). Any transient transport failure — a
tunnel blip, a WiFi↔cellular handover, a stalled connection — is
recorded permanently in `loaderErrors` and shown in the "Some things
could not be loaded" banner until the user manually pulls to refresh.

Controlled reproduction (lab box, connection-killing proxy, bench
client replaying the app's exact step set and order):
- Current pattern (serial, no retry) with connections killed:
  **13/13 steps failed in 48 ms** — the exact banner William sees —
  while the node behind the proxy was healthy.
- Parallel steps + retry with 2/4/8/16 s backoff: a 12-second total
  blackout healed on attempt 4 (~14 s); 12/13 loaded (the 13th was a
  benign app-level 404, see below).
- A short retry span (3 attempts over ~6 s) did NOT survive a 10 s
  outage. The retry horizon must be tens of seconds.

## What to build (iOS app, Mac clone, current main)

1. **Parallel steps.** `refreshAll()` runs its independent loader
   steps concurrently (task group), preserving the per-step error
   isolation (`refreshStep` → `loaderErrors`) and the final banner
   semantics exactly. Steps publish disjoint state; `refreshHouseBadges`
   still runs after the loaders complete. If a step genuinely depends
   on another's output, keep that pair ordered and say which in your
   final message.
2. **Transport-only retry inside `refreshStep`** (so every step,
   including family config, benefits): up to 4 retries with backoff
   2 s, 4 s, 8 s, 16 s, ONLY for transport failures — URLError codes
   `.timedOut`, `.networkConnectionLost`, `.notConnectedToInternet`,
   `.cannotConnectToHost`, `.cannotFindHost`, `.dnsLookupFailed`,
   `.internationalRoamingOff`, `.callIsActive`, `.dataNotAllowed`.
   NEVER retry HTTP status errors, decode errors, or app-level errors
   (a 404 "Location not found" must fail immediately — measured in the
   repro: naive retry wasted 5 attempts on it). The pinned-session
   certificate refusal must also NOT be retried as transport (it has
   its own heal path from the setup-trust work; a cert error is not in
   the retry list above, so this falls out naturally — keep it that
   way).
3. **Session configuration.** On the box client sessions (the pinned
   session in TlsPinning.swift and any plain session Client.swift
   builds): `waitsForConnectivity = true`,
   `timeoutIntervalForRequest = 30`. This makes iOS hold a request
   through a brief connectivity loss instead of failing it instantly.
4. **Coalesce refreshAll.** Check whether concurrent `refreshAll()`
   invocations can overlap today (pull-to-refresh during an in-flight
   launch refresh). If they can, coalesce: a second call while one is
   in flight awaits the in-flight one instead of starting a competing
   serial chain.

## Tests

- Existing suite stays green (baseline 644 executed, 1 known failure:
  CallTests.testAudioOwnershipFirstLiveOwnsAndClosePromotes).
- Add tests: (a) a step whose transport fails twice with a retryable
  URLError then succeeds publishes its data and records no loader
  error; (b) a step failing with a non-retryable error is attempted
  exactly once; (c) refreshAll with several steps runs them
  concurrently (assert via timing or an ordering probe — keep it
  deterministic, no wall-clock flakiness: e.g., steps that block on a
  latch until all have started).

## Discipline

- Branch feat/launch-resilience off current main; merge to main only
  with the suite green (reviewer verifies). Do NOT install on
  William's phone (installs happen on his plug-in cadence) and do NOT
  run the spark/GitHub sync (separately gated).
- Field-check (Dec 1 CTO rule): the retry classification must be
  verified against the errors Client.swift actually surfaces — read
  `transportError` and the client's error types first; if loader
  errors arrive wrapped (not as raw URLError), unwrap to classify.
  Say in your final message what the errors actually look like at the
  refreshStep layer.

# CallTests audio-ownership failure — cleanup report

## Verdict

The test was wrong, not the app code. One assertion in
`CallTests.testAudioOwnershipFirstLiveOwnsAndClosePromotes` contradicted
the `CallAudioOwnership` contract that the rest of the same test (and the
production call sites) rely on. That one line has been corrected, so the
test now passes for real and stays in the suite. No test was removed and
no production code was changed.

## What the test claims to cover (H17)

`CallAudioOwnership` (in `TinyWeb/Calls/CallEngine.swift`) guards the
singleton `RTCAudioSession` in group and live calls:

- The first live pair engine owns the shared audio session. Only the
  owner may configure it, enable or disable its audio unit, apply the
  speaker override, or receive CallKit activation.
- A non-owner leaving must not disable the shared unit.
- When the owner closes and other engines remain live, the next live
  engine is promoted and reconfigures the session.
- Only the last engine closing may disable the shared unit.

This is real behavior, not dead design. `CallEngine` uses it in
`prepare(wantsVideo:iceServers:sharedVideo:)` (owner-only configure),
`refreshAudioEnablement` and `applySpeakerOverride` (owner-only guards),
`handleCallKitAudioActivated` (routes activation to the owner), and
`close()` (promotion via `becomeAudioOwner()`, disable only on
`isLast`). `LobbyAudioEngine` also checks `CallEngine.hasLiveAudioEngines`
before claiming the session. This test is the only unit coverage of the
registry itself, so it is kept.

## Reproduction

Worktree `~/Documents/codingProj/tinywebIosApp-calltests` on branch
`feat/calltests-audio-ownership`, cut from `main` at 9296031.
Destination: iOS Simulator `sim-lab-a`
(96715DCC-0BA0-4072-B1B4-77CDD35D2252, iOS 27.1), scheme `TinyWeb`.
No build, test, or simulator step was backgrounded.

Before the fix, in the foreground:

```
xcodebuild test -project TinyWeb.xcodeproj -scheme TinyWeb \
  -destination 'platform=iOS Simulator,id=96715DCC-0BA0-4072-B1B4-77CDD35D2252' \
  -only-testing:TinyWebTests/CallTests/testAudioOwnershipFirstLiveOwnsAndClosePromotes
```

Result: 1 test executed, 1 failure:

```
CallTests.swift:400: error: -[TinyWebTests.CallTests testAudioOwnershipFirstLiveOwnsAndClosePromotes] : XCTAssertTrue failed
** TEST FAILED **
```

The failure is at line 400 every time. `CallAudioOwnership` is a pure
value type with no timers, queues, or concurrency, so this is a
deterministic logic failure, not a timing flake. The 10-run flake
protocol therefore does not apply: there is no race to fix and no sleep
or retry was added.

## Root cause: which side was wrong, and why

The registry contract, documented on `CallAudioOwnership.register`, is:
"Registers one engine; returns true when it is (now) the owner." The
test's opening lines assert exactly that:

- `register("pair-a")` is true (first live engine owns), and
- `register("pair-b")` is false (second engine does not own).

The test then unregisters the non-owner `pair-b` and re-registers it
while `pair-a` is still live and still the owner, but asserted
`XCTAssertTrue(ownership.register("pair-b"))`. Under the documented
contract that call must return false, because `pair-b` queues behind
`pair-a`. The assertion uses a "registration succeeded" meaning that
contradicts both the contract and the test's own earlier assertions in
the same function. The production implementation follows the contract
and every caller relies on it (callers read ownership through
`isAudioOwner` and `ownerId`; the discarded `register` return value is
not used to configure audio). Changing the code to make that line pass
would have broken the "first live owns" rule the test is named for.

The test has been wrong since it was introduced with the H17 fix in
commit a71baa1 ("Fix H17: one audio owner per group call"): the faulty
re-register assertion was present in the original version of the test.

## What was changed

One file, test only: `TinyWebTests/CallTests.swift`, in
`testAudioOwnershipFirstLiveOwnsAndClosePromotes`:

- `XCTAssertTrue(ownership.register("pair-b"))` became
  `XCTAssertFalse(ownership.register("pair-b"))` after `pair-b` rejoins
  while `pair-a` still owns the session.
- Added `XCTAssertEqual(ownership.ownerId, "pair-a")` at the same point
  so the rejoin case pins the owner explicitly, plus a short comment
  stating the rule.

Nothing else changed. The rest of the test — first-live ownership,
non-owner unregister returning `wasOwner == false`, `isLast == false`,
`promotedId == nil`, owner unregister promoting `pair-b`, and last
unregister returning `isLast == true` — already matched the correct
behavior and is unchanged.

## Verification (all foreground)

- Single test after the fix: passed (1 test, 0 failures).
- Whole `CallTests` class after the fix: 67 tests, 0 failures.
- Full suite (`xcodebuild test -project TinyWeb.xcodeproj -scheme TinyWeb`
  on `sim-lab-a`, no `-only-testing` filter): **705 tests total, 704
  passed, 1 skipped, 0 failures** (`** TEST SUCCEEDED **`), confirmed
  from the run output and the `.xcresult` summary (`failedTests: 0`,
  `testFailures: []`, result `Passed`).

The one skip is `TinyWebLiveProofTests.testLiveProof`, which skips
itself by design when no `TW_API_KEY` is configured
(`Local.xcconfig` absent). It is not a failure and was skipped before
this change as well.

## Final state

- The carried known failure is gone: the test passes for real, and the
  full suite ends with zero failures.
- Not merged. Nothing was installed on the physical iPhone.

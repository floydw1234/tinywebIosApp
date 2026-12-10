# REPORT — Watch player: tap toggles controls

Branch: `feat/watch-tap-controls`
Date: Dec 9, 2026

## What changed

Root cause: a single tap was already wired to `toggleChrome()`, but
`toggleChrome()` did not restart the auto-hide clock. After the chrome
auto-hid during playback, `lastInteraction` was stale (more than 4 s
old), so a tap showed the chrome and the auto-hide loop re-hid it on
its next tick (within about 0.5 s). The tap looked like it did
nothing. A swipe worked because the scrub path calls
`noteInteraction()`, which both shows the chrome and restarts the
clock.

Fix:

- [PlayerChrome.swift](TinyWeb/UI/PlayerChrome.swift:26):
  `toggleChrome(now:)` now takes a timestamp and, when the tap shows
  the chrome, sets `lastInteraction = now`. This restarts the 4 s
  auto-hide clock. The default argument keeps existing call sites
  unchanged. The lock guard is unchanged, so a tap in lock mode is
  still a no-op.
- [WatchViews.swift](TinyWeb/UI/WatchViews.swift:282): the tap
  recognizers now require the pan recognizer to fail
  (`singleTap`, `doubleTap`, and `twoFinger` each
  `require(toFail: pan)`). A horizontal drag is therefore never
  swallowed as a tap, and a tap is never also fired when a scrub
  starts. Swipe and scrub seek, skip buttons, lock mode, and the
  caption and audio menus are otherwise unchanged.
- [WatchPlayerTests.swift](TinyWebTests/WatchPlayerTests.swift:80):
  new test `testTapToggleShowsChromeAndRestartsAutoHideClock` covers
  tap-to-show with a stale auto-hide clock, the restarted clock
  (no auto-hide at 3.9 s, auto-hide at 4 s), and tap-again-to-hide.
  Lock-mode tap behaviour was already covered by
  `testLockHidesChromeAndBlocksToggleUntilUnlock`.

Resulting behaviour: one tap on the video shows the controls, a
second tap hides them, a horizontal swipe still seeks, and a tap in
lock mode does nothing.

## Test suite

Command (run in the foreground to completion):

```text
xcodebuild test -project TinyWeb.xcodeproj -scheme TinyWeb \
  -destination 'platform=iOS Simulator,id=96715DCC-0BA0-4072-B1B4-77CDD35D2252'
```

Result:

- `TinyWebTests`: 691 tests executed, 690 passed, 1 failed.
- The one failure is the known pre-existing failure,
  `CallTests.testAudioOwnershipFirstLiveOwnsAndClosePromotes`
  (`XCTAssertTrue failed` at `CallTests.swift:400`). It is unrelated
  to this change and was not chased, as the brief instructed.
- `TinyWebLiveProof`: 1 test, skipped (no `TW_API_KEY` configured).
- `WatchPlayerTests` passed in full, including the new tap-toggle
  test and the existing lock test.
- No new failures. `xcodebuild` exited 65 only because of that one
  known failure. It also logged a 600 s simulator diagnostics
  collection timeout after the tests finished; the test results
  above are complete.

## Device build

Command (run in the foreground to completion):

```text
xcodebuild build -project TinyWeb.xcodeproj -scheme TinyWeb \
  -configuration Debug -destination 'generic/platform=iOS' \
  -derivedDataPath /tmp/watchtap-derived DEVELOPMENT_TEAM=RC44X9237L
```

Result: **BUILD SUCCEEDED**. The app was signed with
"Apple Development: William Floyd (S9FA5G4XNP)" and the
"iOS Team Provisioning Profile: win.tinyweb.tinyweb".
A first attempt without `DEVELOPMENT_TEAM` failed with "requires a
development team"; the team id is passed on the command line, so no
project file was changed for signing.

## Install

William's iPhone ("Wills Iphone", iPhone 13 mini,
`00008110-001208D926EA401E`) is **not attached**. `devicectl` reports
its state as `unavailable`, with a last connection date of
Dec 9, 2026 at 2:00 AM. Because the phone is not attached, no install
was performed and there is no fresh `databaseSequenceNumber` to
report. No install is claimed.

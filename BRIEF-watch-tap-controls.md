# BRIEF — Watch player: tap toggles controls (iOS)

William's verdict on the Jellyfin-style player (Dec 9, 2026): it works
pretty well, but tapping the video does NOT bring up the controls — he
has to swipe (seek) left/right to reveal them. Fix that.

## Change

In the iOS Watch player (slice 1 chrome, main branch):

- A **single tap** on the video surface toggles the controls: tap →
  controls appear; tap again → they hide. This is in addition to the
  existing auto-show on play/pause/seek and the auto-hide timer.
- **Do not change the other gestures**: horizontal swipe/drag still
  seeks, the existing skip buttons, lock mode, and caption/audio menus
  behave exactly as they do now. In lock mode, a tap must NOT toggle
  the controls (lock means lock).
- If a tap gesture recognizer conflicts with an existing recognizer,
  resolve it the standard way (tap requires the others to fail where
  needed) so seeking stays smooth — a drag must never be swallowed
  as a tap.

## Verify

- Existing iOS test suite: no new failures (the known CallTests
  failure is pre-existing — report it as such, don't chase it).
- Add/adjust a unit test for the toggle logic if the chrome state is
  testable in isolation.
- Build for the device target must succeed. If William's iPhone is
  attached, install and report the fresh databaseSequenceNumber;
  if it isn't attached, say so plainly in the report — do not claim
  an install.

## Out of scope

Android (mirrors after iOS lands), slice 2 features, any server work.

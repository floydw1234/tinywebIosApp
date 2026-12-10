# Remove the "nothing is recorded" line — report

Branch: `feat/ios-norec-line`, cut from `main` at `cec4543`
("Merge branch 'feat/ios-remote-invite'"), the latest `main`
when this work started (2026-12-10). Worktree:
`~/Documents/codingProj/tinywebIosApp-norec`.
Not merged. Not installed on the physical iPhone.

## Where the line was

Nowhere on current `main`. The recording-note line does not
exist in this codebase, so there was nothing to delete.

Searches run (all foreground, in the new worktree):

- Exact phrases `not recorded`, `nothing is recorded`,
  `not being recorded`, `is not recorded`, `no recording`,
  `never recorded` across the whole worktree, and across
  every sibling worktree (`tinywebIosApp*`): zero hits.
- Case-insensitive `record` across `TinyWeb/`: every hit is
  data plumbing (family/game/monitoring records, the voice
  note recorder, TLS pin rejections, refresh-step error
  bookkeeping). No call-screen copy matches.
- Every user-facing string on the three named surfaces,
  read in full:
  - 1:1 call screen — `CallViews.swift`
    (`CallOverlayView`, `InCallView`): name, `Calling…` /
    `Video calling…` / `Video call` / `Voice call` /
    `Connecting…` / `In call` / `Reconnecting…`, quality
    label (`Good`/`Weak`/`Poor`), and the control titles.
    No recording note.
  - Group call screen — `GroupCallViews.swift`
    (`GroupCallOverlayView`, `GroupCallBanner`): group
    name, `N in the call`, `Hide`,
    `End call for everyone`, `Mute`, `Leave`, tile names,
    `Connecting…`. No recording note.
  - Lobby strip — `GameViews.swift`
    (`GameRoomVoiceLobbySection`, `LobbyBarView`):
    `Voice lobby`, `Step in and talk while you play — a
    standing room, not a call. It never rings anyone.`,
    `In the lobby: …`, `In the voice lobby`, `Mute` /
    `Unmute`, `Leave`. No recording note.
- Git history: `git log --all -S "not recorded"` and a
  per-commit scan of `CallViews.swift` history, plus the
  `remotes/bundle/*` branches: the line never appears.

The nearest copy in the app is a code comment in
`VoiceNoteViews.swift` ("Nothing leaves the phone until
the sheet's Send uploads it"), which is not user-visible
and not on a call screen. It was left alone.

## What was removed

Nothing. No view, state, or string was deleted, because
no recording-note text exists on any call screen to
remove. No dead code was left behind by a removal, and
call behavior and audio routing are untouched (no source
files changed at all). The only commit on this branch is
this report.

If the line is visible on a phone, it is not built from
this `main`; it would have to come from an unmerged
branch or a different build. Point me at that build and
the line can be removed there.

## Suite

Full suite run in the foreground in this worktree:

```
xcodebuild test -project TinyWeb.xcodeproj -scheme TinyWeb \
  -destination 'platform=iOS Simulator,id=96715DCC-0BA0-4072-B1B4-77CDD35D2252'
```

Result: ** TEST SUCCEEDED **

- `TinyWebTests`: 716 tests executed, 0 failures.
- `TinyWebLiveProof`: 1 test, skipped itself
  ("No TW_API_KEY configured (Local.xcconfig absent);
  skipping live proof"), 0 failures. Expected skip.

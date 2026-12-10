# Remove Give button from rooms — report

Date: Dec 10, 2026. Branch `feat/ios-remove-give`, cut from `main` (`cec4543`).
Worktree `~/Documents/codingProj/tinywebIosApp-nogive`. Not merged, not installed on the physical iPhone.

## What was removed

All changes are in `TinyWeb/UI/HouseViews.swift` (1 file, +1 / −52 lines).

- The **Give button** in `BedroomView`'s header (the `Label("Give", systemImage: "paperplane")` button with `.glassProminent` style). The header row now holds only the Voice and Video call buttons.
- The **`GiveSheet` view** (the whole struct): a `NavigationStack` + `Form` with one `TextField`, Cancel/Send toolbar, and title "Give".
- The **Give-only state and wiring** in `BedroomView`: `@State private var showGive` and the `.sheet(isPresented: $showGive) { GiveSheet(...) }` modifier.
- The **doc comment** on `BedroomView` that mentioned the Give action.

No files were deleted. `GiveSheet` was defined inline in `HouseViews.swift`, so removal is contained to that file. No Give-only view model, strings file, asset, or project entry existed — "Give", "Message for …", and the Send/Cancel labels were inline literals inside `GiveSheet` and went away with it.

### Dead-code sweep

- Searched `TinyWeb` and `TinyWebTests` for `Give`, `GiveSheet`, and `showGive` after the edit. The only remaining hits are unrelated: "Give the chore a name first." (`AppModel.swift`), the Prompt-game "Give up" action (`PromptGame.encodeGiveUp` / `postPromptGiveUp`), and call-retry tests named `…GivesUp…`. None are the room Give UI, so they stay.
- No test asserted the Give button exists. `TinyWebTests/HouseTests.swift` tests `HouseBadgeStore`, `HouseBadges`, `HousePresence`, and `HouseViewModel` (pure logic, no views), and no other test file references `BedroomView` or `GiveSheet`. So no test was removed or rewritten; the suite count is unchanged (see below).
- `BedroomView` still presents the 1:1 conversation via its Chat button (`fullScreenCover` → `DirectThreadView`) and still marks the bedroom entered; `MissedCallBanner` and `BedroomLocationCard` are untouched.

## Shared machinery deliberately kept

The Give sheet was a thin composer over the normal direct-send path. Its only send call was `AppModel.sendDirectMessage(to:text:)` with no `replyTo`. That machinery is shared and stays:

- [`AppModel.sendDirectMessage(to:text:replyTo:)`](/Users/william/Documents/codingProj/tinywebIosApp-nogive/TinyWeb/UI/AppModel.swift) — trims, builds via `Messaging.makeDirectMessage(recipientPubkey:text:identity:replyTo:)`, submits with `client.submitMessage`, then reloads the thread. Kept because `DirectThreadView` (chat) calls it on every send. Removing it would break chat.
- [`DirectThreadView`](/Users/william/Documents/codingProj/tinywebIosApp-nogive/TinyWeb/UI/ChatViews.swift) and [`ComposeBar`](/Users/william/Documents/codingProj/tinywebIosApp-nogive/TinyWeb/UI/SharedViews.swift) — the full chat surface (thread list, reactions, reply preview, 5-second auto-refresh, voice/video call toolbar). Kept in full; the bedroom Chat button and the Messages tab both present it. `ComposeBar` is also used by `GroupThreadView`, so it was never Give-only.
- `model.errorMessage`, `model.userName(forPubkeyHex:)`, and the badge / `enterHouseRoom` bookkeeping — used across the app; `GiveSheet` only read them.

On the "mid-call send (the call screen's send-a-thing)": `CallViews.swift` (`CallOverlayView` / `InCallView`) has no direct-message composer — in-call controls are Mute / Speaker / Camera / Flip / End only. It never called `sendDirectMessage`, so nothing there was shared with Give and nothing was touched. The nearby send paths are separate and also untouched: `VoiceNoteOfferSheet` + `AppModel.sendVoiceNote` (missed-call voice note, shown via `MissedCallBanner`) and Watch couch chat (`AppModel.sendCouchChat`). Neither goes through Give.

## Suite counts (full suite, foreground)

Command, both runs, waited for exit in this session:

```text
xcodebuild test -project TinyWeb.xcodeproj -scheme TinyWeb \
  -destination "id=96715DCC-0BA0-4072-B1B4-77CDD35D2252"
```

(sim-lab-a, iOS 27.1.)

- **Before (clean `cec4543`):** `TinyWebTests` — 716 tests executed, 0 failures. `TinyWebLiveProof` — 1 test skipped (no `TW_API_KEY` / `Local.xcconfig`). Overall `** TEST SUCCEEDED **`.
- **After (Give removed):** identical — 716 executed, 0 failures, 1 skipped. `** TEST SUCCEEDED **`.

The task brief says "main is at 717 passing". Observed here is 716 passing + 1 skipped live-proof (717 total test cases). The 1-case difference is that skipped live-proof test, not a failure. Delta from this change is **0 tests**: no Give-specific unit tests existed to remove, because the Give UI was a SwiftUI view with no unit coverage.

## What William should know about the Give flow

- **Give was not the only path to anything.** It sent a single plain-text direct message (`sendDirectMessage(to:text:)` with no reply, no photo, no attachment, no voice). The exact same send — plus reply threading, reaction badges, thread history, and auto-refresh — is already reachable from the bedroom's Chat button (full-screen `DirectThreadView`) and from the Messages tab. Removing Give loses no capability.
- **Give was strictly weaker than chat.** `DirectThreadView`'s composer supports `replyTo`; `GiveSheet` never passed one. Its `TextField` (2–6 lines) also lacked the thread context, so a "gift" message was indistinguishable in the conversation from any other direct message.
- **No Give-only state survives.** The only Give-owned state was `showGive` (Bool) and the sheet-local `draft` (String), both removed. No `AppModel` property, store, or wire type existed just for Give.
- The bedroom still works as a room: presence header, last-message line, Voice/Video buttons, missed-call banner, location card, Chat button with unread badge, and `enterHouseRoom(.bedroom(...))` badge clearing are all unchanged.

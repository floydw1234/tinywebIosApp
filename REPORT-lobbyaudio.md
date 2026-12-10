# Lobby audio — speaker default + route selector

Worktree `~/Documents/codingProj/tinywebIosApp-lobbyaudio` on branch
`feat/ios-lobby-audio`, cut from `main` at `cec4543`. Not merged, not
installed on the physical iPhone. All builds/tests below were run in
the foreground.

## 1. Findings (as found, before the change)

### (a) When a person joins the lobby, does the audio session default to the speaker?

**No.** `LobbyAudioEngine.claimSession()` (in
[TinyWeb/Calls/LobbyAudioEngine.swift](/Users/william/Documents/codingProj/tinywebIosApp-lobbyaudio/TinyWeb/Calls/LobbyAudioEngine.swift))
configured the shared session with
`CallAudioSessionConfig.forCall(video: false)`. That config (in
[TinyWeb/Calls/CallEngine.swift](/Users/william/Documents/codingProj/tinywebIosApp-lobbyaudio/TinyWeb/Calls/CallEngine.swift))
is `category .playAndRecord, mode .voiceChat, options [.allowBluetooth]`
— no `.defaultToSpeaker`. The lobby also never called
`overrideOutputAudioPort(.speaker)`. So on join, audio went to the
handset/receiver by default, not the speaker. (Only video calls
included `.defaultToSpeaker`, via `forCall(video: true)`.)

### (b) Is there any way in the lobby to choose the audio route (Bluetooth / handset / speaker)?

**No.** The lobby strip, `LobbyBarView` in
[TinyWeb/UI/GameViews.swift](/Users/william/Documents/codingProj/tinywebIosApp-lobbyaudio/TinyWeb/UI/GameViews.swift),
had only **Mute/Unmute** and **Leave** (plus the "In the voice lobby"
label). No `AVRoutePickerView` existed anywhere in the app (searched
all Swift sources), and the lobby had no speaker toggle either. The
1:1 call screen does have a **Speaker** toggle
(`CallControls` kind `.speaker` in
[TinyWeb/UI/CallViews.swift](/Users/william/Documents/codingProj/tinywebIosApp-lobbyaudio/TinyWeb/UI/CallViews.swift),
driven by `AppModel.toggleSpeaker()` →
`CallEngine.setSpeaker(_:)` → `RTCAudioSession.overrideOutputAudioPort`),
but that only toggles speaker on/off — it offers no Bluetooth/handset
list — and it was not present in the lobby.

## 2. What was changed

Four files changed:

1. **[CallEngine.swift](/Users/william/Documents/codingProj/tinywebIosApp-lobbyaudio/TinyWeb/Calls/CallEngine.swift)** —
   added `CallAudioSessionConfig.forLobby()`:
   `category .playAndRecord, mode .voiceChat, options [.allowBluetooth, .defaultToSpeaker]`.
   `forCall(video:)` is untouched, so 1:1 voice calls keep the handset
   default and video calls keep their existing behaviour. The lobby
   default is lobby-only, as required.

2. **[LobbyAudioEngine.swift](/Users/william/Documents/codingProj/tinywebIosApp-lobbyaudio/TinyWeb/Calls/LobbyAudioEngine.swift)** —
   `claimSession()` now uses `forLobby()` instead of
   `forCall(video: false)`, and after activating the session it calls
   `try rtcSession.overrideOutputAudioPort(.speaker)` so the speaker
   default is immediate on join (mirroring the video-call speaker path
   in `CallEngine`). `releaseSession()` now clears that override with
   `overrideOutputAudioPort(.none)` (under `lockForConfiguration`),
   so a later 1:1 call does not inherit the lobby's route. Claim/refusal
   semantics (refused while a call is live, one claim per join, one
   teardown on leave) are unchanged.

3. **[GameViews.swift](/Users/william/Documents/codingProj/tinywebIosApp-lobbyaudio/TinyWeb/UI/GameViews.swift)** —
   added `LobbyAudioRoutePicker`, a `UIViewRepresentable` wrapping
   `AVKit`'s `AVRoutePickerView` (`prioritizesVideoDevices = false`,
   so it lists audio routes: speaker / handset / Bluetooth). One
   instance sits in `LobbyBarView` between the label/spacer and the
   Mute button, 30×30 pt, `accessibilityIdentifier "gamelobby.routePicker"`,
   `accessibilityLabel "Audio route"`. Tapping it shows the system
   route list like a phone call's, so a person can pick a Bluetooth
   device; that pick replaces the join-time speaker override. The
   strip's layout and wording are otherwise unchanged: **Join** (in
   `GameRoomVoiceLobbySection`), **Mute/Unmute**, and **Leave** stay,
   as does "In the voice lobby". No existing call-screen mechanism
   could be reused verbatim — there was no `AVRoutePickerView` to
   reuse, and the call screen's Speaker toggle cannot list Bluetooth
   devices — so the system picker was added new, per the requirement's
   "AVRoutePickerView or … override" choice.

4. **[LobbyTests.swift](/Users/william/Documents/codingProj/tinywebIosApp-lobbyaudio/TinyWebTests/LobbyTests.swift)** —
   added two unit tests:
   - `testLobbyAudioSessionConfigDefaultsToSpeaker` — `forLobby()` is
     playAndRecord/voiceChat with `.allowBluetooth` and
     `.defaultToSpeaker`.
   - `testLobbyAudioSessionConfigDoesNotChangeVoiceCallDefault` —
     `forCall(video: false)` still lacks `.defaultToSpeaker` and
     differs from `forLobby()`; video keeps its speaker default with
     a different mode. This pins the "lobby-only" requirement.

### What is not unit-tested, and why

The actual hardware routing — `RTCAudioSession.setConfiguration`
plus `overrideOutputAudioPort(.speaker)` in `claimSession()`, the
clear in `releaseSession()`, and the `AVRoutePickerView` tap →
Bluetooth switch — cannot be unit-tested without a live audio
session/device and is not faked here. The pure, testable seam is
`CallAudioSessionConfig` (the same seam the existing
`testCallAudioSessionConfig*` tests use), and that is what the two
new tests cover. The route-picker view is a thin system-view wrapper
with no logic of its own to assert.

## 3. Suite counts

Foreground run, correct worktree
(`/Users/william/Documents/codingProj/tinywebIosApp-lobbyaudio`),
iOS Simulator `sim-lab-a`
(96715DCC-0BA0-4072-B1B4-77CDD35D2252, iOS 27.1), scheme `TinyWeb`:

```
xcodebuild test -project TinyWeb.xcodeproj -scheme TinyWeb \
  -destination 'platform=iOS Simulator,id=96715DCC-0BA0-4072-B1B4-77CDD35D2252' \
  -only-testing:TinyWebTests -derivedDataPath /tmp/lobbyaudio-dd2
```

Result: **718 tests executed, 0 failures — TEST SUCCEEDED**
(exit 0). That is the 716 tests on `main` plus the 2 new lobby
tests. (The task brief said 717 on main; a recount of `main` at
`cec4543` gives 716 `func test` in `TinyWebTests` and 716 executed,
so the brief's number is one higher than this checkout measures —
the delta that matters, +2 new / 0 failures, is exact.)
`LobbyTests` alone: 14 executed, 0 failures (12 before + 2 new).

Note on the full scheme: the scheme also contains
`TinyWebLiveProofTests.testLiveProof`, a live-backend proof that
requires an approved enrollment. In this simulator it fails with
`enrollment not approved: pending` after its timeout, identically on
unmodified `main` — it is an environment/backend precondition, not
a regression from this change, and it is not counted above. The unit
suite (`TinyWebTests`) is the 718.

An earlier full-scheme foreground run was mistakenly executed from
the main worktree (wrong directory) and reported 716; it was
re-run from the lobbyaudio worktree as above. All runs were waited
for in the foreground; nothing was backgrounded and left.

## 4. Live proof still owed

Not done here (no merge, no physical-iPhone install, per the task):

1. On the physical iPhone, open the Game Room and tap **Join** in the
   voice lobby: confirm the audio is heard on **speakerphone by
   default** (phone on the table, not at the ear).
2. While in the lobby, tap the new **route picker** in the lobby
   strip and switch to a **Bluetooth device** (e.g. AirPods/headset):
   confirm audio moves there, and that switching back to Speaker
   works from the same picker.
3. Confirm **Mute/Unmute** and **Leave** still behave as before, and
   that after leaving, a 1:1 voice call starts on the handset as
   before (lobby override cleared).

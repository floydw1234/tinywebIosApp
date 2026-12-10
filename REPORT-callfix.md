# iPhone in-app call answer fix — report

Branch: `feat/ios-inapp-answer` (from `main` at 9296031). Not merged. Not installed on the physical iPhone.

## Verified bug

Live test Dec 10, 2026 (dev household, Pixel calling the iPhone): answering from inside the app was broken. One tap on Answer appeared to do nothing; a second tap posted a second accept (new SDP answer, different session id) and created a second peer connection. The box log for that one call showed 2 accepts and 79 ICE candidates. The two sessions fought and the call stayed on "connecting" forever. Answering the same setup from the notification (CallKit) worked: one accept, call connected.

## Root cause

The two answer presentations already funnel into one method, `AppModel.answerCall` (TinyWeb/UI/AppModel.swift):

- In-app: the Answer button in the ringing UI (TinyWeb/UI/CallViews.swift) runs `Task { await model.answerCall() }` (path `.app`).
- CallKit: `CXProvider` delegate (TinyWeb/Calls/PushWake.swift, `provider(_:perform: CXAnswerCallAction)`) gates on `VoIPPushManager.markAnswered` (first answer wins, second is only fulfilled), then calls `AppModel.answerFromCallKit`, which additionally refuses to start when the call is already `.connecting`/`.inCall`, then runs `answerCall(via: .callKit)`.

The in-app path had no equivalent gate during setup. What the first tap actually did:

1. It passed the `guard case .incoming` check and the fingerprint check.
2. It then awaited camera/microphone permission and — after `markAnswered` — awaited the TURN relay fetch (`relayIceServers()`).
3. Only after all that did it create the peer connection, apply the remote offer, make the answer, and post the `accept`. Only after the accept was sent did it set `callPhase = .connecting`.

Throughout those awaits the phase stayed `.incoming`: the ringing screen did not change and the Answer button stayed on screen, so the first tap looked like nothing had happened — while it was in fact mid-setup (and the first of the two box-log accepts is that tap completing).

Why the second tap created a new session: `answerCall` is `@MainActor`, but its awaits suspend, so the second tap's task interleaved and passed the same `.incoming` guard. It called `voIPPushManager.markAnswered`, which correctly returned `false` for the duplicate — but `answerCall` discarded that result. (It must: a legitimate CallKit answer arrives already marked `.callKit` by the provider delegate, so `false` there is the normal first-answer case, not a duplicate signal.) The second tap therefore reached `makeEngine()`, overwrote `callEngine` (leaking the first peer connection, which kept gathering ICE), generated its own answer SDP with a fresh session id, and posted a second `accept`. Two live peer connections answering one offer is what produced 2 accepts, 79 candidates, and a call stuck on "connecting".

The CallKit path worked because its duplicate protection sits outside/in front of this window: the provider delegate's first-answer-wins `markAnswered` gate, plus `answerFromCallKit`'s already-connecting check. The in-app tap bypassed both.

## Fix (TinyWeb/UI/AppModel.swift only, plus tests)

- One answer per call, claimed synchronously. `answerCall` now claims `answeringCallIdHex` immediately after the `.incoming` guard, before the first await. A second entry for the same call id — second in-app tap, or `answerFromCallKit` racing an in-app answer — logs and returns. `answerFromCallKit` also checks the claim before spawning its task. Both presentations were already routed through this one method, so this is now the single gate for both.
- The claim is released where a retry must stay possible: if camera/microphone permission is denied, the call is still ringing, so the claim is cleared and the person can grant permission and tap Answer again. It is cleared for every call in `teardownCall`. The `markAnswered` result is still deliberately not used as a gate (see above); a comment now records why.
- Immediate feedback: after `markAnswered`, the phase moves to `.connecting` at the tap, before the relay fetch and engine setup, instead of after the accept was sent. The first tap visibly leaves the ringing screen, the Answer button is gone, and any later tap or CallKit echo finds no `.incoming` call to re-answer. The post-fetch guard now checks `.connecting` + the claim (a call ended during setup creates no engine and posts no accept).
- Test seams (nil in production, same pattern as `VoIPPushManager.answerActionRequester`): `callEngineFactory` (counting factory so tests can assert exactly one peer connection) and `mediaPermissionRequester` (avoids the system prompt). Permission requests for calls now go through the `requestMediaPermission` helper.
- Watch player and call-screen copy untouched. No changes to TinyWeb/UI/CallViews.swift text or behaviour beyond what the phase change gives it.

## Mirror risk on the calling side: found and fixed

Yes — same missing guard. `startCall` checked `callPhase == .idle` once, then awaited permission checks and the partner device lookup while still `.idle`, and only then minted a call id and moved to `.outgoing`. A double-tap in that window would have run the whole setup twice and posted two invites under two different call ids. Fixed the same way: `isStartingOutgoingCall` is claimed synchronously after the idle guard and held for the setup (`defer` releases it on return, by which point `.outgoing` or teardown is the guard). Covered by `testDoubleStartCallPostsExactlyOneInviteAndCreatesOnePeerConnection`.

## Regression tests (TinyWebTests/CallTests.swift)

Using the existing stub-transport model (`enrolledCallModel`/`CallCapture`, now also answering `GET /household/devices`) plus the two seams above. Answer tests use a real WebRTC offer as the invite payload, because the file's hand-written minimal SDP rings but is refused as a remote offer.

- `testDoubleAnswerAttemptPostsExactlyOneAcceptAndCreatesOnePeerConnection`: two concurrent `answerCall()` tasks plus a later sequential tap — exactly 1 accept posted, exactly 1 engine created, phase `.connecting`.
- `testAppAndCallKitAnswerRacePostsExactlyOneAccept`: concurrent `.app` and `.callKit` answers — exactly 1 accept, 1 engine.
- `testDoubleStartCallPostsExactlyOneInviteAndCreatesOnePeerConnection`: two concurrent `startCall()` tasks — exactly 1 invite (one partner device), 1 engine, phase `.outgoing`.

All three pass. Each test ends the call via a remote `end` signal so engines are closed.

## Suite results (foreground, simulator iPhone Duo / sim-lab-a)

- Before: CallTests 67 tests, 1 failure — the known allowed `CallTests.testAudioOwnershipFirstLiveOwnsAndClosePromotes`.
- Targeted: the 3 new tests — 3 passed, 0 failures.
- Full `TinyWebTests`: 707 tests, 1 failure — only the same allowed `testAudioOwnershipFirstLiveOwnsAndClosePromotes`. Exit code 65, from that one known failure. CallTests is now 70 tests (67 + 3 new), same single known failure.
- A full-scheme run additionally showed `TinyWebLiveProof`: 1 test skipped (no TW_API_KEY / Local.xcconfig absent), as expected. That first full-scheme invocation's test bundles completed (707 tests, 1 known failure) but the wrapper was terminated at the 300 s cap before printing its exit line; the clean exit code above is from the `-only-testing:TinyWebTests` full run waited on in the foreground.

## Found but not fixed

- End-during-answer race (pre-existing, unchanged): hanging up while an answer is mid-setup is handled (no engine/accept if the call ended before engine creation), but an `end` landing exactly while the accept signal itself is in flight can still deliver accept-then-end to the box. It is outside the reported bug and untouched.
- The Answer button itself has no disabled state; it does not need one now, because the first tap moves the phase to `.connecting` and the button leaves the screen. Left as is to keep the diff on the answer path.
- `declineCallInternal` still only acts while `.incoming`. After this fix, tapping Answer removes the Decline button in favour of End call, which matches the CallKit behaviour; no change made.
- The known failure `CallTests.testAudioOwnershipFirstLiveOwnsAndClosePromotes` remains exactly as before (allowed; not touched).

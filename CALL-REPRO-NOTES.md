# First call repro — notes (Dec 9, 2026)

## Verdict up front

The seeded-pin failure that blocked the first attempt is fixed, the
two-sim proof now passes, and the first voice call between the seeded
sims was attempted. Call setup works end to end on the client: the
invite was sent, signals flowed, and the far sim rang. Media never
connected, because the call was ended by CallKit about a second after
it started, before any answer. Details and raw log lines follow.

## The block and the fix

First attempt (same day, earlier): both erased/installed/seeded sims
imported the seed onto the House shell, but every node request died
with TLS system-trust failure -9802, Bedrooms stayed empty, and no
call target existed. Diagnostics showed the stored seed pin did reach
the signed client configuration, and the pin delegate accepted the
challenge, after which CFNetwork re-evaluated the credential with its
own AnchorTrusted/SSLHostname policy and still failed the connection
(the box leaf is self-signed with no IP SAN). A minimal in-simulator
probe proved plain and anchor-mutated `URLCredential` overrides both
fail on this OS, while an `NWConnection` with
`sec_protocol_options_set_verify_block` succeeds against the live
node.

Fix (on `feat/sim-seed-import`, merged to main as ac8493a): pinned box
requests now run over `PinnedNWTransport` (HTTP/1.1,
`Connection: close`) whose TLS verify block accepts only the pinned
leaf SHA-256 fingerprint, fails closed, and records mismatches in
`TlsPinRejectionLog`. Unpinned clients keep the URLSession path.
Three reply-parsing unit tests cover Content-Length, chunked, and
error-status replies.

## Proof after the fix

- Branch suite: TinyWebTests 683 executed, 682 passed, 1 known
  failure (`CallTests.testAudioOwnershipFirstLiveOwnsAndClosePromotes`);
  TinyWebLiveProof skipped (no API key file in that worktree).
- Two-sim proof, clean build, erase/install/seed/launch on sim-lab-a
  and sim-lab-b: both renamed the seed to `tw-lab-seed.imported.json`,
  both show the lab House with members (Bench Joiner, Muse,
  muse-child, muse-parent, sim-iphone-a, sim-iphone-b) plus live
  announcement, and neither app process logs any -9802 or
  loader failure. Screenshots: `~/tinyweb-runner/sim-a-final.png`,
  `sim-b-final.png` (capture with `--display 1`; the default display
  renders black).
- Suite on merged main: TinyWebTests 703 executed with the same single
  known failure. `TinyWebLiveProofTests.testLiveProof` also runs in
  the main worktree (it has the local API key file) and fails waiting
  for enrollment approval, exactly as it did on main before this
  merge (see Dec 3 runner logs); it is environmental, needs a human
  approving pairing codes, and is unchanged by this work.

## Call attempt (sim-lab-a → sim-lab-b)

Drove sim-lab-a with idb: rotated landscape so every bedroom showed,
opened sim-iphone-b's bedroom, tapped Voice, allowed microphone.

Caller (sim-lab-a, 19:31:00): `Calls call path: outgoing for call
c2769b40`; `Relay servers included in call setup: 0`; `Engine
started … (video=false …)`; `Peer connection built with 0 ICE
server(s)`; `Local audio track created`; `Outgoing invite sent for
call c2769b40 to 1 device(s)` at 19:31:00.373; six host ICE
candidates gathered and sent; `Calls CallKit start action fulfilled`
at 19:31:01.286.

Callee (sim-lab-b, 19:31:01.12): six `Remote candidate … arrived
before its invite; queued`; `Invite for call c2769b40 arrived`;
`Calls reported call … to CallKit`; `Invite matched call c2769b40;
ringing`.

End (19:31:01.485, caller): `CallKit ended call c2769b40…`;
`Calls ended (via CallKit) call c2769b40`; ICE/peer/signaling states
closed. Callee logged `Calls ended (remote ended)` at 19:31:02.215.

## Reading

Call-setup activity is fully visible client-side and healthy:
identity, invite, offer/answer rails, ICE candidate exchange, and
CallKit ringing all fire in about a second. Two things to look at
next (not fixed here, report only): the call is ended via CallKit
roughly a second after starting on the simulator, before media can
connect, and call setup includes zero ICE servers, so only host
candidates are exchanged — fine for two sims on one Mac, not enough
for real NAT traversal. Nothing was tested outside the lab House.

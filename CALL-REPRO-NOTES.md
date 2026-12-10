# First call repro — notes (Dec 9, 2026, report only, no fix)

## Verdict up front

The call repro could not be attempted as specified, because its premise
— both seeded sims loaded in the lab House with members — does not hold.
Both sims import the seed (House shell, no join gate) but every node
request fails TLS system-trust evaluation, so no members load and there
is no member, bedroom, or chat target to call. The merge gate therefore
stopped this job before any merge, push, or call attempt.

## What was run

- Suite on `feat/sim-seed-import` (b11fc04, worktree
  `tinywebIosApp-seedimport`), destination sim-lab-a: TinyWebTests
  680 executed, 679 passed, 1 failed
  (`CallTests.testAudioOwnershipFirstLiveOwnsAndClosePromotes`, the
  known pre-existing failure); TinyWebLiveProof 1 executed, 1 skipped.
- Two-sim proof (simproof-final.sh pattern): fresh build from the
  branch, erase, install, seed (`seed-a.json` / `seed-b.json`), launch
  on sim-lab-a (96715DCC) and sim-lab-b (D09C0D80), screenshots and
  unified logs captured twice (first launch and a terminate/relaunch).

## Per-sim results

- Seed import itself works on both sims: `tw-lab-seed.json` was renamed
  to `tw-lab-seed.imported.json` in each data container, and both apps
  open on the House shell instead of the join gate.
- sim-lab-b screenshot (both launches): House with error banners
  ("Some things could not be loaded … (connection problem)", "Could
  not load family configuration; … Can't reach the family box") and
  Bedrooms reading "No one here yet. Let someone in at the front door."
  — an empty House, not the lab House with members.
- sim-lab-a screenshots render solid black via `simctl io` (a capture
  artifact also present in the Dec 7 run), but its process log is
  identical in substance to sim-lab-b: import done, all loads failing.
- TLS criterion fails on both sims: sim-lab-a logged 483 lines matching
  `-9802`, sim-lab-b 455, including "ATS failed system trust",
  "Connection 1: system TLS Trust evaluation failed(-9802)", and
  "Trust evaluate failure: [leaf AnchorTrusted SSLHostname]" against
  `https://100.122.205.122:8443/…` (household/config, users, groups,
  calls/signals, and every other loader). No request succeeded.
- Cross-checks: the node's presented leaf fingerprint (openssl from
  the host), its published `/node/info` `tls_cert_sha256`, and the pin
  in both seed files all agree (`80d4f09d…36686e`), so the seed pin is
  correct for this direct route; the live clients still go out on the
  plain system-trust session instead of the pinned one. The unit suite
  (including the b11fc04 stored-pin regression tests) passes, so this
  is a live-path gap, not a fixture or certificate problem.
- The preserved Dec 7 `sim-a.png` from simproof-final shows the same
  empty-House/connection-problem screen, so this failure predates this
  run; the earlier proof only checked build/install/launch, not the
  loaded contents.

## Call attempt

- Not attempted: with Bedrooms empty on both sims there is no member
  to open, no direct thread, and no Voice call button to tap. Client
  side, the only call-related activity visible is the standing poll:
  repeated `[win.tinyweb.tinyweb:Calls] Call signal poll failed`
  (TinyWebClientError transport) against `/calls/signals`, each attempt
  dying in the same -9802 trust failure. There are no "Outgoing invite
  sent" lines and no call-setup activity of any kind, because
  `startCall` is unreachable without a loaded member and its devices.
- Next step (outside this job): find why the stored seed pin never
  reaches the live signed client's session in the
  erase → install → seed → first-launch path (and relaunch path),
  re-run this proof, and only then retry this call repro.

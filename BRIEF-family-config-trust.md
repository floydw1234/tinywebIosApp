# BRIEF — family-config trust failure (follow-on to e62e02d)

Work in the worktree on branch `fix/family-config-trust` (based on main
e62e02d). Implement all four changes plus tests. Do not merge; leave the
branch committed and clean.

## The live failure you are fixing

William founded the Floyd family on a tunnel-fronted box
(https://home.tinyweb.win; the route presents Cloudflare's edge cert
F5F87FA6…, the node publishes its own leaf hash 918F00B3…). Founding
succeeded, but every subsequent load in that family fails with "This
phone does not trust the family box's security certificate." Server
evidence: the box received push registrations only during the founding
minute and never again — the phone's effective pin for the family is
the published hash, not the presented cert.

Root cause (established by tracing every writer of `meta.tlsCertSha256`):
`TlsPinning.pinAfterReply(existing:reply:)` ADOPTS a reply's
`tls_cert_sha256` whenever no pin is established yet. A reply hash is
the node's self-asserted published hash — it was never presented by the
route. When setup's presented-cert learn step establishes nothing in
the throwaway enrollment store (probe + node/info both fail
transiently, so the founding POST runs unpinned and succeeds on system
trust alone), the founding reply's published hash becomes the family's
stored pin — and every later pinned load hard-fails. A stored pin must
only ever be a certificate the route actually presented in a successful
connection.

## Change 1 — replies never create or replace pins (TlsPinning.swift)

- `pinAfterReply(existing:reply:)` must return the established pin,
  unchanged, in every case: differing reply → existing; reply with no
  existing pin → nil (NOT the reply); equal reply → that same value.
- Update `shouldAdoptReplyFingerprint` and the doc comments to match:
  a reply hash is a cross-check only, never a pin source.
- Find the tests added in e62e02d that assert adoption-when-no-pin
  (e.g. `testBeginReplyHashAdoptedWhenNoPinEstablished`) and rewrite
  them to assert the new semantics.

## Change 2 — keep what already works

Do NOT change: `learnedSetupPin` (presented wins), the probe
(`PresentedCertificateProbe` / capture delegate), runtime enforcement
(`evaluatePin`; stored-pin mismatch = hard failure), or
`ensureBoxTlsFingerprint`'s client-pin fallback for the setup session
itself (pinning the published hash on the setup client is the
direct-route lifeline for self-signed boxes — a successful pinned
handshake presentation-verifies it, and `establishedTlsPin()` may then
legitimately store it). With Change 1, the founding/joining meta pin
becomes exactly `establishedTlsPin()`: presented when captured,
published only when a pinned handshake actually succeeded under it,
nil when setup ran unpinned.

## Change 3 — self-heal a wrong stored pin on load (AppModel + Enrollment)

A family already holding a wrong pin (William's phone) can never load,
so it can never heal through the load path itself. Add a bounded
repair, used by `AppModel.refreshFamilyConfig`:

- `TlsPinningSessionDelegate` records every pin rejection (expected,
  actual, date, base URL) into a small thread-safe shared log
  (`TlsPinRejectionLog`, keyed by base URL, with a
  `recentRejection(for:within:)` lookup). Only the pinning delegate
  records; the probe delegate does not.
- `EnrollmentManager` gains:
  - `func reprobePresentedPin() async -> String?` — the presented leaf
    fingerprint from the existing probe machinery (ignore the
    published hash).
  - `func healTlsPinIfRejected() async -> Bool` — true only when ALL
    hold: a rejection was recorded for this client's base URL within
    the last 5 minutes; a stored pin exists; the reprobe captures a
    presented fingerprint that DIFFERS from the stored pin. Then store
    the presented fingerprint through the existing
    `rememberTlsCertSha256` path (which also refreshes the client pin)
    and return true. Otherwise change nothing and return false.
- `AppModel.refreshFamilyConfig`: in its catch, when the failure is a
  transport/trust failure, call `healTlsPinIfRejected()`; if it heals,
  rebuild the signed client (`buildSignedClient()`) and retry
  `fetchFamilyConfig()` exactly once, publishing the retried result.
  Because config is refresh step #1 and every later loader reads
  `signedClient` fresh, one heal repairs the whole refresh pass.
  Bound: at most one heal attempt per refreshFamilyConfig call; a
  failed heal leaves the current warning behavior untouched.

## Change 4 — stop mislabeling network failures as certificate failures

`TinyWebClient.transportError` currently maps ANY error that "looks
like" a certificate failure (including plain `URLError.cancelled` and
`secureConnectionFailed`) to the trust message whenever a pin is
configured — so stalls/cancellations on a bad network masquerade as a
certificate problem. Narrow it: use the trust message ONLY when
(a) the rejection log holds a rejection for this client's base URL
within the last 60 seconds, or (b) the error is a cert-specific
URLError (`.serverCertificateUntrusted` or
`.clientCertificateRejected`). All other errors keep the generic
transport message. A genuine pin mismatch still produces the trust
message: the delegate records the rejection synchronously during the
challenge, before the error propagates. Keep the pin-configured
precondition.

## Tests (add/extend; suite destination = iOS Simulator)

1. pinAfterReply: (nil, published) → nil; (presented, differing
   published) → presented; (presented, equal) → presented;
   (nil, nil) → nil.
2. Founding under total learn failure (manager level, stub
   transport): presented-probe seam returns nil AND stub node/info
   throws → `setupFounder` succeeds via the stub → the saved meta's
   pin is nil, NOT the reply's published hash (the reply carries a
   published hash). This is William's scenario.
3. Founding with the probe seam returning a presented fingerprint
   that differs from the reply's published hash → meta pin ==
   presented. (May already exist from e62e02d; keep or add.)
4. Cold relaunch + switch: from a `FamilyStore` (in-memory
   persisting) holding the records from (2)/(3), build a FRESH
   manager over `store(for:)` and assert its signed client's
   configuration pin equals the record's pin; with two families
   present, switch away and back (the existing MultiFamilyTests
   harness) and assert each family's pin is unchanged and never
   crosses.
5. Heal: stored pin == published (wrong), a rejection recorded for
   the base URL, probe seam returns the presented fingerprint →
   `healTlsPinIfRejected()` is true and the stored pin becomes the
   presented one. Negative: no recorded rejection → false, pin
   unchanged. Negative: reprobe presents the SAME fingerprint as
   stored → false.
6. transportError mapping: `.cancelled` with no recorded rejection →
   generic message (not the trust text); `.cancelled` WITH a recorded
   rejection for the base URL → trust text; `.serverCertificateUntrusted`
   → trust text.

## Done means

- Full TinyWebTests suite on the simulator, fresh run: green except
  the known pre-existing failure
  `CallTests.testAudioOwnershipFirstLiveOwnsAndClosePromotes`.
- Branch committed, worktree clean, a short summary of the diff in
  your final log lines.

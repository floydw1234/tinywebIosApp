# Brief — iOS: include box reader pubkeys in group session shares (S5 follow-on, reverse parity gap)

Base: iOS main **e648c2a**. Branch: `feat/ios-box-share`, in a NEW worktree
(`~/Documents/codingProj/tinywebIosApp-boxshare`). Do NOT touch
`feat/sim-seed-import` or any other worktree/branch.

## Why

Server S5 (merged, live-proven in the lab Dec 3) lets a family box scan a
monitored kid's messages when the kid's client hands the box's reader key a
share of the group session key. The webui does this and Android does this
(merged Dec 5/6, Android main 965e4db). iOS does NOT: iPhone-sent kid
messages still cannot be box-scanned. This brief is the iOS half — the last
missing client. Parity audit: `parity-audit-2026-12-07.md` item #7 /
mirror queue item 5.

## Proven references (copy their semantics exactly)

- Android (the mirror to match):
  - `wire/.../NodeClient.kt`: `ShareRecipientSet(devices, boxReaderPubkeys)`
    (commits 4951de5/965e4db) — decoded by `parseShareRecipients`; a
    missing `box_reader_pubkeys` field decodes as an empty list.
    `shareTargets` = device pairs first, then one `(reader, reader)` pair
    per box reader.
  - `wire/.../Chat.kt` `distributeSessionShares` (Android commit 4951de5):
    device shares first, then ONE share per box reader addressed to that
    pubkey as BOTH member and device, through the same
    `buildShareEnvelope` path. Each failed share becomes a warning
    (`share to box reader <short> failed: …`); it throws
    `Could not hand out the group key to any device: …` ONLY when every
    attempted share failed (attempted = devices + box readers; zero
    attempted = no error, no warnings).
  - App call site (Android commit 14f62e8): only the share-BUILDING site
    (the send path's new-session distribution) changed. Read-only
    share-recipient lookups keep reading `.devices` only.
  - Tests: `wire/.../BoxReaderShareTest.kt` + `app/.../BoxShareWiringTest.kt`
    (commit 0228b51).
- Webui (the original): `~/TinyWebC-wt-webui/webui/src/utils/groupSession.ts`
  `startGroupSession` reader loop (~:539-556) and `ShareRecipientSet` in
  `src/api.ts` (~:587, `box_reader_pubkeys: string[]`).

## Server contract (do not change the server; verified Dec 7 on spark,
`~/TinyWebC` branch rust-port @ 408d8e2)

- `GET /groups/:id/share-recipients?sender_device=<hex>` reply JSON
  (rust `api.rs` ~:10795-10820, from `sessions::compute_distribution`):
  `{group_id, devices: [{member_pubkey, device_pubkey}], metadata_parents,
  full_parents, box_reader_pubkeys: [<hex reader pubkey>, …]}`.
  Field name is exactly **`box_reader_pubkeys`**, values are hex pubkeys.
- The box populates `box_reader_pubkeys` ONLY when (rust
  `sessions.rs` `compute_distribution` + `store.rs`
  `household_box_reader_pubkeys()`): some kid (role `user`) in the
  conversation is at effective visibility **Full**, AND a box is flagged
  `key_holder` with a recorded reader pubkey. Otherwise the list is empty.
  The client does NOT gate: it always includes the readers the box lists;
  the box decides.
- Box-side acceptance (rust `api.rs` content-submit, ~:5590+; rust
  `sessions.rs` `accept_box_share`): a share is treated as a box share
  when recipient member == recipient device == a listed reader pubkey.
  Fail-closed gates on the box: LIGHT-posture datasets refuse box shares
  outright; no scanner → 403; sender must be enrolled; the reader key
  unwraps the share and stores `received` session state so the scanner
  can decrypt. A share built any other way (e.g. member≠device) is NOT
  accepted as a box share — addressing must be member=device=reader.

## iOS state today (verified Dec 7, main e648c2a)

- `TinyWeb/Protocol/Client.swift` ~:613 `ShareRecipientSet` has ONLY
  `group_id / devices / metadata_parents / full_parents`. It is a
  synthesized-Codable struct, so the server's `box_reader_pubkeys` field
  is silently dropped on decode.
- `TinyWeb/Protocol/Client.swift` ~:1470 `getGroupShareRecipients(groupId:
  senderDeviceHex:)` is the only fetcher.
- The ONLY production share-building site:
  `TinyWeb/Protocol/GroupSession.swift` `ensureSession(using:groupIdHex:)`
  (~:692) → `startSession(groupIdHex:devices:metadataParents:now:)`
  (~:272), which builds one share per device via `buildShareEnvelope`
  (~:163) and throws when every device share failed. `ensureSession`
  then submits the envelopes, appending `share submit failed: …`
  warnings, and throws when `warnings.count == recipients.devices.count`.
  There are no other production callers of `startSession` (tests in
  `TinyWebTests/SWP2Tests.swift` call it directly).

## Work

1. **`ShareRecipientSet` gains the field** (`Client.swift`):
   `public var box_reader_pubkeys: [String]` (hex reader pubkeys, in the
   server's order). Decoding MUST tolerate a missing field → `[]`
   (older boxes / other replies): use a custom `init(from:)` with
   `decodeIfPresent(...) ?? []` for this field (the pattern
   `HouseholdMember` already uses for `parents` in the same file), or an
   equivalent that provably decodes absence as empty. Keep an explicit
   memberwise-style public init with `box_reader_pubkeys` defaulting to
   `[]` so existing constructions keep compiling. Encoding must emit the
   field under exactly `box_reader_pubkeys`.
2. **Share building** (`GroupSession.swift`): `startSession` takes the
   box reader pubkeys (new parameter `boxReaderPubkeys: [String] = []`,
   or an equivalent shape — keep existing test call sites compiling) and,
   AFTER the per-device shares, builds ONE share per reader pubkey
   addressed member=device=that reader pubkey, through the SAME
   `buildShareEnvelope` path. Mirror the webui/Android semantics exactly:
   - a failed box share is a warning (`share to box reader <short>
     failed: …` — match the existing device-warning wording shape),
     never a hard failure by itself;
   - the all-failed throw counts attempted = devices + box readers:
     throw `Could not hand out the group key to any device: …` only when
     attempted > 0 and every attempted share failed. (Today's
     devices-only check must be widened, in BOTH `startSession` and the
     submit-failure check in `ensureSession`.)
   `ensureSession` passes `recipients.box_reader_pubkeys` through.
   No other call sites change behavior; there are no read-only
   share-recipient lookups on iOS to adjust (verify by grep and say so
   in the report if true).
3. **No UI changes. No server changes. No Android/webui changes.**
   No changes to metadata-parent handling.
4. **Tests** (new file, e.g. `TinyWebTests/BoxReaderShareTests.swift`,
   mirroring Android's `BoxReaderShareTest`):
   a. Decode a share-recipients JSON WITH `box_reader_pubkeys` → the
      field is kept alongside the device pairs; encode the value back →
      the JSON contains `box_reader_pubkeys` with the same values;
      full round-trip equality.
   b. Decode the same JSON WITHOUT the field → `box_reader_pubkeys == []`,
      no error.
   c. `startSession` with one device + one box reader → exactly one extra
      envelope, addressed member=device=reader pubkey, and the reader
      identity can unwrap the session root key from it (mirror Android
      test (b): parse the share, check recipient fields + content type,
      open it as the reader).
   d. A failing box share degrades to a warning while the device share
      still lands; the throw fires only when EVERY attempted share
      fails; zero attempted shares → no throw, no warnings.
      (If the iOS harness makes a literally-failing box share awkward to
      construct, use an invalid-hex reader pubkey to force the build
      failure — and say so in the report.)
5. **Full suite** in the job (see Rules) and a written report at the end:
   each numbered item, how it mirrors Android/webui, every judgment
   call, anything not verified.

## Rules

- Work only in the `tinywebIosApp-boxshare` worktree, branch
  `feat/ios-box-share`, off main e648c2a. Commit with clear messages.
- Full suite command (simulator id is the standing test destination):
  `xcodebuild test -project TinyWeb.xcodeproj -scheme TinyWeb
  -destination 'platform=iOS Simulator,id=ABAB6203-5A42-4F73-9C8F-9F47CD339978'
  DEVELOPMENT_TEAM=RC44X9237L`
  (match the exact project/scheme form previous worker jobs in this repo
  used if it differs). Baseline at e648c2a: 680 executed, 1 failure =
  the known `CallTests` audio-ownership failure ONLY
  (`TinyWebLiveProof` is environment-bound and excluded). Report the
  new totals; any other failure is a stop-and-report, not a fix-by-guess.
  Note: xcodebuild test sometimes hangs at 0% CPU after writing complete
  results; if so, extract the tally from the output and move on.
- Do NOT merge. Do NOT install on any device. No TestFlight.
- Do NOT delete anything. Do NOT touch
  `TinyWebTests/PinDiagnosticTests.swift` if present.
- Live-proof status is OUT of scope: this change is unit-proven only.
  The phone→box share path stays UNPROVEN live until a monitored kid's
  iPhone-sent message is actually flagged by the lab box — do not claim
  otherwise in the report.

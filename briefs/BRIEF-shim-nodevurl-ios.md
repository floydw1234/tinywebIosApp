# Brief: shim-no-dev-url-default — iOS slice (CB-7)

A blank or unset family box URL must never silently become
`https://dev.tinyweb.win/api`. Today iOS invents that dev box in
three places: `TinyWebClientConfiguration.defaultBaseURLString`
(`TinyWeb/Protocol/Client.swift`, used by `fromInfoPlist` whenever
`TWNodeBase` is empty), `FamilyRecord.nodeURL`'s force-unwrapped
fallback to the same constant (`TinyWeb/Protocol/FamilyStore.swift`),
the `AppModel()` convenience-init fallback to the same constant
(`TinyWeb/UI/AppModel.swift`), and the committed build default
`TW_NODE_BASE = https://dev.tinyweb.win/api` (`Config.xcconfig`).
A phone whose family URL is blank therefore talks to — and
registers push with — the developer's box instead of refusing.
The Android slice is merged (`83e6a3a`, main `bd0c0c7`): resolution
goes through one gate, an absent URL throws / banners visibly, and
push/wake/location skip. This slice mirrors that behavior on iOS,
adapted to the iOS store's ownership. iOS only; no Android changes.

## Hierarchy fit (who owns the state, who owns the refusal)

- **Single source of truth:** the family's own box URL. For an
  enrolled family that is `FamilyRecord.nodeURLString`, persisted
  by `FamilyStore` at setup/join (the URL carried by the scanned
  code) and mirrored for the legacy single enrollment by
  migration. A blank/unset value is an *unconfigured state*, never
  a pointer at the dev box.
- **Build seed (pre-family only):** `TWNodeBase` / `TWApiKey`
  (Info.plist, fed by `Config.xcconfig`, overridable by the
  gitignored `Local.xcconfig` on the build Mac), resolved by the
  existing owner `TinyWebClientConfiguration.fromInfoPlist`. Its
  only pre-family jobs are seeding the enrollment template client
  and naming the legacy enrollment's box during migration. It is
  never a per-family fallback: once a family record exists, the
  record's URL is where the phone talks.
- **URL shape rule (one owner):** what counts as a family box URL
  — non-blank, parseable, `http`/`https`, non-empty host — is
  already owned by `EntryCode.parse` in
  `TinyWeb/Protocol/QRPayload.swift`. The persisted-record reader
  (`FamilyRecord.nodeURL`) reuses that same rule; no second
  validator and no copy-pasted variant.
- **Resolution → configuration:** `AppModel.configuration` follows
  the active family record when one exists, else the build seed.
  `TinyWebClientConfiguration.baseURL` becomes `URL?`: `nil` is
  the explicit *unconfigured* value (no host is invented to fill
  it). This is the existing resolution owner carrying the absent
  case honestly — no new resolver type, no second gate object,
  no placeholder URL constant.
- **Refusal owner:** whoever owns resolution today owns the
  refusal. `fromInfoPlist` throws the new
  `TinyWebClientError.missingBaseURL` on an empty/whitespace base
  instead of substituting the dev default, and
  `TinyWebClient.makeRequest` throws the same error before any
  transport when `baseURL` is `nil` — so wire, push registration,
  VoIP wake fetches, and location publishing (all of which go
  through `TinyWebClient`) refuse at the one client gate.
  `AppModel` owns the visible consequence on top of that (it
  already owns bootstrap, the shell route, and error surfacing):
  `buildSignedClient()` and `startPolling()` refuse visibly
  (signed client stays nil, `errorMessage` shows the missing-box
  message routed through `FriendlyError`), backup recovery sets
  `backupRecoveryError`, invite payloads are not minted against
  an absent box, and the "Family box" settings row shows the
  missing message instead of a URL. The refusal copy lives once,
  on `TinyWebClientConfiguration.missingBaseURLMessage` (same
  wording as Android's `NodeUrlGate.MISSING_MESSAGE`), mapped
  through `FriendlyError` like every other failure.
- **Fix path stays open:** scanning a setup/invite code supplies
  the family's URL directly (`EntryRoute` → temp manager →
  `newFamilyRecord`), so an unconfigured phone configures itself
  by scanning — the refusal only blocks talking to a box nobody
  named. No format change: same Keychain item, same JSON shape;
  a record with a blank stored URL now reads as unconfigured
  instead of as the dev box.

## ROUTES

ROUTES: none. No server or wire HTTP route changes.

Evidence (read-only check against the box parser in
`~/TinywebRust/rust/src/api.rs`): `pub fn route(path: &str) ->
Route` (api.rs:1038 ff.) maps request paths to routes and is
untouched by this slice — no row added, removed, or altered, and
no configured-family client request changes shape. The server's
own box-URL handling, `founding_validate_box` (api.rs, ~10239),
trims the supplied `base_url` and validates it by
`GET {base}/node/info` (`service == "tinyweb"`) plus
`GET {base}/datasets`; that validation is server-side founding
logic and needs no change, because this slice's refusal happens
client-side *before* any request is sent. Nothing here needs a
new endpoint to say "no box configured".

## What changes (iOS touch list)

- `TinyWeb/Protocol/Client.swift` — delete
  `defaultBaseURLString`; `baseURL: URL?`; `fromInfoPlist` throws
  `missingBaseURL` on blank; new `missingBaseURL` error case +
  `missingBaseURLMessage`; `makeRequest` refuses before transport
  when unset; `baseURLString` optional-safe; pinned-session and
  pin-rejection paths guard the optional.
- `TinyWeb/Protocol/QRPayload.swift` — extract the existing
  node-URL shape rule into one shared validator used by both
  `EntryCode.parse` and `FamilyRecord.nodeURL`.
- `TinyWeb/Protocol/FamilyStore.swift` — `FamilyRecord.nodeURL`
  becomes `URL?` (blank/invalid → `nil`; dev fallback and its
  force-unwrap deleted).
- `TinyWeb/Protocol/Enrollment.swift` — `managerForFamily` takes
  `URL?`; TLS probe/pin-heal paths guard an absent base URL
  (already nil-returning on failure).
- `TinyWeb/UI/AppModel.swift` — convenience init: build config
  via `try? fromInfoPlist()` else an explicitly unconfigured
  configuration (no dev URL); legacy migration only when a build
  URL exists; `buildSignedClient` / `startPolling` visible
  refusals; backup-recovery, parent-invite, remote-invite, and
  registry-sync sites guard the optional; wake/push inherit the
  refusal through the nil signed client + client gate.
- `TinyWeb/UI/FriendlyError.swift` — classify `missingBaseURL`
  to the one missing-box message.
- `TinyWeb/UI/JoinPeopleViews.swift` — "Family box" row shows the
  missing message when unconfigured.
- `Config.xcconfig` — committed `TW_NODE_BASE` default becomes
  empty (unconfigured); `Local.xcconfig` override unchanged.
- `TinyWebTests/SWP2Tests.swift` — the empty-plist “fallback”
  case now asserts the refusal. `TinyWebLiveProof` — clean skip
  when the build is unconfigured (same spirit as its existing
  no-API-key skip).
- `TinyWebTests/ShimNoDevUrlTests.swift` (new) — blank build URL
  refuses; blank/garbage persisted URL reads unconfigured; a
  client with no base URL throws before the transport is ever
  called (call count zero — proves no dev-box traffic); an
  enrolled AppModel on a blank-URL family refuses visibly
  (no signed client, missing message shown).

## Verification (this host: static only)

No Swift toolchain on this Linux host: nothing is compiled here
and no simulator is run. Verification is foreground static proof:
grep-prove no `dev.tinyweb.win` default and no
`defaultBaseURLString` remain in app code (app sources, tests,
live-proof, `Config.xcconfig`/`Info.plist`/project), the fallback
force-unwrap is gone, and the new refusal throws are wired.
**The Mac suite (`xcodebuild` build + `TinyWebTests` +
`TinyWebLiveProof`) gates any merge** and is owed by the
coordinator. No merges, no pushes from this worktree.

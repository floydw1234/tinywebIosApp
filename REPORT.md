# REPORT — Neighborhood founding flow, iPhone slice (`wt-foundingios`)

## What was built

End-to-end **neighborhood founding** UI and protocol wiring on tinyweb iOS:

- **Found** — Home family founder names a neighborhood; signs `TWCLANFOUND` + self admit/accept; `POST` hood `/neighborhood/found`; adds a local **clan** `FamilyRecord` on `<primary>/d/hood` and switches to it.
- **Invite** — Neighborhood founder enters target box URL + invited founder pubkey/name; **admits on hood first** (bench sequence), then `POST` primary `/neighborhood/invite` with remote-intro v2 (`TWREMOTEINVITE2`) invite body; surfaces **direct** delivery vs **words** (link + three words).
- **Front Door inbox** — Shown only for **home** family **founders**; `GET /frontdoor/inbox`; incoming accept/decline; outgoing status; words redeem via `/frontdoor/inbox/redeem`.
- **Membership** — Clan house screen lists hood members; neighborhood founder **remove** (`TWNBHREMOVE`); any active household founder **withdraw** (`TWNBHWITHDR`); non-founders read-only.
- **Digests** — `Digests.swift` mirrors `identity.rs` for all founding domains used on the wire.

## ROUTES (fields sent — checked against `/tmp/founding-ref/REPORT.md` + `identity.rs`)

Hood calls use client base `<box>/d/hood` (default dataset name `hood`); node paths below are relative to that base. Primary calls use the home `<box>` base (no `/d/...` prefix).

| Method | Path | Body / query fields (iOS) |
|--------|------|---------------------------|
| `POST` | `/neighborhood/found` | `neighborhood_name`, `household_id` (founder member hex), `founding_household_name`, `founded_at`, `signature` (`TWCLANFOUND`), `admit_signature` (`TWNBHADMIT` self), `accept_signature` (`TWNBHACCEPT` self) |
| `GET` | `/neighborhood/clan` | (signed, no body) |
| `GET` | `/neighborhood/members` | (signed, no body) |
| `POST` | `/neighborhood/admit` | `neighborhood_founder_pubkey`, `household_founder_pubkey`, `household_name`, `admitted_at`, `admit_signature` |
| `POST` | `/neighborhood/remove` | `neighborhood_founder_pubkey`, `household_founder_pubkey`, `removed_at`, `signature` (`TWNBHREMOVE`); optional `peer_node_pubkey` (sent when the removed family's box node key is known here, see Fixes F3) |
| `POST` | `/neighborhood/withdraw` | `neighborhood_founder_pubkey`, `household_founder_pubkey`, `removed_at`, `signature` (`TWNBHWITHDR`) |
| `POST` | `/neighborhood/invite` | `invite_id`, `neighborhood_name`, `neighborhood_dataset`, `neighborhood_founder_pubkey`, `neighborhood_household_id`, `founding_box_url`, `target_box_url`, `invited_household_founder_pubkey`, `invited_household_name`, `member_families[]`, `expires_at`, `verifier_hash`, `sealed_payload`, `signature` (`TWREMOTEINVITE2`) |
| `GET` | `/frontdoor/inbox` | (signed, no body) |
| `POST` | `/frontdoor/inbox/redeem` | Full founding payload (`invite_id`, `neighborhood_name`, `neighborhood_dataset`, `neighborhood_founder_pubkey`, `neighborhood_household_id`, `founding_box_url`, `target_box_url`, `invited_household_founder_pubkey`, `invited_household_name`, `member_families`, `expires_at`, `verifier_hash`, `sealed_payload`, `signature`) plus `word_key` |
| `POST` | `/frontdoor/inbox/accept` | `invite_id`, `accepted_at`, `accept_signature` (`TWNBHACCEPT`) |
| `POST` | `/frontdoor/inbox/decline` | `invite_id`, `neighborhood_founder_pubkey`, `household_founder_pubkey`, `declined_at`, `signature` (`TWNBHDECLIN`) |

### Digest layout (iOS `Digests` ≡ `identity.rs`)

| Domain | Layout |
|--------|--------|
| `TWCLANFOUND` | `SHA256(domain \|\| nf(32) \|\| SHA256(household_id) \|\| SHA256(neighborhood_name) \|\| founded_at le64)` |
| `TWNBHADMIT` | `SHA256(domain \|\| nf(32) \|\| hf(32) \|\| admitted_at le64 \|\| SHA256(household_name))` |
| `TWNBHACCEPT` | `SHA256(domain \|\| nf(32) \|\| hf(32) \|\| accepted_at le64 \|\| SHA256(household_name))` |
| `TWNBHREMOVE` | `SHA256(domain \|\| nf(32) \|\| hf(32) \|\| removed_at le64)` |
| `TWNBHWITHDR` | same shape as remove |
| `TWNBHDECLIN` | `SHA256(domain \|\| nf(32) \|\| hf(32) \|\| SHA256(invite_id) \|\| declined_at le64)` |

KAT vectors in `FoundingDigestTests` (independent `python3` / hashlib).

### Brief vs server

- Brief mentions `neighborhood_founder_pubkey` on **`POST /d/hood/neighborhood/found`**; merged server contract in `REPORT.md` does **not** require that field (founder implied by `TWCLANFOUND` signature). **Followed server.**

- Correction: the primary **`POST /frontdoor/inbox/decline`** body is three fields (`invite_id`, `declined_at`, `signature`), as the bench sends at `labproof_founding.py:198` and `handle_frontdoor_decline` (`api.rs:9432`) reads. The five-field decline body is the *hood* decline (`api.rs:8919`) the server forwards to itself. iOS still sends the five-field superset on the primary route; the server derives the two pubkeys itself and ignores the extra fields, so the wire behavior is harmless, but the earlier justification for it was wrong.

## Tests

```
xcodebuild test -scheme TinyWeb -destination 'platform=iOS Simulator,name=iPhone Duo,OS=27.1'
TinyWebTests: 767 passed, 0 failed
TinyWebLiveProof: 1 skipped (no TW_API_KEY)
```

New: `FoundingDigestTests`, `FrontDoorInboxViewModelTests`, `FoundingRecordTests` (found + inbox accept clan record).

## Live proof

`TinyWebLiveProof` still skips without `TW_API_KEY` / `Local.xcconfig`. **Not** driven against `scripts/run_founding_scratch.sh` from this worktree.

**Unproven on device:** direct box-to-box invite delivery, inbox replication timing, hood pairing before found, `peer_node_pubkey` on remove, words-only founding invite round-trip against a live box.

## Risks

- Hood URL defaults to `<primary>/d/hood`; boxes with non-`hood` dataset names need the clan record URL to match server `neighborhood_dataset`.
- Invited founder pubkey and household name are now optional (see Fixes F6). A roster admission still needs a household name, so an invite sent with the name blank is delivered but the admit waits for a re-send with the name, and the UI says so.
- Remove now passes `peer_node_pubkey` when this phone can learn it (see Fixes F3). When it cannot, the member card says so; the removal tombstone still applies and the removed box drops itself when it sees `removed`, but the founding-box unpair half does not fire in that case.

## Files (main)

- `TinyWeb/Protocol/Digests.swift` — founding digests
- `TinyWeb/Protocol/NeighborhoodFounding.swift` — types, invite builder, URLs
- `TinyWeb/Protocol/Client.swift` — hood + Front Door endpoints
- `TinyWeb/UI/AppModel.swift` — founding flows
- `TinyWeb/UI/FoundingViews.swift`, `HouseViews.swift` — UI

## Fixes (from the review packet, `ef8297f` brief)

- **F1 (Blocker B1) — redeem sends the full founding payload.** `Client.redeemFrontDoorInbox` now takes a `FoundingInvitePayload` and sends exactly the `parse_founding_payload` field set plus `word_key`, instead of only `{invite_id, word_key}`. `AppModel.redeemFoundingInviteWords` builds that payload from the *received* invite: the link the invited founder holds (the new "Received founding invite link" field, or a link already parsed as a remote-join link), or a stored received inbox invite. It never uses this phone's last issued invite (`foundingInviteLink`). To make the received link self-contained, the founding link's sealed payload is now a `FoundingSealedPayload` that carries the founding fields (neighborhood name and dataset, founding and target box URLs, invited founder and name, member families) alongside the usual sealed fields, so the invited founder can rebuild the whole payload after opening it with the three words. A link that cannot be opened with the given words, or that does not carry founding details, now surfaces an error instead of a 400 from the server.
- **F2 (Blocker B2) — invite uses the hood base from both entry points.** `inviteFamilyToNeighborhood` now derives its hood base with `NeighborhoodFoundingURLs.hoodBase(from:dataset:)` from the active family's URL, the same helper `foundNeighborhood` uses. From the home Front Door this appends `/d/<dataset>` to the primary base; from the clan roster it keeps the clan URL. The clan dataset name is taken from the active clan record when one exists. Accept now also derives the local clan URL from the invite's own `neighborhood_dataset` instead of always the default.
- **F3 — remove passes `peer_node_pubkey` when the phone can know it.** The member row carries no node key, and no roster or pairing record on the phone maps a household founder to a box node key. The one place the phone knows a member family's box address is the outgoing founding invite it sent to that family. `removeNeighborhoodFamily` now looks the removed family up in the outgoing inbox (in memory, or fetched from the primary box), reads that box's node key from its unsigned `/node/info` (`NodeInfo.node_pubkey`, with this box's TLS pin stripped), and passes it as `peer_node_pubkey`. **Limitation (named and surfaced):** when no outgoing invite to that family is known here, or that box does not answer, the phone genuinely cannot know the node key. It then removes without the field and shows a notice on the member card saying the founding box could not unpair the box directly. The tombstone still applies, and the removed box drops itself when it sees `removed`.
- **F4 — no silent founding early-returns.** Redeem, accept, and decline now set a visible error when the caller is not a founder and when the identity or signed client is unavailable. The same treatment was applied to invite, remove, and withdraw. The mislabeled accept error is fixed: a missing or empty `invited_household_name` now reports that the invitation does not name the household (a data problem), and only a non-founder caller gets the "only the invited family founder can accept" message.
- **F5 — tests.** `testRemainingFoundingDigestVectors` adds hard-coded KAT literals for `TWNBHADMIT`, `TWNBHREMOVE`, `TWNBHWITHDR`, `TWNBHDECLIN`, and the founding-invite `TWREMOTEINVITE2` digest. All five were computed independently with `python3`/`hashlib` from the `identity.rs` layouts (inputs: founders `0xAA`/`0xBB` ×32, `"Household B"`, timestamps `1700086402`–`1700086405`, invite id string `"0123456789abcdef0123456789abcdef"` for decline; invite `0x11` ×16, sponsor `0xAA` ×32, role `0`, kind `0`, `"household-test"`, expiry `1700086406`, verifier `0xCC` ×32 for the remote digest). Computed values: `TWNBHADMIT` `56066f3c9ad29c57defe8eb8a56afefe6603d78e9902089a80e13c3a0b3cfdf5`, `TWNBHREMOVE` `6f76114d8583b0112f568c0c3936c4f1d46f29e5e7db57de229c87e01dd1e972`, `TWNBHWITHDR` `fd2549017c5de3406c32cc7187d81e35612a44b5b930240f0888e9b7a0904db5`, `TWNBHDECLIN` `fd4bd80bc03bf1f1bc279181a41064f88535e8dca3a0f65a559652e2c7d188ee`, `TWREMOTEINVITE2` `2e8f0dc91f8ce6421c8b6b3391d5e701b9d07625db0fe5b6d98c2bf527a5e15f`. New `FoundingRequestShapeTests` assert the invite builder emits exactly the `parse_founding_payload` keys, omits `invited_household_founder_pubkey` when blank, the redeem body is the full payload plus `word_key`, a stored invite rebuilds the redeem payload, and a received link rebuilds the same payload. `testInviteFromHomeAdmitsOnHoodBeforeIssuingInvite` drives the home Front Door entry against a mocked transport and asserts the hood admit is called before the invite issue, that the admit goes to the `/d/hood` base, and that the invite goes to the primary base.
- **F6 — invited founder pubkey and name are optional in the invite UI.** Only the box URL is required. When the pubkey is blank, the invite body omits `invited_household_founder_pubkey` so the server learns it from the target box (`handle_neighborhood_invite`, `api.rs:9019`); a typed pubkey is validated as 64 hex characters and sent as before. When founder and name are both known, the hood admit still runs before the invite issue (the bench order). When either is blank, the phone cannot sign an admit yet, so it issues the invite first, then admits with the founder the server learned when a household name is known. If the household name is blank, the invite is delivered but the roster admission cannot be signed, and the UI says so plainly instead of leaving a silent half-sent state.

No test result is claimed for these fixes. They were written on Linux, where `xcodebuild` cannot run. The suite is to be run on the Mac against the baseline of 767 passed, 0 failed, and 1 skipped, plus the new tests.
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
| `POST` | `/neighborhood/remove` | `neighborhood_founder_pubkey`, `household_founder_pubkey`, `removed_at`, `signature` (`TWNBHREMOVE`); optional `peer_node_pubkey` (not sent yet from UI) |
| `POST` | `/neighborhood/withdraw` | `neighborhood_founder_pubkey`, `household_founder_pubkey`, `removed_at`, `signature` (`TWNBHWITHDR`) |
| `POST` | `/neighborhood/invite` | `invite_id`, `neighborhood_name`, `neighborhood_dataset`, `neighborhood_founder_pubkey`, `neighborhood_household_id`, `founding_box_url`, `target_box_url`, `invited_household_founder_pubkey`, `invited_household_name`, `member_families[]`, `expires_at`, `verifier_hash`, `sealed_payload`, `signature` (`TWREMOTEINVITE2`) |
| `GET` | `/frontdoor/inbox` | (signed, no body) |
| `POST` | `/frontdoor/inbox/redeem` | `invite_id`, `word_key` |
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

- Bench `labproof_founding.py` **`POST /frontdoor/inbox/decline`** omits `neighborhood_founder_pubkey` / `household_founder_pubkey` in JSON; server `REPORT.md` lists them. iOS sends **full** decline body per server `REPORT.md`.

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
- Invited founder pubkey is typed manually (no box directory lookup).
- Remove does not yet pass removed box `peer_node_pubkey` (replication stop relies on server defaults).

## Files (main)

- `TinyWeb/Protocol/Digests.swift` — founding digests
- `TinyWeb/Protocol/NeighborhoodFounding.swift` — types, invite builder, URLs
- `TinyWeb/Protocol/Client.swift` — hood + Front Door endpoints
- `TinyWeb/UI/AppModel.swift` — founding flows
- `TinyWeb/UI/FoundingViews.swift`, `HouseViews.swift` — UI
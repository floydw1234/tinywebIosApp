# Remote invites (link + 3 words) — iOS founder + joiner flows

## What was built

Branch `feat/ios-remote-invite` in worktree `~/Documents/codingProj/tinywebIosApp-rinvite`, cut from `main` at `9296031`. Not merged. Not installed on the physical iPhone.

**Crypto + wire (contract as specified, Dec 10):**
- `TinyWeb/Protocol/RemoteInvite.swift`: word normalization (trim, lowercase, single space); `word_key = SHA256("TWREMOTEWORDS1\0" || invite raw || words)`; `verifier_hash = SHA256("TWREMOTEVERIFIER\0" || word_key)`; founder digest `SHA256("TWREMOTEINVITE2\0" || invite || role_byte || sponsor raw || kind_byte || SHA256(household) || expires u64 LE || verifier)` signed with the founder MEMBER key (existing `SodiumKit` Ed25519 helpers); AES-GCM seal with wire bytes `IV(12) || ct || tag`, base64url no padding (built explicitly from nonce/ciphertext/tag, not CryptoKit `combined`); link build/parse for `<node>#/remote/<invite_id>/<sealed>`.
- `invite_id`: 16 random bytes, lowercase hex. Expiry: now + 24h. Roles user/super_user/fledgling (bytes 0/1/2), kinds resident/helper (bytes 0/1). Sponsor: picked sponsor for fledgling, issuing founder otherwise.
- `TinyWeb/remote-words.txt`: 2048 words generated from `/usr/share/dict/words` (lowercase a-z, length 3-8, unique, evenly spaced across the sorted list), committed as an app resource and loaded from the bundle. The list is not part of the wire contract.
- `TinyWeb/Protocol/Client.swift`: `GET|PUT /family/remote-add`, `POST /enroll/remote-invite`, `GET /enroll/remote-invite`, `POST /enroll/remote-invite/cancel` (all signed, same TWREQUEST signing as other calls), and unauthenticated `POST /enroll/remote-redeem` with `{invite_id, word_key, member_pubkey, device_pubkey, display_name, device_cert}` reusing the existing enrollment identity and `DeviceCertificate` code. Reply/status decoding is tolerant of wrapper and field-name variants because the server branch is unmerged and no live box could be checked.

**Founder UI (Front Door, founders only):** "Invite someone remotely" card with the remote-add switch shown and toggleable on the same screen, role/kind/sponsor (roster) pickers, Create, then the 3 words in large type with the voice-only warning ("cannot be shown again after you leave this screen — if lost, cancel and reissue"), Copy Link and system share sheet, and a waiting card with link, 24h expiry countdown, role/kind/sponsor, wrong-word attempts so far, polling refresh, and Cancel. One outstanding invite: an existing pending invite is shown instead of the create form, and a 409 from the box is shown plainly.

**Joiner UI (pre-enrollment gate):** deep-link entry via `onOpenURL` (the app had no OS deep-link route before; there are no associated domains, so universal links will not route to the app until that entitlement is added — the paste-the-link fallback on the join screen is the reliable path today), plus a `tinyweb`-style paste fallback. Three word boxes, local unseal preview of household/role/kind, and — when local unseal fails — the redeem is still offered so the box counts the attempt. On redeem the box's refusal text is shown verbatim (expired, used, cancelled, burned, wrong words); nothing fails silently. On success the joiner is enrolled locally (fresh keys, device certificate, family record added and switched to) and lands in the House. No QR anywhere; no "remote" badge in the joiner's UI.

**Assumptions to confirm against the server branch:** `household_id` is this phone's active family-record id (falling back to the founder member pubkey) because no household-id endpoint exists in the contract; sealed-payload `sponsor`/`issuer` are hex member pubkeys; `signature`/`verifier_hash` are hex; `device_cert` is the hex of the serialized device certificate, matching the existing enrollment code.

## Tests

New `TinyWebTests/RemoteInviteTests.swift`: 9 tests, all passing — word normalization, word-key/verifier/founder-digest vectors, seal/unseal round trip including the IV-prepended wire format and wrong-key failure, link build/parse, word-list resource (exactly 2048 valid unique words), and mocked-transport client tests (same stub style as existing tests) for remote-add/status and the unsigned redeem body.

Test vectors (computed independently with python3 hashlib, hard-coded in the tests):
- invite `000102030405060708090a0b0c0d0e0f`, words `apple banana cherry`
- `word_key` = `5b66c78d72f400ddd4e95f1deef86a1d12f189a911bda044a1b5e93ca034b732`
- `verifier_hash` = `11b8ce271c5cb9b26a5252c10a546289a750cf09667eeb9ed17522f635ba1cc1`
- founder digest (role user, kind resident, sponsor `0xAA`x32, household `household-test`, expires `1700086400`) = `f98373546827d48cf0f00d31dec5c83f8eb0b0285103cb89b60e87f5bbf8ded7`

Full suite, foreground on iPhone Duo simulator: 713 tests executed, 1 failure — `CallTests.testAudioOwnershipFirstLiveOwnsAndClosePromotes`, the known pre-existing failure allowed by the brief (verified by name in a separate targeted run). TinyWebLiveProof: 1 skipped. Everything else passed.

## Live proof still owed

**Live proof against a real box is still owed.** The box support exists only on an unmerged server branch and no live box runs it yet, so this build was verified only against the written contract and mocked transports. It does not work end to end until the server branch is merged and deployed, and the founder create, status/cancel, and joiner redeem flows are exercised against a real box. The household-id assumption and the tolerant reply decoding above must be checked against the real server at that point.

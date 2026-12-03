# Brief BK2 — backup keys in the iPhone app (iOS)

Repo: ~/Documents/codingProj/tinywebIosApp (this Mac). Create
branch feat/backup-keys-ios off main and work there. The server
half (BK1) is BUILT and verified; the contract below was read
from the built server code — implement against it exactly, and
flag any mismatch in your report instead of guessing.

## Product shape (William, Dec 2, 2026: "everyone gets a backup key")

Every member can create a backup key, save it as ONE encrypted
backup file (passphrase-protected), and use it on a new phone
to come back as themselves: the file restores their member key
locally, and the backup key blesses the new phone's device key
so the family box trusts it. Copy tone: plain, warm, honest
about "anyone with this file + passphrase can become you —
keep it somewhere safe and offline."

## Server contract (verified from the built BK1 code)

- POST /members/backup-key — TWREQUEST-authenticated (existing
  request machinery). Body JSON: backup_pubkey (hex),
  timestamp (unix secs), signature (hex) = member key's
  Ed25519 signature over the 32-byte digest
  SHA256("TWBACKUPREG\0" || member_pubkey || backup_pubkey ||
  timestamp as LE u64). The backup key must be a fresh keypair,
  different from the member key.
- GET /members/backup-key?member=<hex> — whether a backup is
  registered (returns the backup pubkey + updated_at, or none).
- DELETE /members/backup-key — member themself, or founder for
  anyone (no UI for the founder side in this brief).
- POST /enroll/backup-approve — no TWREQUEST (the new phone has
  no standing yet). Body JSON: member_pubkey, device_pubkey,
  device_label, timestamp, signature (all hex except label /
  timestamp) = BACKUP key's Ed25519 signature over
  SHA256("TWBACKUPBLESS\0" || member_pubkey || device_pubkey ||
  SHA256(device_label UTF-8) || timestamp as LE u64).
- Known-answer checks for your digest code (member = bytes
  0..31, backup = bytes 32..63, device = bytes 64..95,
  timestamp = 1700000000, label "Test Phone"):
  registration digest =
  7ab493af6bedef5ac5e04494fae7111b8d92eb366ca6db1abd0529292ff7f4d0
  blessing digest =
  5a00c774ba9c0636849ce2e349183cc546bc25462d7f47b1889a621d646cde7c
  Unit-test both. If your code disagrees, STOP and report —
  do not adjust the vectors.

## Deliverables

1. Backup key generation + registration, reachable from the
   Utility Room / identity settings area (follow the app's
   existing settings patterns): generate a fresh Ed25519
   keypair, register it, then REQUIRE the save step before
   declaring success: build the backup file (JSON: member
   pubkey, member private key, backup private key — the
   private keys encrypted with a key derived from a
   user-chosen passphrase, PBKDF2-HMAC-SHA256 >= 200k
   iterations + ChaCha20-Poly1305 or AES-GCM; salt and nonce
   in the file; follow any crypto utilities the app already
   has) and present it via the share sheet / Save to Files.
   Show registered state afterwards (GET), and offer Replace
   (new keypair + re-register; plain copy that the old file
   stops working) and Remove (DELETE).
2. Recovery entry on the not-enrolled (join) side, next to the
   existing join path, never trapping (Cancel/Back always
   available): "Recover with a backup" -> pick the file ->
   passphrase -> decrypt -> restore the member key into the
   app's normal identity storage -> generate a NEW device
   keypair with the device's usual label -> POST
   /enroll/backup-approve -> on success continue into the
   app's normal enrolled state/sync. Wrong passphrase, wrong
   file, server refusal: plain error, nothing half-restored
   (if the blessing is refused, do not keep the restored
   member key as an enrolled identity).
3. Unit tests: both digest vectors above; backup file
   encrypt/decrypt round-trip; wrong-passphrase rejection;
   registration request body shape (fields + signature
   verifies against the member key for a fixture keypair).
4. Full existing test suite must pass (build with
   DEVELOPMENT_TEAM=RC44X9237L; the two known pre-existing
   failures — CallTests audio ownership and the live-proof
   test — are documented and acceptable; anything else
   failing is yours to fix or report).

## Out of scope

No Android, no founder-clear UI, no server changes, no
TestFlight upload, no install to the phone. Report: files
changed, test results (with the suite totals), the exact
backup file format you built, and any contract mismatch.

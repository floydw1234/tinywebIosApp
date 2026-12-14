# BRIEF — Founding iOS fixes (F1–F6 from the review packet)

Branch: wt-foundingios (tip 4788d56 + this brief commit). Repo: tinywebIosApp.
Trigger: the independent review packet for 4788d56 returned DO NOT MERGE with
two wire blockers. The packet is the authority for the problem statements:
~/worker-logs/packet-foundingios-spark-report.md on spark, and the server
contract of record is TinywebRust REPORT.md + rust/src/api.rs +
rust/src/identity.rs (copies of the key refs were at /tmp/founding-ref/ on the
Mac; if gone, work from the packet's citations).

## ROUTES (from the server parser — verify each against api.rs before coding)

- POST /frontdoor/inbox/redeem — handle_frontdoor_redeem (api.rs:9175) via
  parse_founding_payload (api.rs:8268): FULL founding payload + word_key.
- POST /neighborhood/invite — api.rs:9019 / parse at 8268.
- POST /d/hood/neighborhood/admit — api.rs:8463.
- POST /d/hood/neighborhood/remove — api.rs:8872 (peer_node_pubkey unpairs).
- POST /frontdoor/inbox/accept — api.rs:9314. POST /frontdoor/inbox/decline — api.rs:9432.

## Fixes

- F1 (Blocker B1): redeemFoundingInviteWords / Client redeem must send the
  FULL founding payload (invite_id, neighborhood_name, neighborhood_dataset,
  neighborhood_founder_pubkey, neighborhood_household_id, founding_box_url,
  target_box_url, invited_household_founder_pubkey, invited_household_name,
  member_families, expires_at, verifier_hash, sealed_payload, signature)
  PLUS word_key — exactly the parse_founding_payload field set. Source the
  payload from the RECEIVED founding invite (the link the invited founder
  holds / a stored received invite), never from this phone's last issued
  invite. Parse the received link into that payload.
- F2 (Blocker B2): inviteFamilyToNeighborhood must derive the hood base via
  hoodBase(from:dataset:) (the helper foundNeighborhood already uses,
  NeighborhoodFounding.swift:193) for BOTH entry points (home Front Door and
  clan roster). Never use the active family's URL verbatim as the hood base.
- F3: removeNeighborhoodMember call from AppModel must pass the removed
  family's peer_node_pubkey (find where the phone already knows member node
  pubkeys — roster/pairing plumbing). If it genuinely cannot know it, say so
  in REPORT.md and leave a named, surfaced limitation — do not silently pass nil.
- F4: no silent early-returns in the founding paths: redeem / accept / decline
  must surface an error when identity or client is unavailable or the caller
  is not a founder. Fix the mislabeled accept error: missing
  invited_household_name is a data problem, not "Only the invited family
  founder can accept."
- F5: tests. (a) Hard-coded KAT vectors, computed INDEPENDENTLY (python3 /
  hashlib from the identity.rs layouts, literals in the test), for
  TWNBHADMIT, TWNBHREMOVE, TWNBHWITHDR, TWNBHDECLIN, and the founding-invite
  TWREMOTEINVITE2 digest. (b) Request-shape tests: invite builder emits
  exactly the parse_founding_payload keys; redeem body = full payload +
  word_key; invite flow performs hood admit BEFORE invite issue (mocked
  transport asserting call order and URLs — including that the home entry
  point's admit goes to the /d/hood base).
- F6: invite UI: make the invited founder pubkey/name OPTIONAL — when blank,
  omit invited_household_founder_pubkey so the server learns it from the
  target box (api.rs:9019). If a pubkey is typed, keep sending it. Keep the
  box URL the only required field, per the original brief.

## Also

- Correct the two wrong claims in the worktree REPORT.md the packet flagged:
  the redeem contract line (it is the full payload, not {invite_id, word_key})
  and the decline five-field justification (the primary decline body is three
  fields; the five-field body is the hood decline). Append a "Fixes" section
  to REPORT.md describing what changed per fix.

## Rules

- Run the full suite in the FOREGROUND and wait:
  xcodebuild test -scheme TinyWeb -destination 'platform=iOS Simulator,name=iPhone Duo,OS=27.1'
  Baseline is 767 passed / 0 failed / 1 skipped; your new tests add to that.
  Report exact final counts.
- Do not change server code, digests, or field names to make tests pass; the
  server contract is fixed. Digest layouts stay byte-identical.
- Commit on wt-foundingios with a clear message. Write /tmp/foundingfixes.done
  ONLY when everything above is done and the suite is green.

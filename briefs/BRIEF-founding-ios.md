# BRIEF — Neighborhood founding flow, iPhone slice

Repo: tinywebIosApp (work in the worktree you are given, branch wt-foundingios).
Design of record: neighborhood-founding-ux.md (project docs) — the settled rules:
a neighborhood has its own founder who decides; families must already exist;
a family joins only with its own founder's buy-in; founding grants no
membership or sight into other households.
Server contract of record: ~/TinywebRust/REPORT.md on spark, section
"Contract" (founding) + identity.rs digest code + the bench driver
scripts/labproof_founding.py — the bench driver is the ground truth for
the exact call sequence; mirror it.

## Server contract (already merged on TinywebRust main — do not change the server)

Hood dataset routes (TWREQUEST signed requests, as the app already does):
- POST /d/hood/neighborhood/found — body: neighborhood_name, neighborhood_founder_pubkey,
  household_id, founding_household_name, founded_at, signature (hex ed25519 over
  TWCLANFOUND digest: SHA256("TWCLANFOUND\0" || founder(32) || SHA256(household_id) ||
  SHA256(neighborhood_name) || founded_at_le64)).
- GET /d/hood/neighborhood/clan — clan-config + member rows.
- GET /d/hood/neighborhood/members — member list. Row fields: household_founder_pubkey,
  household_name, neighborhood_founder_pubkey, status (pending|active|removed|withdrawn),
  admitted_at, admit_signature, accepted_at?, accept_signature?, removed_at?, removed_signature?.
- POST /d/hood/neighborhood/admit — neighborhood founder signs TWNBHADMIT:
  SHA256("TWNBHADMIT\0" || nf(32) || hf(32) || admitted_at_le64 || SHA256(household_name)).
- POST /d/hood/neighborhood/accept — household founder signs TWNBHACCEPT (same shape, accepted_at).
- POST /d/hood/neighborhood/remove — neighborhood founder, TWNBHREMOVE; optional peer_node_pubkey.
- POST /d/hood/neighborhood/withdraw — household founder, TWNBHWITHDR.
- POST /d/hood/neighborhood/decline — invite_id + TWNBHDECLIN signature.
Verify every digest against identity.rs on spark before wiring; field names are exact.

Primary (Front Door) routes:
- POST /neighborhood/invite (neighborhood founder) — invite by target_box_url; response
  carries transport (direct|words), delivered, direction. Invite record fields per REPORT.
- GET /frontdoor/inbox — founders ONLY (non-founders get 401): incoming[] + outgoing[].
- POST /frontdoor/inbox/redeem — words fallback lands an invite in the inbox.
- POST /frontdoor/inbox/accept — invited founder buy-in; forwards the hood accept.
- POST /frontdoor/inbox/decline — decline + hood cleanup.
Invites reuse remote-intro v2 signing (TWREMOTEINVITE2, words + verifier) — the app
already has remote-intro code; reuse its signing/sealing helpers.

## Build (iPhone only this slice)

1. **Found**: a family founder can found a neighborhood from the Front Door:
   name prompt -> POST found -> on success create the local clan family record
   (kind .clan, P4/P5 plumbing) so the Neighborhood appears in the family
   switcher immediately, with this member as neighborhood founder.
2. **Invite a family**: neighborhood founder enters the other family's box URL
   -> POST /neighborhood/invite -> show the outcome plainly: delivered to their
   Front Door inbox, or (words transport) the link + three words to share.
   Surface the admit step exactly as the bench driver sequences it — if admit
   is a separate founder action, the UI performs it as part of sending the
   invite and says so; never leave a half-sent state unexplained.
3. **Front Door inbox**: founders only (hide entirely for non-founders).
   Incoming invitations show neighborhood name, founding family, current
   member families; Accept / Decline. Accept -> inbox/accept -> on success the
   clan record appears locally and the Neighborhood is in the switcher.
   Decline -> inbox/decline, invite gone. Outgoing list shows pending/accepted/
   declined state.
4. **Membership**: in the Neighborhood, the neighborhood founder sees member
   families with status; can remove a family (TWNBHREMOVE). Any household
   founder can withdraw their own family (TWNBHWITHDR). Non-founders see
   members read-only.
5. Follow the House design language (Liquid Glass, existing view patterns,
   P5's isClanFamily re-aiming). No new tabs. Never fail silently: every
   server refusal shows its reason in the UI.

## ROUTES section (route gate)

In your report, list every route above with the exact request fields you send,
checked field-by-field against REPORT.md and identity.rs. Any mismatch you
find between this brief and the server code: follow the SERVER and flag it.

## Proof bar

Full test suite in the FOREGROUND (no background test runs), existing 762
tests still green plus new tests for: digest vectors (TWCLANFOUND/TWNBHACCEPT
against the server specs), inbox view model (founder vs non-founder),
found/accept record creation. An app that builds is not proof the flow works:
also drive the flow against a local scratch box if the existing live-proof
harness allows, and say plainly what remains unproven live.

## Report

Write REPORT.md in the worktree root: what was built, the ROUTES table,
test counts, deviations from this brief, risks/unproven paths. Commit on
wt-foundingios. Do NOT merge, do NOT push, do NOT install. Write
/tmp/foundingios.done ONLY when the suite is green and the report is written.

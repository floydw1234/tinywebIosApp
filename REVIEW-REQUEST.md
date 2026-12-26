# REVIEW REQUEST — wt-family-neighborhoods-ios @ c634ce7f

You are a FRESH reviewer. You did not write this code. Do NOT edit product
code. Do NOT merge anything. Your only deliverable is REVIEW-PACKET.md written
into this worktree root (~/ios-family-neighborhoods/REVIEW-PACKET.md).

## What this branch is
Claude's family-neighborhoods iOS branch, one of a trio that lands together
or not at all (server ae45729 in ~/tw-family-neighborhoods + Android 56e2349
in ~/android-family-neighborhoods + iOS c634ce7f). Intent: each family's box
owns its neighborhood membership; neighborhoods refer to families (not
per-member rosters); the signed roster table is dropped server-side (schema
steps 5-7). The app must read the family's neighborhoods from the box-side
family record — no per-phone private neighborhood list. Backlog item:
hood-apps-no-box-discovery.

## Build status — READ FIRST
This branch was NEVER built in Xcode and NO tests were run (Linux Swift
type-check only). It was never pushed to GitHub, so no branch CI exists. The
Xcode build + full suite is a GATE before any merge (backlog item
ios-family-neighborhoods-xcode-build). Your packet is a STATIC review: state
plainly in the first lines that nothing was compiled or test-run by you, and
that the merge verdict is conditional on the Xcode gate. Do NOT run any
simulator suite.

## Packet requirements — in this order
1. FIRST LINES — SHORTCUT CHECK (blocker section). Check the change against
   the project paradigm: how state is owned, what a record means, what else
   a touched function carries. Flag shortcut-shaped code: special cases
   fitted to one setup, cross-scope state borrowed because it is nearby, a
   second writer or second format for a record, silent fallbacks masking a
   broken path, duplicated rules where one owner belongs, layering
   violations. Any shortcut found is a BLOCKER named in the packet's first
   lines. NO SHORTCUTS is a standing rule (William, Dec 16, 2026).
2. FIRST LINES — NAME-SIGNING FINDING (mandatory, not a footnote). The new
   invite acceptance signs the neighborhood NAME plus the family box key.
   William's Dec 22, 2026 ruling for Group 2 was KEYS ONLY — approvals sign
   keys only; the name is an unsigned label. State plainly: does the
   acceptance this app builds depart from that ruling? If it departs, is it
   justified by the new model (neighborhoods refer to families; roster table
   gone), or is it a regression to the name-signing the ruling removed? Give
   the exact digest construction the app computes (fields, order, domain
   string) and compare it against the keys-only construction on iOS main.
3. Diff summary vs the intent above; flag anything out of scope. Confirm the
   per-phone local neighborhood list is actually gone / no longer the source
   of what the app shows.
4. Field-by-field contract check of EVERY changed write path against the
   box's actual parser code on the SERVER branch (~/tw-family-neighborhoods
   at ae45729, rust/src/api.rs): exact JSON field names, digest specs,
   signature requirements for everything this app sends that the branch
   changed.
5. Test-source audit (since nothing can run here): list the tests the branch
   adds/changes, what each asserts, and any test the branch weakened,
   skipped, or deleted. Flag digest/known-answer vectors: do the expected
   values match the server branch's construction independently?
6. Risks and never-live-proven paths, each labeled UNPROVEN. Nothing on this
   branch is compiled, installed, or live-proven.
7. Verdict line: MERGE / MERGE-WITH-NOTES / DO-NOT-MERGE (conditional on the
   Xcode gate), with blockers listed. The trio lands as a unit; say what
   this packet means for the unit.

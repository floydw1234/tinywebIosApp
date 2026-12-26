# REVIEW REQUEST — ROUND 2 (re-review): wt-family-neighborhoods-ios @ 12a562ad

You are a FRESH reviewer. You did not write this code. Do NOT edit code, do NOT merge, do NOT commit. Your only output is REVIEW-PACKET-2.md in this worktree root (~/ios-family-neighborhoods/REVIEW-PACKET-2.md). This is a STATIC review + test-source audit: this branch has never been compiled here (Xcode/CI is the compile gate, tracked separately) — say so plainly in the packet and make your verdict conditional on that gate.

## What this is
Round 2 of the review of Claude's family-neighborhoods change (neighborhoods refer to families; the family's own box record lists its neighborhoods; no per-phone lists). Round 1 (branch tip c634ce7f) was DO-NOT-MERGE. Claude's fix commit brings the tip to 12a562ad (base: iOS main 90de8bbd). Diff range: 90de8bbd..12a562ad.

## William's ruling (Dec 23, 2026) — the standard for the accept construction
A neighborhood gets a random 32-byte ID when founded. Every approval signs that ID plus the family's box key. NO approval signs a neighborhood's name. The name is only a label. Verify this app's accept/approval construction matches THIS ruling exactly.

## Round-1 blockers — give a blocker-by-blocker verdict (FIXED / NOT FIXED / PARTIAL, with file:line evidence)
- S1: the per-phone neighborhood list survived as a second writer (three local writers vs one box writer), with a silent 404 fail-open in loadNeighborhoods — a missing box answer quietly behaved as "no neighborhoods".
- S2: handleNotice mixed-failure clearing could erase an unanswered family's only notice.
Also re-check the round-1 name-signing departure under the new ruling: this app must sign the neighborhood ID + family box key, never the name; and no code path may compare an ID/name against "" or silently default on failure.

## Required packet contents
1. FIRST LINES: SHORTCUT CHECK blocker section (project rule, William Dec 16, 2026): check the change against the paradigm — state ownership, what a record means, what else a touched function carries. Flag shortcut-shaped code: special cases, cross-scope borrowed state, second writer/format for a record, silent failure/fail-open defaults, duplicated rules, layering violations. Any shortcut found is a BLOCKER named in the first lines.
2. Blocker-by-blocker verdicts on S1/S2 with evidence.
3. Test-source audit: read the branch's test sources for the neighborhood/accept paths; state what the tests WOULD prove if run, which round-1 failure modes they now cover, and any coverage gap. Exact counts of test methods in the touched areas. Do NOT claim tests passed — nothing was compiled.
4. Digest verification: trace this app's accept/approval construction — confirm it signs the 32-byte neighborhood ID + family box key and NEVER the name; confirm no "" comparisons or silent defaults in the flow.
5. Contract check: every write path this branch changes, checked field-by-field against the SERVER branch's parser at 6af9059 in ~/tw-family-neighborhoods on this machine (exact JSON field names, digest specs, signature requirements).
6. Confirm the per-phone neighborhood list is GONE as a writer (reads come from the family's box record only) and that loadNeighborhoods now fails honestly (surfaces an error) instead of failing open on 404.
7. Risks + never-live-proven paths, labeled UNPROVEN. The Xcode build gate is still owed — verdict conditional on it.
8. Final verdict line: MERGE / MERGE-WITH-NOTES / DO-NOT-MERGE (conditional on the Xcode gate), one-sentence reason.

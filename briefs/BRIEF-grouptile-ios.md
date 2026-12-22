# BRIEF — group-chat-as-tile-both-scopes, iOS slice (Wave 9 member 2)

Backlog item: group-chat-as-tile-both-scopes (p2). Repo: tinywebIosApp, branch wt-grouptile, base main 0e7700d2.

## Decision of record (William, Dec 22, 2026)
Everywhere — in families and in neighborhoods — the group chat should NOT automatically show up on the home screen. It should be a tile like the photo wall, and tapping it expands into the normal chat window. Scope for this slice: family home group chat AND neighborhood (clan/street) group chat, iOS only (Android mirrors in a sibling branch; the server does not change).

## Task
1. Find how the group chat currently renders on the family home and on the neighborhood home (the auto-shown bulletin/chat surface) and how the photo wall tile works — the tile is the model to mirror.
2. Replace the auto-shown group chat with a tile on both home surfaces. Tapping the tile opens the SAME chat surface the window opens today — one presentation owner for chat; the tile is an entry point, not a second chat implementation, not a copy of the chat view.
3. Preserve everything else: unread/badge behavior if the current surface carries it (say in the report if it does and how the tile carries it), monitoring/visibility rules, and all send/read paths unchanged.
4. Tests: add/adjust tests for tile presence on both scopes and that the auto-shown chat is gone; run what you can on Linux (static probes) — the Mac suite is owed and your report must say the code was NOT compiled. Do not run any simulator work.

## ROUTES (from the box parser, ~/TinywebRust/rust/src/api/paths.rs)
This is a presentation-only change: no new or changed write paths. The chat read/send routes the existing chat surface already uses stay exactly as they are — do not change any request shape, field, or digest. If you find the tile needs a server change, STOP and report it instead of making one.

## NO SHORTCUTS (William, Dec 16, 2026)
No shortcuts or weak shims — no special cases fitted to one setup, no cross-scope state borrowed because it is nearby, no second writer or second format for a record, no silent fallback masking a broken path, no copy-pasted rule where one owner belongs; if the only way to make it work is a shortcut, the model is wrong — fix the model (ownership, hierarchy, the shared gate) and say so in the report. State how the change fits the existing hierarchy and who owns the state it touches. One chat surface owner is the core of this brief: a duplicated chat view for the tile is a shortcut and a blocker at review.

## Report
Write ~/worker-logs/grouptile-ios-report.md and /tmp/grouptile-ios.done when verified complete: where the chat auto-showed before (files), the tile owner, diff summary, test/probe counts, Mac suite owed, nothing merged or installed.

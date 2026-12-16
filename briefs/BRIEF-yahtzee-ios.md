# BRIEF: Yahtzee on iPhone (mirror the bench implementation)

Ordered by William Dec 10, 2026. Yahtzee is finished and proven on
the bench (test UI); this brings it to the iPhone app. Android
mirrors afterward (separate backlog item) — iPhone is the reference.

## The spec (read first, all of it)
- Bench wire format + game logic: on spark,
  ~/TinyWebC-wt-webui/webui/src/utils/games.ts (the Yahtzee parts)
  and ~/TinyWebC-wt-webui/webui/src/utils/yahtzee.test.ts +
  games.test.ts. The bench implementation is the spec: same game
  id, same move/score record shapes, same fold rules. The box only
  relays (content types 174 game record / 175 game chat) — no
  server changes.
- If you cannot read the spark files from the Mac, work from the
  copies placed in this worktree (games.ts, yahtzee.test.ts,
  games.test.ts in the worktree root) — they are byte-identical.

## Existing iPhone plumbing (build on it, do not reinvent)
- TinyWeb/Wire/Games.swift, TinyWeb/Protocol/GameFold.swift,
  TinyWeb/Protocol/GameEnvelopes.swift — the game record layer.
- TinyWeb/UI/GameViews.swift — GameRoomView with the table and the
  start-a-game flow (prompt game today); TinyWeb/UI/
  PromptGameBoardView.swift is the board-view pattern to follow.

## What to build (branch feat/ios-yahtzee from main 76bb594)
1. Yahtzee game logic in Swift mirroring the bench: dice state,
   holds, three rolls, the 13 scoring categories, upper bonus,
   turn rotation, game end — folded from type-174 records exactly
   as the bench folds them, so a game started on the bench and one
   started on the phone agree move for move.
2. A Yahtzee board view in the game room, offered next to the
   prompt game in the start flow, following the House design and
   the PromptGameBoardView pattern. Scorecard for every player,
   dice with hold toggles, roll button state by turn.
3. Tests: port the bench's yahtzee.test.ts cases to Swift tests
   (same scenarios, same expected scores/folds) plus fold-parity
   tests against the wire shapes. Full suite must pass with zero
   failures (TinyWebLiveProof may skip itself as designed; if it
   runs and fails on an unapproved test enrollment, that is the
   known environmental failure — say so in the report, do not
   treat it as your breakage and do not claim it passed).
4. Run ALL builds and tests in the FOREGROUND and wait for them
   (run-worker.sh enforces this; a backgrounded build voids the
   job).

## Deliverable
Commit on the branch; do NOT merge. Write REPORT-yahtzee-ios.md in
the repo root: what you built, which bench files you mirrored,
suite counts, and what live proof remains (a two-player game
between the phone and the bench — name it as owed).

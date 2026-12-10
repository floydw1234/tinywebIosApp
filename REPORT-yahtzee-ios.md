# REPORT: Yahtzee on iPhone (mirror the bench implementation)

Done Dec 10, 2026, on branch `feat/ios-yahtzee`. Not merged.
Not installed on the physical iPhone.

## What was built

- `TinyWeb/Protocol/Yahtzee.swift` (new): the Yahtzee engine
  in Swift, mirroring the bench. Dice state, holds, three
  rolls per turn, the 13 categories (ids 0–12, upper ids
  0–5 score face id+1), upper bonus (35 at 63 or more,
  only when the upper section is full), the joker rule
  (a second Yahtzee with the Yahtzee box at 50 must score
  the matching upper box, else an open lower box at full
  joker value, else scratch 0 in an upper box), +100 bonus
  chips, turn rotation by scores completed, game end, and
  the winner seats (all tied seats on a finish). Wire
  format version 1, byte-identical to the bench: roll is
  `[0x01, 1, holdMask, d1…d5]` (8 bytes), score is
  `[0x01, 2, categoryId]` (3 bytes), game_kind `yahtzee`,
  carried as type-174 game records. The engine never
  generates dice — dice arrive in the records and every
  score is recomputed from the turn's final dice, so a
  game started on the bench and one started on the phone
  agree move for move. Rejected actions keep the bench's
  reason strings (`already used 3 rolls`, `held dice
  differ`, `hold mask 0`, `out of turn`, `score before
  any roll`, `used category`, `joker MUST-score-upper`,
  `after the game is finished`, `actor is not a player`,
  `malformed Yahtzee payload`).
- `TinyWeb/Protocol/GameFold.swift`: `FoldedGame` gains a
  `yahtzee: YahtzeeState?`; `GameFold.fold` folds Yahtzee
  chains alongside the other games, sets `seatToMove`
  from the Yahtzee turn, and derives `decidedWinnerHex`
  (unique winner) or `decidedDraw` (tie) when the cards
  fill, so the existing winner-posts-the-finish rule in
  `AppModel.maybePostGameFinish` closes a Yahtzee game
  like every other game.
- `TinyWeb/UI/YahtzeeBoardView.swift` (new): the board,
  following `PromptGameBoardView` and the House design
  (glass cards). Every player's full scorecard with
  subtotals, upper bonus and bonus chips; the current
  turn's dice with tap-to-hold toggles; roll and score
  actions gated by turn, rolls left, used categories and
  the joker rule, with the would-be score previewed per
  category. Dice for a roll are generated on the phone
  and posted in the record (held dice repeat, as the
  fold requires).
- `TinyWeb/UI/GameViews.swift`: a Yahtzee tile on the
  game shelf next to Pictionary, a 2–6 player picker
  (at least one other player, up to five, in pick
  order), `yahtzee` in `gameKindTitle` and the game
  symbol map, and `GameMatchView` dispatching to
  `YahtzeeBoardView`.
- `TinyWeb/UI/AppModel.swift`: `setOutYahtzee`
  (type-174 setout, game_kind `yahtzee`), `rollYahtzee`
  and `scoreYahtzee` on the existing `postGameRecord`
  plumbing. No server changes; the box only relays.

## Bench files mirrored

- `games.ts` (worktree copy, byte-identical to
  `~/TinyWebC-wt-webui/webui/src/utils/games.ts`): the
  Yahtzee section — wire encoding v1, category scoring,
  joker/bonus rules, totals, and the `foldYahtzee` chain
  validation.
- `yahtzee.test.ts`: all 19 bench cases ported (wire
  encoding, category scoring, upper bonus, joker/bonus,
  chain validation, the full scripted 2-player game).
  One idiom change: the bench encoder throws on invalid
  dice, the Swift encoder returns nil there; the scenario
  and expected result are the same.
- `games.test.ts`: the shared game-record layer it pins
  (types 174/175, digests) was already mirrored by the
  existing `Wire/Games.swift` + `Protocol/GameEnvelopes
  .swift`; no changes were needed there.

## Tests

- `TinyWebTests/YahtzeeTests.swift` (new): 25 tests —
  the 19 ported bench cases, non-player/malformed-payload
  chain cases, and fold-parity tests through `GameFold`
  (decided winner/draw from the same scripted chain,
  bench `nextSeq` 53, seq sorting, finish/resign records,
  three-player turn rotation, upper bonus in the folded
  grand total). All 25 pass.
- Full suite, run in the foreground with
  `xcodebuild test -project TinyWeb.xcodeproj -scheme
  TinyWeb -destination 'platform=iOS Simulator,id=
  96715DCC-0BA0-4072-B1B4-77CDD35D2252'`:
  743 tests executed, 0 failures, `** TEST SUCCEEDED **`.
  The `TinyWebLiveProof` suite passed and did not fail
  on an unapproved test enrollment.
- No build, test, or simulator step was backgrounded.

## Live proof still owed

A two-player Yahtzee game between the phone and the
bench (one game set out on the bench and played from
the phone, and the reverse), confirming the fold agrees
move for move across the two clients on a live box.
That proof is owed; it was not done here (no install on
the physical iPhone, per instructions).

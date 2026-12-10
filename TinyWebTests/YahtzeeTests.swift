import Foundation
import XCTest
@testable import TinyWeb

/// Yahtzee: port of the bench webui/src/utils/yahtzee.test.ts
/// cases (same scenarios, same expected results), folded
/// through GameFold from type-174 records exactly as the
/// bench folds them. The bench encoder throws on invalid
/// dice; the Swift encoder returns nil there.
final class YahtzeeTests: XCTestCase {

    private typealias C = Yahtzee.Category

    private let alice = Data(repeating: 0x11, count: 32).twHex
    private let bob = Data(repeating: 0x33, count: 32).twHex
    private let gameIdHex = Data(repeating: 0xaa, count: 16).twHex

    private func rec(
        seq: UInt64, kind: String, actor: String,
        payload: Data = Data(), players: [String]? = nil
    ) -> NodeGameRecord {
        NodeGameRecord(
            game_id: gameIdHex, seq: seq, kind: kind,
            game_kind: kind == "setout" ? "yahtzee" : "",
            actor_member_pubkey: actor,
            actor_device_pubkey: Data(repeating: 0x22, count: 32).twHex,
            players: players ?? (kind == "setout" ? [alice, bob] : []),
            payload: payload.twHex, created_at: 1_700_000_000 + seq)
    }

    private func roll(
        _ seq: UInt64, _ actor: String, _ dice: [Int], _ holdMask: Int = 0
    ) -> NodeGameRecord {
        rec(seq: seq, kind: "move", actor: actor,
            payload: Yahtzee.encodeRoll(dice: dice, holdMask: holdMask)!)
    }

    private func score(
        _ seq: UInt64, _ actor: String, _ category: Int
    ) -> NodeGameRecord {
        rec(seq: seq, kind: "move", actor: actor,
            payload: Yahtzee.encodeScore(category: category)!)
    }

    private func setout(players: [String]? = nil) -> NodeGameRecord {
        rec(seq: 0, kind: "setout", actor: alice, players: players)
    }

    private func fold(_ records: [NodeGameRecord]) -> YahtzeeState {
        guard let y = GameFold.fold(
            gameIdHex: gameIdHex, records: records)?.yahtzee else {
            XCTFail("yahtzee game did not fold")
            return YahtzeeState(playerCount: 0)
        }
        return y
    }

    private func cardWith(_ entries: [Int: Int]) -> [Int?] {
        var card = Yahtzee.emptyScorecard()
        for (k, v) in entries { card[k] = v }
        return card
    }

    // MARK: - Wire encoding v1 (bench: Yahtzee wire encoding v1)

    func testWireEncoding() {
        XCTAssertEqual(
            Yahtzee.encodeRoll(dice: [1, 2, 3, 4, 5], holdMask: 0b00101),
            Data([1, 1, 0b00101, 1, 2, 3, 4, 5]))
        XCTAssertEqual(Yahtzee.encodeRoll(dice: [1, 2, 3, 4, 5])?.count, 8)
        XCTAssertEqual(Yahtzee.encodeScore(category: 12), Data([1, 2, 12]))
        XCTAssertEqual(Yahtzee.encodeScore(category: 12)?.count, 3)
        XCTAssertEqual(
            Yahtzee.decodeMove(Yahtzee.encodeRoll(dice: [6, 6, 6, 6, 6], holdMask: 31)!),
            .roll(dice: [6, 6, 6, 6, 6], holdMask: 31))
        XCTAssertEqual(
            Yahtzee.decodeMove(Yahtzee.encodeScore(category: 0)!),
            .score(category: 0))
        XCTAssertNil(Yahtzee.decodeMove(Data([2, 1, 0, 1, 1, 1, 1, 1])))
        XCTAssertNil(Yahtzee.decodeMove(Data([1, 1, 0, 1, 1, 1, 1, 7])))
        XCTAssertNil(Yahtzee.decodeMove(Data([1, 2, 13])))
        // Bench: encodeYahtzeeRoll([0,1,1,1,1]) throws.
        XCTAssertNil(Yahtzee.encodeRoll(dice: [0, 1, 1, 1, 1]))
        XCTAssertNil(Yahtzee.encodeScore(category: 13))
    }

    // MARK: - Category scoring (bench: Yahtzee category scoring)

    func testUpperSectionSumsMatchingFaces() {
        XCTAssertEqual(Yahtzee.scoreCategory(dice: [1, 1, 3, 4, 6], category: C.ones), 2)
        XCTAssertEqual(Yahtzee.scoreCategory(dice: [2, 2, 2, 4, 6], category: C.twos), 6)
        XCTAssertEqual(Yahtzee.scoreCategory(dice: [3, 3, 3, 3, 6], category: C.threes), 12)
        XCTAssertEqual(Yahtzee.scoreCategory(dice: [4, 4, 1, 2, 6], category: C.fours), 8)
        XCTAssertEqual(Yahtzee.scoreCategory(dice: [5, 5, 5, 5, 5], category: C.fives), 25)
        XCTAssertEqual(Yahtzee.scoreCategory(dice: [6, 6, 1, 2, 3], category: C.sixes), 12)
        XCTAssertEqual(Yahtzee.scoreCategory(dice: [2, 3, 4, 5, 6], category: C.ones), 0)
        XCTAssertEqual(Yahtzee.scoreCategory(dice: [1, 1, 1, 1, 1], category: C.sixes), 0)
    }

    func testThreeAndFourOfAKind() {
        XCTAssertEqual(Yahtzee.scoreCategory(dice: [3, 3, 3, 1, 5], category: C.threeOfAKind), 15)
        XCTAssertEqual(Yahtzee.scoreCategory(dice: [3, 3, 1, 1, 5], category: C.threeOfAKind), 0)
        XCTAssertEqual(Yahtzee.scoreCategory(dice: [4, 4, 4, 4, 5], category: C.fourOfAKind), 21)
        XCTAssertEqual(Yahtzee.scoreCategory(dice: [4, 4, 4, 1, 5], category: C.fourOfAKind), 0)
        // Four of a kind also satisfies three of a kind.
        XCTAssertEqual(Yahtzee.scoreCategory(dice: [4, 4, 4, 4, 5], category: C.threeOfAKind), 21)
    }

    func testFullHouseStraightsYahtzeeChance() {
        XCTAssertEqual(Yahtzee.scoreCategory(dice: [2, 2, 3, 3, 3], category: C.fullHouse), 25)
        XCTAssertEqual(Yahtzee.scoreCategory(dice: [2, 2, 2, 3, 4], category: C.fullHouse), 0)
        // No joker: 5-kind is not a full house.
        XCTAssertEqual(Yahtzee.scoreCategory(dice: [5, 5, 5, 5, 5], category: C.fullHouse), 0)
        XCTAssertEqual(Yahtzee.scoreCategory(dice: [1, 2, 3, 4, 6], category: C.smallStraight), 30)
        XCTAssertEqual(Yahtzee.scoreCategory(dice: [1, 2, 3, 4, 6], category: C.largeStraight), 0)
        XCTAssertEqual(Yahtzee.scoreCategory(dice: [2, 3, 4, 5, 5], category: C.smallStraight), 30)
        XCTAssertEqual(Yahtzee.scoreCategory(dice: [1, 2, 3, 5, 6], category: C.smallStraight), 0)
        XCTAssertEqual(Yahtzee.scoreCategory(dice: [3, 4, 5, 6, 6], category: C.smallStraight), 30)
        XCTAssertEqual(Yahtzee.scoreCategory(dice: [1, 2, 3, 4, 5], category: C.largeStraight), 40)
        XCTAssertEqual(Yahtzee.scoreCategory(dice: [2, 3, 4, 5, 6], category: C.largeStraight), 40)
        XCTAssertEqual(Yahtzee.scoreCategory(dice: [1, 2, 3, 4, 5], category: C.smallStraight), 30)
        XCTAssertEqual(Yahtzee.scoreCategory(dice: [6, 6, 6, 6, 6], category: C.yahtzee), 50)
        XCTAssertEqual(Yahtzee.scoreCategory(dice: [6, 6, 6, 6, 5], category: C.yahtzee), 0)
        XCTAssertEqual(Yahtzee.scoreCategory(dice: [1, 2, 3, 4, 5], category: C.chance), 15)
        XCTAssertEqual(Yahtzee.scoreCategory(dice: [6, 6, 6, 6, 6], category: C.chance), 30)
    }

    func testUpperBonusAtExactly63() {
        let at63 = cardWith([0: 3, 1: 6, 2: 9, 3: 12, 4: 15, 5: 18])
        XCTAssertEqual(Yahtzee.upperBonus(card: at63), 35)
        let at62 = cardWith([0: 2, 1: 6, 2: 9, 3: 12, 4: 15, 5: 18])
        XCTAssertEqual(Yahtzee.upperBonus(card: at62), 0)
        let partial = cardWith([0: 3, 1: 6, 2: 9, 3: 12, 4: 15])
        XCTAssertEqual(Yahtzee.upperBonus(card: partial), 0)
        XCTAssertEqual(Yahtzee.totals(card: at63, bonusChips: 0).grand, 63 + 35)
    }

    // MARK: - Joker / bonus (bench: Yahtzee joker / bonus rules)

    func testSecondYahtzeeForcedIntoMatchingUpper() {
        let card = cardWith([C.yahtzee: 50])
        XCTAssertEqual(
            Yahtzee.jokerAllowedCategories(dice: [4, 4, 4, 4, 4], card: card),
            [C.fours])
        XCTAssertTrue(Yahtzee.violatesJokerRule(
            dice: [4, 4, 4, 4, 4], category: C.fullHouse, card: card))
        XCTAssertFalse(Yahtzee.violatesJokerRule(
            dice: [4, 4, 4, 4, 4], category: C.fours, card: card))
        XCTAssertEqual(Yahtzee.scoreCategory(
            dice: [4, 4, 4, 4, 4], category: C.fours, card: card), 20)
    }

    func testJokerFullHouseAndStraightsWhenUpperClosed() {
        let card = cardWith([C.yahtzee: 50, C.fours: 20])
        XCTAssertEqual(Yahtzee.scoreCategory(
            dice: [4, 4, 4, 4, 4], category: C.fullHouse, card: card), 25)
        XCTAssertEqual(Yahtzee.scoreCategory(
            dice: [4, 4, 4, 4, 4], category: C.smallStraight, card: card), 30)
        XCTAssertEqual(Yahtzee.scoreCategory(
            dice: [4, 4, 4, 4, 4], category: C.largeStraight, card: card), 40)
        XCTAssertEqual(Yahtzee.scoreCategory(
            dice: [4, 4, 4, 4, 4], category: C.threeOfAKind, card: card), 20)
        XCTAssertEqual(Yahtzee.scoreCategory(
            dice: [4, 4, 4, 4, 4], category: C.chance, card: card), 20)
        XCTAssertTrue(Yahtzee.violatesJokerRule(
            dice: [4, 4, 4, 4, 4], category: C.ones, card: card))
    }

    func testJokerScratchZeroInUpper() {
        let card = cardWith([
            C.yahtzee: 50, C.fours: 20, C.threeOfAKind: 20,
            C.fourOfAKind: 20, C.fullHouse: 25, C.smallStraight: 30,
            C.largeStraight: 40, C.chance: 20, C.ones: 0,
        ])
        XCTAssertEqual(
            Yahtzee.jokerAllowedCategories(dice: [4, 4, 4, 4, 4], card: card),
            [C.twos, C.threes, C.fives, C.sixes])
        XCTAssertEqual(Yahtzee.scoreCategory(
            dice: [4, 4, 4, 4, 4], category: C.twos, card: card), 0)
    }

    func testZeroedYahtzeeGivesNoJokerAndNoChip() {
        let card = cardWith([C.yahtzee: 0])
        XCTAssertNil(Yahtzee.jokerAllowedCategories(
            dice: [4, 4, 4, 4, 4], card: card))
        XCTAssertFalse(Yahtzee.violatesJokerRule(
            dice: [4, 4, 4, 4, 4], category: C.fullHouse, card: card))
        XCTAssertEqual(Yahtzee.scoreCategory(
            dice: [4, 4, 4, 4, 4], category: C.fullHouse, card: card), 0)
        XCTAssertEqual(Yahtzee.scoreCategory(
            dice: [4, 4, 4, 4, 4], category: C.fours, card: card), 20)
        XCTAssertFalse(Yahtzee.earnsBonusChip(
            dice: [4, 4, 4, 4, 4], card: card))
    }

    func testBonusChipsCount100Each() {
        let card = cardWith([C.yahtzee: 50, C.sixes: 30])
        let totals = Yahtzee.totals(card: card, bonusChips: 2)
        XCTAssertEqual(totals.bonusPoints, 200)
        XCTAssertEqual(totals.grand, 30 + 50 + 200)
    }

    // MARK: - Chain validation (bench: fold rejects illegal actions)

    func testRejectsRollAfterThreeRolls() {
        let s = fold([
            setout(),
            roll(1, alice, [1, 2, 3, 4, 5]),
            roll(2, alice, [1, 2, 3, 4, 6], 0b01111),
            roll(3, alice, [1, 2, 3, 4, 5], 0b01111),
            roll(4, alice, [1, 2, 3, 4, 5], 0b01111),
        ])
        XCTAssertEqual(s.rollsUsed, 3)
        XCTAssertTrue(s.invalidReasons.joined(separator: " ")
            .contains("already used 3 rolls"))
        XCTAssertEqual(s.currentDice, [1, 2, 3, 4, 5])
    }

    func testRejectsRerollWhoseHeldDiceDiffer() {
        let s = fold([
            setout(),
            roll(1, alice, [1, 2, 3, 4, 5]),
            roll(2, alice, [6, 2, 3, 4, 5], 0b00001),
        ])
        XCTAssertEqual(s.rollsUsed, 1)
        XCTAssertTrue(s.invalidReasons.joined(separator: " ")
            .contains("held dice differ"))
        let ok = fold([
            setout(),
            roll(1, alice, [1, 2, 3, 4, 5]),
            roll(2, alice, [1, 6, 6, 6, 6], 0b00001),
        ])
        XCTAssertEqual(ok.rollsUsed, 2)
        XCTAssertEqual(ok.invalidReasons, [])
    }

    func testRejectsFirstRollHoldMaskAndWrongSeat() {
        let s = fold([setout(), roll(1, alice, [1, 1, 1, 1, 1], 1)])
        XCTAssertEqual(s.rollsUsed, 0)
        XCTAssertTrue(s.invalidReasons.joined(separator: " ")
            .contains("hold mask 0"))
        let outOfTurn = fold([setout(), roll(1, bob, [1, 1, 1, 1, 1])])
        XCTAssertEqual(outOfTurn.rollsUsed, 0)
        XCTAssertTrue(outOfTurn.invalidReasons.joined(separator: " ")
            .contains("out of turn"))
    }

    func testRejectsScoreBeforeRollAndUsedCategory() {
        let early = fold([setout(), score(1, alice, C.chance)])
        XCTAssertEqual(early.scoresCompleted, 0)
        XCTAssertTrue(early.invalidReasons.joined(separator: " ")
            .contains("score before any roll"))
        let used = fold([
            setout(),
            roll(1, alice, [1, 2, 3, 4, 5]), score(2, alice, C.chance),
            roll(3, bob, [1, 2, 3, 4, 5]), score(4, bob, C.chance),
            roll(5, alice, [6, 6, 6, 6, 6]), score(6, alice, C.chance),
        ])
        XCTAssertEqual(used.scoresCompleted, 2)
        XCTAssertTrue(used.invalidReasons.joined(separator: " ")
            .contains("used category"))
    }

    func testRejectsScoreViolatingJokerMustScoreUpper() {
        let s = fold([
            setout(),
            roll(1, alice, [4, 4, 4, 4, 4]), score(2, alice, C.yahtzee),
            roll(3, bob, [1, 2, 3, 4, 5]), score(4, bob, C.chance),
            roll(5, alice, [4, 4, 4, 4, 4]), score(6, alice, C.fullHouse),
        ])
        XCTAssertEqual(s.scoresCompleted, 2)
        XCTAssertTrue(s.invalidReasons.joined(separator: " ")
            .contains("joker MUST-score-upper"))
        XCTAssertNil(s.scorecards[0][C.fullHouse])
        let ok = fold([
            setout(),
            roll(1, alice, [4, 4, 4, 4, 4]), score(2, alice, C.yahtzee),
            roll(3, bob, [1, 2, 3, 4, 5]), score(4, bob, C.chance),
            roll(5, alice, [4, 4, 4, 4, 4]), score(6, alice, C.fours),
        ])
        XCTAssertEqual(ok.scorecards[0][C.fours], 20)
        XCTAssertEqual(ok.bonusChips[0], 1)
        XCTAssertEqual(ok.totals[0].grand, 50 + 20 + 100)
    }

    func testRejectsActionAfterGameFinished() {
        var records: [NodeGameRecord] = [setout()]
        var seq: UInt64 = 1
        for cat in 0..<13 {
            records.append(roll(seq, alice, [1, 1, 1, 1, 1])); seq += 1
            records.append(score(seq, alice, cat)); seq += 1
            records.append(roll(seq, bob, [6, 6, 6, 6, 6])); seq += 1
            records.append(score(seq, bob, cat)); seq += 1
        }
        let done = fold(records)
        XCTAssertEqual(done.status, .finished)
        let extra = fold(records + [roll(seq, alice, [1, 1, 1, 1, 1])])
        XCTAssertTrue(extra.invalidReasons.joined(separator: " ")
            .contains("after the game is finished"))
        XCTAssertEqual(extra.scoresCompleted, 26)
    }

    func testRejectsNonPlayerAndMalformedPayload() {
        let carol = Data(repeating: 0x55, count: 32).twHex
        let s = fold([setout(), roll(1, carol, [1, 1, 1, 1, 1])])
        XCTAssertTrue(s.invalidReasons.joined(separator: " ")
            .contains("actor is not a player"))
        let bad = fold([
            setout(),
            rec(seq: 1, kind: "move", actor: alice, payload: Data([9, 9])),
        ])
        XCTAssertTrue(bad.invalidReasons.joined(separator: " ")
            .contains("malformed Yahtzee payload"))
    }

    // MARK: - Full scripted game (bench: Yahtzee full scripted 2-player game)

    private func scriptedGame(
        aliceDice: [Int], bobDice: [Int]
    ) -> [NodeGameRecord] {
        var records: [NodeGameRecord] = [setout()]
        var seq: UInt64 = 1
        for cat in 0..<13 {
            records.append(roll(seq, alice, aliceDice)); seq += 1
            records.append(score(seq, alice, cat)); seq += 1
            records.append(roll(seq, bob, bobDice)); seq += 1
            records.append(score(seq, bob, cat)); seq += 1
        }
        return records
    }

    func testFullScriptedGameTotals() {
        let records = scriptedGame(
            aliceDice: [1, 1, 1, 1, 1], bobDice: [6, 6, 6, 6, 6])
        let s = fold(records)
        XCTAssertEqual(s.status, .finished)
        XCTAssertEqual(s.scoresCompleted, 26)
        XCTAssertNil(s.currentSeat)
        // Alice (all 1s): upper 5, lower 65, 1 bonus chip.
        XCTAssertEqual(s.totals[0].upper, 5)
        XCTAssertEqual(s.totals[0].upperBonus, 0)
        XCTAssertEqual(s.totals[0].lower, 65)
        XCTAssertEqual(s.totals[0].bonusChips, 1)
        XCTAssertEqual(s.totals[0].grand, 170)
        // Bob (all 6s): upper 30, lower 140, 1 bonus chip.
        XCTAssertEqual(s.totals[1].upper, 30)
        XCTAssertEqual(s.totals[1].upperBonus, 0)
        XCTAssertEqual(s.totals[1].lower, 140)
        XCTAssertEqual(s.totals[1].bonusChips, 1)
        XCTAssertEqual(s.totals[1].grand, 270)
        XCTAssertEqual(s.bonusChips, [1, 1])
        XCTAssertEqual(s.winnerSeats, [1])
        XCTAssertEqual(s.invalidReasons, [])
        // Bench nextSeq is 53 for this 53-record chain.
        let g = GameFold.fold(gameIdHex: gameIdHex, records: records)
        XCTAssertEqual(g?.lastSeq, 52)
        XCTAssertEqual((g?.lastSeq ?? 0) + 1, 53)
    }

    func testFullScriptedGameTieReportsAllTiedSeats() {
        let s = fold(scriptedGame(
            aliceDice: [1, 1, 1, 1, 1], bobDice: [1, 1, 1, 1, 1]))
        XCTAssertEqual(s.winnerSeats, [0, 1])
    }

    func testMidGameTurnRollsAndDiceFromChain() {
        let s = fold([
            setout(),
            roll(1, alice, [1, 2, 3, 4, 5]),
            roll(2, alice, [1, 2, 3, 4, 6], 0b01111),
        ])
        XCTAssertEqual(s.currentSeat, 0)
        XCTAssertEqual(s.rollsUsed, 2)
        XCTAssertEqual(s.currentDice, [1, 2, 3, 4, 6])
        XCTAssertEqual(s.status, .playing)
    }

    // MARK: - Fold parity through GameFold (wire shapes)

    func testFoldParityDecidedWinnerAndDraw() {
        let records = scriptedGame(
            aliceDice: [1, 1, 1, 1, 1], bobDice: [6, 6, 6, 6, 6])
        let g = GameFold.fold(gameIdHex: gameIdHex, records: records)
        XCTAssertEqual(g?.gameKind, "yahtzee")
        XCTAssertEqual(g?.yahtzee?.winnerSeats, [1])
        XCTAssertEqual(g?.decidedWinnerHex, bob)
        XCTAssertEqual(g?.decidedDraw, false)
        XCTAssertEqual(g?.finished, false)
        XCTAssertEqual(g?.yahtzee?.totals.map { $0.grand }, [170, 270])

        let tied = scriptedGame(
            aliceDice: [1, 1, 1, 1, 1], bobDice: [1, 1, 1, 1, 1])
        let tg = GameFold.fold(gameIdHex: gameIdHex, records: tied)
        XCTAssertNil(tg?.decidedWinnerHex)
        XCTAssertEqual(tg?.decidedDraw, true)
        XCTAssertEqual(tg?.yahtzee?.winnerSeats, [0, 1])
    }

    func testFoldParityRecordsSortBySeq() {
        // The bench fold sorts by seq; so does GameFold.
        let s = fold([
            roll(2, alice, [1, 2, 3, 4, 6], 0b01111),
            setout(),
            roll(1, alice, [1, 2, 3, 4, 5]),
        ])
        XCTAssertEqual(s.rollsUsed, 2)
        XCTAssertEqual(s.currentDice, [1, 2, 3, 4, 6])
        XCTAssertEqual(s.invalidReasons, [])
    }

    func testFoldParityFinishAndResignRecords() {
        let finished = GameFold.fold(gameIdHex: gameIdHex, records: [
            setout(),
            roll(1, alice, [1, 2, 3, 4, 5]), score(2, alice, C.chance),
            rec(seq: 3, kind: "finish", actor: alice,
                payload: (try? TinyWebHex.decode(bob)) ?? Data()),
        ])
        XCTAssertEqual(finished?.finished, true)
        XCTAssertEqual(finished?.yahtzee?.status, .finished)
        XCTAssertEqual(finished?.winnerHex, bob)

        let resigned = GameFold.fold(gameIdHex: gameIdHex, records: [
            setout(),
            roll(1, alice, [1, 2, 3, 4, 5]),
            rec(seq: 2, kind: "resign", actor: alice),
        ])
        XCTAssertEqual(resigned?.yahtzee?.status, .resigned)
        XCTAssertEqual(resigned?.yahtzee?.resignedBy, alice)
    }

    func testTurnRotationAcrossThreePlayers() {
        let carol = Data(repeating: 0x55, count: 32).twHex
        let players = [alice, bob, carol]
        var records: [NodeGameRecord] = [setout(players: players)]
        var seq: UInt64 = 1
        for actor in players {
            records.append(roll(seq, actor, [1, 2, 3, 4, 5])); seq += 1
            records.append(score(seq, actor, C.chance)); seq += 1
        }
        let s = fold(records)
        XCTAssertEqual(s.scoresCompleted, 3)
        XCTAssertEqual(s.currentSeat, 0) // wrapped to seat 0
        XCTAssertEqual(s.totals.map { $0.grand }, [15, 15, 15])
        XCTAssertEqual(s.invalidReasons, [])
    }

    func testUpperBonusFoldedIntoGrandTotal() {
        // Seat 0 fills the upper section at exactly 63 over
        // six turns while seat 1 scratches Chance each turn
        // is impossible (used category), so seat 1 fills
        // distinct low-value categories with the same dice.
        var records: [NodeGameRecord] = [setout()]
        var seq: UInt64 = 1
        let aliceDice: [[Int]] = [
            [1, 1, 1, 2, 3], [2, 2, 2, 1, 3], [3, 3, 3, 1, 2],
            [4, 4, 4, 1, 2], [5, 5, 5, 1, 2], [6, 6, 6, 1, 2],
        ]
        for (turn, dice) in aliceDice.enumerated() {
            records.append(roll(seq, alice, dice)); seq += 1
            records.append(score(seq, alice, turn)); seq += 1
            records.append(roll(seq, bob, [1, 2, 3, 4, 6])); seq += 1
            records.append(score(seq, bob, turn)); seq += 1
        }
        let s = fold(records)
        XCTAssertEqual(s.totals[0].upper, 63)
        XCTAssertEqual(s.totals[0].upperBonus, 35)
        XCTAssertEqual(s.totals[0].grand, 63 + 35)
        XCTAssertEqual(s.invalidReasons, [])
    }
}

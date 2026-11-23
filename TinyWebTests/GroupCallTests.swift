import XCTest
@testable import TinyWeb

/// Group calls (mesh v1): note codec, roster folding (start /
/// join / leave / end + summary), pair call-id derivation, the
/// 6-person cap, and per-pair independence — pure logic only,
/// no live node, no engines.
final class GroupCallTests: XCTestCase {

    private let groupId = twFill(0xAA, 16).twHex
    private let callId = twFill(0xC1, 16).twHex
    private func member(_ byte: UInt8) -> String { twFill(byte, 32).twHex }

    private func rosterWith(_ count: Int, startedAt: UInt64 = 1_700_000_000) -> GroupCallRoster {
        var roster = GroupCallRoster(
            groupCallId: callId, groupId: groupId,
            starterHex: member(0x11), media: .video, startedAt: startedAt)
        for i in 1..<count {
            roster.apply(
                note: GroupCallNote(kind: .join, groupCallId: callId),
                senderHex: member(UInt8(0x11 + i)), timestamp: startedAt + UInt64(i * 60))
        }
        return roster
    }

    // MARK: Note codec

    func testNoteTextRoundTrips() {
        let start = GroupCallNote(kind: .start, groupCallId: callId, media: .voice)
        XCTAssertEqual(GroupCallNote.parse(start.text), start)
        for kind in [GroupCallNote.Kind.join, .leave, .end] {
            let note = GroupCallNote(kind: kind, groupCallId: callId)
            XCTAssertEqual(GroupCallNote.parse(note.text), note)
        }
    }

    func testOrdinaryChatIsNeverANote() {
        XCTAssertNil(GroupCallNote.parse("hello everyone"))
        XCTAssertNil(GroupCallNote.parse("twgc1:start:nothex:video"))
        XCTAssertNil(GroupCallNote.parse("twgc1:start:\(callId)"))
        XCTAssertNil(GroupCallNote.parse("twgc1:join:\(callId):extra"))
        XCTAssertNil(GroupCallNote.parse("we had a group call earlier"))
        XCTAssertNil(GroupCallNote.parse(nil))
    }

    // MARK: Roster / note handling

    func testStartJoinLeaveEndAndSummaryLine() {
        let t0: UInt64 = 1_700_000_000
        var roster = GroupCallRoster(
            groupCallId: callId, groupId: groupId,
            starterHex: member(0x11), media: .video, startedAt: t0)
        XCTAssertEqual(roster.participants, [member(0x11)])
        XCTAssertTrue(roster.isLive)

        XCTAssertTrue(roster.apply(note: GroupCallNote(kind: .join, groupCallId: callId), senderHex: member(0x12), timestamp: t0 + 60))
        XCTAssertTrue(roster.apply(note: GroupCallNote(kind: .join, groupCallId: callId), senderHex: member(0x13), timestamp: t0 + 120))
        XCTAssertEqual(roster.participants.count, 3)
        XCTAssertEqual(roster.peakParticipants, 3)

        // Leaving and rejoining keeps the peak for the summary.
        XCTAssertTrue(roster.apply(note: GroupCallNote(kind: .leave, groupCallId: callId), senderHex: member(0x13), timestamp: t0 + 600))
        XCTAssertEqual(roster.participants.count, 2)
        XCTAssertEqual(roster.peakParticipants, 3)
        XCTAssertTrue(roster.isLive)

        XCTAssertTrue(roster.apply(note: GroupCallNote(kind: .end, groupCallId: callId), senderHex: member(0x11), timestamp: t0 + 24 * 60))
        XCTAssertFalse(roster.isLive)
        XCTAssertEqual(roster.summaryLine(now: t0 + 24 * 60), "Group call · 24 min · 3 people")
    }

    func testLastPersonLeavingEndsTheCall() {
        let t0: UInt64 = 1_700_000_000
        var roster = rosterWith(2, startedAt: t0)
        roster.apply(note: GroupCallNote(kind: .leave, groupCallId: callId), senderHex: member(0x12), timestamp: t0 + 300)
        XCTAssertTrue(roster.isLive)
        roster.apply(note: GroupCallNote(kind: .leave, groupCallId: callId), senderHex: member(0x11), timestamp: t0 + 600)
        XCTAssertFalse(roster.isLive)
        XCTAssertEqual(roster.summaryLine(now: t0 + 600), "Group call · 10 min · 2 people")
    }

    func testOnlyTheStarterCanEndForEveryone() {
        var roster = rosterWith(3)
        XCTAssertFalse(roster.apply(note: GroupCallNote(kind: .end, groupCallId: callId), senderHex: member(0x12), timestamp: 1_700_001_000))
        XCTAssertTrue(roster.isLive)
    }

    func testDuplicateJoinAndStrangerLeaveAreIgnored() {
        var roster = rosterWith(2)
        XCTAssertFalse(roster.apply(note: GroupCallNote(kind: .join, groupCallId: callId), senderHex: member(0x12), timestamp: 1_700_001_000))
        XCTAssertFalse(roster.apply(note: GroupCallNote(kind: .leave, groupCallId: callId), senderHex: member(0x55), timestamp: 1_700_001_000))
        XCTAssertFalse(roster.apply(note: GroupCallNote(kind: .join, groupCallId: twFill(0x99, 16).twHex), senderHex: member(0x55), timestamp: 1_700_001_000))
        XCTAssertEqual(roster.participants.count, 2)
    }

    func testFoldBuildsRostersInStartOrderAndFindsTheLiveOne() {
        let t0: UInt64 = 1_700_000_000
        let secondId = twFill(0xC2, 16).twHex
        let notes: [(note: GroupCallNote, senderHex: String, timestamp: UInt64)] = [
            (GroupCallNote(kind: .start, groupCallId: callId, media: .voice), member(0x11), t0),
            (GroupCallNote(kind: .join, groupCallId: callId), member(0x12), t0 + 60),
            (GroupCallNote(kind: .end, groupCallId: callId), member(0x11), t0 + 3600),
            (GroupCallNote(kind: .start, groupCallId: secondId, media: .video), member(0x13), t0 + 7200),
            (GroupCallNote(kind: .join, groupCallId: secondId), member(0x11), t0 + 7260),
        ]
        let rosters = GroupCallRosters.fold(notes: notes, groupId: groupId)
        XCTAssertEqual(rosters.count, 2)
        XCTAssertFalse(rosters[0].isLive)
        XCTAssertEqual(rosters[0].summaryLine(now: t0 + 3600), "Group call · 60 min · 2 people")
        XCTAssertEqual(GroupCallRosters.liveRoster(in: rosters)?.groupCallId, secondId)
        XCTAssertEqual(GroupCallRoster.liveBannerText, "Group call going on — Join")
    }

    // MARK: Pair call-id derivation

    func testPairCallIdIsSymmetricDistinctAndStable() {
        let a = member(0x21), b = member(0x22), c = member(0x23)
        let ab = GroupCallPairing.pairCallId(groupCallIdHex: callId, memberA: a, memberB: b)
        XCTAssertEqual(ab, GroupCallPairing.pairCallId(groupCallIdHex: callId, memberA: b, memberB: a))
        XCTAssertEqual(ab?.count, 32) // 16 bytes as hex
        XCTAssertNotEqual(ab, GroupCallPairing.pairCallId(groupCallIdHex: callId, memberA: a, memberB: c))
        XCTAssertNotEqual(ab, GroupCallPairing.pairCallId(groupCallIdHex: twFill(0xC9, 16).twHex, memberA: a, memberB: b))
        XCTAssertNotEqual(ab, callId)
    }

    func testPairCallIdRejectsBadInput() {
        let a = member(0x21)
        XCTAssertNil(GroupCallPairing.pairCallId(groupCallIdHex: callId, memberA: a, memberB: a))
        XCTAssertNil(GroupCallPairing.pairCallId(groupCallIdHex: "zz", memberA: a, memberB: member(0x22)))
        XCTAssertNil(GroupCallPairing.pairCallId(groupCallIdHex: callId, memberA: "zz", memberB: member(0x22)))
    }

    func testExactlyOneSideOfAPairOffers() {
        let a = member(0x21), b = member(0x22)
        XCTAssertNotEqual(
            GroupCallPairing.isOfferer(myHex: a, peerHex: b),
            GroupCallPairing.isOfferer(myHex: b, peerHex: a))
    }

    func testPairIndexCoversEveryPairOnce() {
        let roster = rosterWith(4)
        let index = GroupCallPairing.pairIndex(roster: roster)
        XCTAssertEqual(index.count, 6) // 4 people = 6 pairs
        for (pairId, pair) in index {
            XCTAssertEqual(
                GroupCallPairing.pairCallId(groupCallIdHex: callId, memberA: pair.0, memberB: pair.1),
                pairId)
        }
    }

    // MARK: The 6-person cap

    func testSeventhPersonCannotJoin() {
        var roster = rosterWith(GroupCallRoster.maxParticipants)
        XCTAssertEqual(roster.participants.count, 6)
        XCTAssertTrue(roster.isFull)
        let seventh = member(0x77)
        XCTAssertFalse(roster.canJoin(memberHex: seventh))
        XCTAssertFalse(roster.apply(note: GroupCallNote(kind: .join, groupCallId: callId), senderHex: seventh, timestamp: 1_700_010_000))
        XCTAssertEqual(roster.participants.count, 6)
        XCTAssertTrue(GroupCallRoster.fullMessage.contains("6"))
        // Someone leaving reopens a seat.
        roster.apply(note: GroupCallNote(kind: .leave, groupCallId: callId), senderHex: member(0x12), timestamp: 1_700_010_060)
        XCTAssertTrue(roster.canJoin(memberHex: seventh))
    }

    // MARK: Per-pair independence

    func testOnePairDroppingDoesNotEndTheCall() {
        let me = member(0x11)
        var mesh = GroupCallMesh(groupCallId: callId, myHex: me)
        let roster = rosterWith(4)
        let added = mesh.syncRoster(roster)
        XCTAssertEqual(added.count, 3)
        XCTAssertEqual(mesh.pairStates.count, 3)

        // Connect two pairs, fail the third hard.
        mesh.setPairState(pairCallId: added[0].pairCallId, state: .connected)
        mesh.setPairState(pairCallId: added[1].pairCallId, state: .connected)
        mesh.setPairState(pairCallId: added[2].pairCallId, state: .failed)

        XCTAssertTrue(mesh.hasLivePairs)
        XCTAssertFalse(mesh.allPairsDown)
        XCTAssertEqual(Set(mesh.connectedPeerHexes), Set([added[0].peerHex, added[1].peerHex]))
        XCTAssertEqual(mesh.state(forPeer: added[2].peerHex), .failed)
        // The roster itself is untouched by pair state.
        XCTAssertTrue(roster.isLive)
        XCTAssertEqual(roster.participants.count, 4)
    }

    func testPeerLeavingEndsOnlyTheirPair() {
        let me = member(0x11)
        var mesh = GroupCallMesh(groupCallId: callId, myHex: me)
        var roster = rosterWith(3)
        let added = mesh.syncRoster(roster)
        for pair in added { mesh.setPairState(pairCallId: pair.pairCallId, state: .connected) }

        roster.apply(note: GroupCallNote(kind: .leave, groupCallId: callId), senderHex: member(0x12), timestamp: 1_700_005_000)
        _ = mesh.syncRoster(roster)
        XCTAssertEqual(mesh.state(forPeer: member(0x12)), .ended)
        XCTAssertEqual(mesh.state(forPeer: member(0x13)), .connected)
        XCTAssertTrue(mesh.hasLivePairs)
    }

    func testNewcomerAddsOnePairAndKeepsExistingOnes() {
        let me = member(0x11)
        var mesh = GroupCallMesh(groupCallId: callId, myHex: me)
        var roster = rosterWith(2)
        let first = mesh.syncRoster(roster)
        mesh.setPairState(pairCallId: first[0].pairCallId, state: .connected)

        roster.apply(note: GroupCallNote(kind: .join, groupCallId: callId), senderHex: member(0x14), timestamp: 1_700_006_000)
        let second = mesh.syncRoster(roster)
        XCTAssertEqual(second.count, 1)
        XCTAssertEqual(second.first?.peerHex, member(0x14))
        XCTAssertEqual(mesh.state(forPeer: member(0x12)), .connected)
    }

    func testTilesPutMeFirstAndGridStaysTwoWide() {
        let roster = rosterWith(3)
        var mesh = GroupCallMesh(groupCallId: callId, myHex: member(0x11))
        _ = mesh.syncRoster(roster)
        let tiles = GroupCallTile.tiles(roster: roster, mesh: mesh) { _ in "Name" }
        XCTAssertEqual(tiles.count, 3)
        XCTAssertTrue(tiles[0].isMe)
        XCTAssertEqual(GroupCallTile.columnCount(tileCount: 1), 1)
        XCTAssertEqual(GroupCallTile.columnCount(tileCount: 6), 2)
    }
}


/// The group-call control bar's shape: same discipline as
/// the 1-to-1 bar — mute always, Leave last and the only
/// destructive control, titles never state-dependent.
/// Group calls are voice-only (William, Nov 20, 2026):
/// no camera or flip items, whatever the media.
final class GroupCallControlsTests: XCTestCase {

    func testVoiceBarIsMuteAndLeave() {
        let items = GroupCallControls.items(
            isMuted: false, isCameraOn: false, media: .voice)
        XCTAssertEqual(items.map(\.kind), [.mute, .leave])
        XCTAssertEqual(items.map(\.title), ["Mute", "Leave"])
        XCTAssertEqual(items.filter { $0.isDestructive }.map(\.kind), [.leave])
    }

    func testVideoMediaStillGetsNoCameraItems() {
        // Voice-only lobby: even a video-media call shows
        // just mute and leave — there is no camera to flip.
        let items = GroupCallControls.items(
            isMuted: true, isCameraOn: true, media: .video)
        XCTAssertEqual(items.map(\.kind), [.mute, .leave])
        XCTAssertEqual(items.first?.systemImage, "mic.slash.fill")
        XCTAssertEqual(items.last?.isDestructive, true)
    }

    func testBarFitsTheStandardWidth() {
        for media in [CallMedia.voice, .video] {
            let items = GroupCallControls.items(
                isMuted: false, isCameraOn: false, media: media)
            let row = CallControls.rowWidth(
                forContainerWidth: 375, count: items.count)
            XCTAssertLessThanOrEqual(
                row + CallControls.screenHorizontalInset * 2, 375)
        }
    }
}


/// The 173 record design: TWGCALL KATs, the codec round
/// trip, the envelope contract, and folding records into
/// rosters — the stream an Android phone produces must
/// fold into the same roster here.
final class GroupCallRecordTests: XCTestCase {

    private func katRecord(
        kind: String, count: UInt64 = 0, duration: UInt64 = 0
    ) -> GroupCallNoteRecord {
        GroupCallNoteRecord(
            groupId: Data((0..<16).map { UInt8($0) }),
            groupCallId: Data((16..<32).map { UInt8($0) }),
            kind: kind,
            actorMemberPubkey: Data(repeating: 0x11, count: 32),
            actorDevicePubkey: Data(repeating: 0x22, count: 32),
            createdAt: 1_700_000_000,
            participantCount: count,
            durationSeconds: duration)
    }

    func testGroupCallDigestKATs() throws {
        XCTAssertEqual(
            try Digests.groupCallDigest(note: katRecord(kind: "started")).twHex,
            "b9e2e5db09951cc7d0cd47a5dffbcc2506983c509854c3d1e3d6f8c09212da6a")
        XCTAssertEqual(
            try Digests.groupCallDigest(
                note: katRecord(kind: "ended", count: 4, duration: 125)).twHex,
            "23f85e1b4775bb419010f38601383b2ba8091a85566a554d063ced98f27dcef5")
    }

    func testRecordCodecRoundTrip() throws {
        var record = katRecord(kind: "ended", count: 4, duration: 125)
        record.signature = Data(repeating: 0x55, count: 64)
        XCTAssertEqual(try GroupCallNoteRecord(decoding: record.encoded()), record)
    }

    func testRecordEnvelopeContractAndVerify() throws {
        let member = try SodiumKit.signKeyPair(seed: Data(repeating: 0x41, count: 32))
        let device = try SodiumKit.signKeyPair(seed: Data(repeating: 0x42, count: 32))
        let identity = TinyWebIdentity(member: member, device: device)
        let groupId = Data((0..<16).map { UInt8($0) })
        let callId = Data((16..<32).map { UInt8($0) })
        let bytes = try GroupCallNoteRecords.buildEnvelope(
            groupId: groupId, groupCallId: callId, kind: .start,
            identity: identity, now: 1_700_000_000)
        let envelope = try Envelope(decoding: bytes)
        XCTAssertEqual(envelope.header.contentType, 173)
        XCTAssertEqual(envelope.header.groupId, groupId)
        let record = try GroupCallNoteRecords.record(inEnvelopeBytes: bytes)
        XCTAssertEqual(record.kind, "started")
        XCTAssertEqual(record.actorMemberPubkey, member.publicKey)
        XCTAssertTrue(GroupCallNoteRecords.verify(record))
        var tampered = record
        tampered.kind = "ended"
        XCTAssertFalse(GroupCallNoteRecords.verify(tampered))
    }

    private func makeIdentity(_ memberSeed: UInt8, _ deviceSeed: UInt8) throws -> TinyWebIdentity {
        TinyWebIdentity(
            member: try SodiumKit.signKeyPair(seed: Data(repeating: memberSeed, count: 32)),
            device: try SodiumKit.signKeyPair(seed: Data(repeating: deviceSeed, count: 32)))
    }

    private func makeRecord(
        _ identity: TinyWebIdentity, groupId: Data, callId: Data,
        kind: GroupCallNote.Kind, at: UInt64,
        count: UInt64 = 0, duration: UInt64 = 0, media: CallMedia = .voice
    ) throws -> GroupCallNoteRecord {
        let bytes = try GroupCallNoteRecords.buildEnvelope(
            groupId: groupId, groupCallId: callId, kind: kind,
            participantCount: count, durationSeconds: duration, media: media,
            identity: identity, now: at)
        return try GroupCallNoteRecords.record(inEnvelopeBytes: bytes)
    }

    func testFoldRecordsCarriesVideoStartMedia() throws {
        let alice = try makeIdentity(0x41, 0x42)
        let groupId = Data((0..<16).map { UInt8($0) })
        let callId = Data((16..<32).map { UInt8($0) })
        let started = try makeRecord(
            alice, groupId: groupId, callId: callId, kind: .start, at: 100, media: .video)
        XCTAssertEqual(started.media, "video")
        XCTAssertTrue(GroupCallNoteRecords.verify(started),
                      "media must not break the fields 1-8 signature")
        let live = GroupCallRosters.fold(records: [started], groupId: groupId.twHex)
        XCTAssertEqual(live.first?.media, .video)
    }

    func testFoldRecordsBuildsAndEndsTheRoster() throws {
        let alice = try makeIdentity(0x41, 0x42)
        let bob = try makeIdentity(0x51, 0x52)
        let groupId = Data((0..<16).map { UInt8($0) })
        let callId = Data((16..<32).map { UInt8($0) })
        let groupHex = groupId.twHex

        let started = try makeRecord(alice, groupId: groupId, callId: callId, kind: .start, at: 100)
        let joined = try makeRecord(bob, groupId: groupId, callId: callId, kind: .join, at: 110)

        // Deliberately out of order: the fold sorts first.
        let live = GroupCallRosters.fold(records: [joined, started], groupId: groupHex)
        XCTAssertEqual(live.count, 1)
        XCTAssertEqual(live.first?.starterHex, alice.member.publicKey.twHex)
        XCTAssertEqual(
            live.first?.participants,
            [alice.member.publicKey.twHex, bob.member.publicKey.twHex])
        XCTAssertEqual(live.first?.media, .voice)
        XCTAssertEqual(live.first?.isLive, true)

        let left = try makeRecord(bob, groupId: groupId, callId: callId, kind: .leave, at: 120)
        let ended = try makeRecord(
            alice, groupId: groupId, callId: callId, kind: .end, at: 130,
            count: 2, duration: 30)
        let done = GroupCallRosters.fold(
            records: [ended, left, joined, started], groupId: groupHex)
        XCTAssertEqual(done.count, 1)
        XCTAssertEqual(done.first?.isLive, false)
        XCTAssertEqual(done.first?.peakParticipants, 2)
        XCTAssertEqual(done.first?.participants, [alice.member.publicKey.twHex])
        XCTAssertEqual(
            done.first?.summaryLine(now: 130), "Group call \u{00B7} 1 min \u{00B7} 2 people")
    }

    func testFoldRecordsIgnoresOtherGroupsAndBadSignatures() throws {
        let alice = try makeIdentity(0x41, 0x42)
        let groupId = Data((0..<16).map { UInt8($0) })
        let otherGroup = Data((32..<48).map { UInt8($0) })
        let callId = Data((16..<32).map { UInt8($0) })
        let started = try makeRecord(alice, groupId: groupId, callId: callId, kind: .start, at: 100)
        let foreign = try makeRecord(alice, groupId: otherGroup, callId: callId, kind: .start, at: 100)
        var forged = started
        forged.signature = Data(repeating: 0x99, count: 64)
        XCTAssertTrue(GroupCallRosters.fold(records: [foreign], groupId: groupId.twHex).isEmpty)
        XCTAssertTrue(GroupCallRosters.fold(records: [forged], groupId: groupId.twHex).isEmpty)
        XCTAssertEqual(
            GroupCallRosters.fold(records: [started, foreign], groupId: groupId.twHex).count, 1)
    }
}

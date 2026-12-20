import XCTest
@testable import TinyWeb

/// Group calls, the voice lobby, missed calls and push registration on
/// this phone: what they send to the box and show, whichever class
/// holds the code. One-to-one calls are covered in `CallTests`.
final class CallModelsTests: XCTestCase {
    private let groupId = String(repeating: "0a", count: 16)
    private let callId = String(repeating: "51", count: 16)

    private func person() throws -> TinyWebIdentity {
        SodiumKit.initialize()
        return TinyWebIdentity(
            member: try SodiumKit.generateSignKeyPair(), device: try SodiumKit.generateSignKeyPair())
    }

    private func envelopes(_ box: PretendBox, type: UInt32) throws -> [Data] {
        try box.sent.filter { $0.what == "POST /content/submit" }.map(\.body)
            .filter { try Envelope(decoding: $0).header.contentType == type }
    }

    private func notes(_ box: PretendBox) throws -> [GroupCallNoteRecord] {
        try envelopes(box, type: TinyWebContentType.groupCallNote)
            .map { try GroupCallNoteRecords.record(inEnvelopeBytes: $0) }
    }

    private func signals(_ box: PretendBox) throws -> [String] {
        try envelopes(box, type: TinyWebContentType.callSignal).map { try Calls.signal(inEnvelopeBytes: $0).kind }
    }

    private func give(_ box: PretendBox, notes: [Data]) throws {
        try box.answer("/content/recent", "envelopes", notes.map {
            FetchedEnvelope(
                content_type: TinyWebContentType.groupCallNote, timestamp: 1, envelope: $0.twHex)
        })
    }

    /// A phone in one group, allowed to use the microphone.
    @MainActor
    private func inAGroup(_ box: PretendBox) async throws -> (model: AppModel, me: String, group: NodeGroup) {
        let (model, me) = try await box.phone()
        box.answer("/groups", #"""
        {"groups":[{"group_id":"\#(groupId)","name":"Cousins","creator":"\#(me)",
        "created_at":1,"members":["\#(me)"]}]}
        """#)
        box.answer("/lobby/presence", #"{"members":[]}"#)
        try give(box, notes: [])
        await model.messages.loadGroups()
        model.mediaPermissionRequester = { _ in true }
        model.errorMessage = nil
        return (model, me, try XCTUnwrap(model.messages.groups.first))
    }

    private func invite(_ id: String, from: TinyWebIdentity) -> NodeCallSignal {
        NodeCallSignal(
            call_id: id, kind: "invite", from_member_pubkey: from.memberPubkeyHex,
            from_device_pubkey: from.devicePubkeyHex, payload: "v=0",
            created_at: UInt64(Date().timeIntervalSince1970))
    }

    // MARK: Group calls

    @MainActor
    func testStartingAndBeingTheLastToLeaveAGroupCall() async throws {
        let box = PretendBox()
        let (model, me, group) = try await inAGroup(box)
        await model.groupCalls.joinOrStartGroupCall(group: group)
        XCTAssertNil(model.errorMessage)
        XCTAssertTrue(model.groupCalls.isInGroupCall)
        XCTAssertEqual(model.groupCalls.groupCallGroupId, groupId)
        XCTAssertEqual(try notes(box).map(\.kind), ["started"])
        XCTAssertFalse(model.groupCalls.isMuted)
        model.groupCalls.toggleGroupMute()
        XCTAssertTrue(model.groupCalls.isMuted)

        try give(box, notes: envelopes(box, type: TinyWebContentType.groupCallNote))
        await model.groupCalls.refreshGroupCallNotes()
        XCTAssertEqual(model.groupCalls.liveGroupCall(for: groupId)?.participants, [me])
        XCTAssertEqual(model.groupCalls.groupCallTiles.count, 1)
        XCTAssertTrue(model.groupCalls.groupCallIAmStarter)

        // Busy: the lobby is closed to us and another call is declined.
        await model.lobby.joinGameRoomLobby()
        XCTAssertEqual(model.errorMessage, "Finish your call before joining the game-room lobby.")
        XCTAssertFalse(model.lobby.isInGameRoomLobby)
        model.errorMessage = nil
        await model.calls.handleCallSignal(invite(callId, from: try person()))
        XCTAssertEqual(model.calls.callPhase, .idle)
        XCTAssertEqual(try signals(box), ["decline"])

        await model.groupCalls.leaveGroupCall()
        XCTAssertFalse(model.groupCalls.isInGroupCall)
        XCTAssertNil(model.groupCalls.groupCallGroupId)
        XCTAssertEqual(try notes(box).map(\.kind), ["started", "left", "ended"])
        XCTAssertEqual(try notes(box).last?.participantCount, 1)
    }

    @MainActor
    func testTheStarterEndsItForEveryone() async throws {
        let box = PretendBox()
        let (model, _, group) = try await inAGroup(box)
        await model.groupCalls.startGroupCall(group: group, media: .voice)
        try give(box, notes: envelopes(box, type: TinyWebContentType.groupCallNote))
        await model.groupCalls.refreshGroupCallNotes()
        await model.groupCalls.endGroupCallForEveryone()
        XCTAssertFalse(model.groupCalls.isInGroupCall)
        XCTAssertEqual(try notes(box).map(\.kind), ["started", "ended"])
    }

    @MainActor
    func testOtherPeoplesGroupCallNeverRingsHere() async throws {
        let box = PretendBox()
        let (model, _, group) = try await inAGroup(box)
        let (ann, bob) = (try person(), try person())
        let now = UInt64(Date().timeIntervalSince1970)
        func note(_ kind: GroupCallNote.Kind, _ who: TinyWebIdentity, _ at: UInt64) throws -> Data {
            try GroupCallNoteRecords.buildEnvelope(
                groupId: try TinyWebHex.decode(groupId), groupCallId: try TinyWebHex.decode(callId),
                kind: kind, identity: who, now: at)
        }
        try give(box, notes: [note(.start, ann, now - 5), note(.join, bob, now - 4)])
        await model.groupCalls.refreshGroupCallNotes()
        XCTAssertEqual(
            model.groupCalls.liveGroupCall(for: groupId)?.participants,
            [ann.memberPubkeyHex, bob.memberPubkeyHex])
        XCTAssertFalse(model.groupCalls.isInGroupCall)

        let pair = try XCTUnwrap(GroupCallPairing.pairCallId(
            groupCallIdHex: callId, memberA: ann.memberPubkeyHex, memberB: bob.memberPubkeyHex))
        await model.calls.handleCallSignal(invite(pair, from: ann))
        XCTAssertEqual(model.calls.callPhase, .idle)
        XCTAssertTrue(try signals(box).isEmpty)

        await model.groupCalls.startGroupCall(group: group, media: .voice)
        XCTAssertEqual(model.errorMessage, "A group call is already going on here — join it instead.")
        XCTAssertFalse(model.groupCalls.isInGroupCall)

        // Nothing left in the notes: the call is gone from the room.
        try give(box, notes: [])
        await model.groupCalls.refreshGroupCallNotes()
        XCTAssertNil(model.groupCalls.liveGroupCall(for: groupId))
    }

    @MainActor
    func testWithoutTheMicrophoneNothingStarts() async throws {
        let box = PretendBox()
        let (model, _, group) = try await inAGroup(box)
        model.mediaPermissionRequester = { _ in false }
        await model.groupCalls.startGroupCall(group: group, media: .voice)
        XCTAssertEqual(model.errorMessage, "Microphone permission is needed for a call.")
        await model.lobby.joinGameRoomLobby()
        XCTAssertEqual(model.errorMessage, "Microphone permission is needed for the voice lobby.")
        XCTAssertFalse(model.groupCalls.isInGroupCall)
        XCTAssertFalse(model.lobby.isInGameRoomLobby)
        XCTAssertTrue(try notes(box).isEmpty)
    }

    /// An error still showing from before must not stop a group call
    /// from opening once its note is posted, starting or joining.
    @MainActor
    func testAnOldErrorDoesNotStopAGroupCall() async throws {
        for joining in [false, true] {
            let box = PretendBox()
            let (model, _, group) = try await inAGroup(box)
            if joining {
                try give(box, notes: [GroupCallNoteRecords.buildEnvelope(
                    groupId: try TinyWebHex.decode(groupId), groupCallId: try TinyWebHex.decode(callId),
                    kind: .start, identity: try person(), now: UInt64(Date().timeIntervalSince1970) - 5)])
                await model.groupCalls.refreshGroupCallNotes()
            }
            model.errorMessage = "Something from earlier went wrong."
            await model.groupCalls.joinOrStartGroupCall(group: group)
            XCTAssertTrue(model.groupCalls.isInGroupCall, joining ? "join" : "start")
            XCTAssertEqual(model.groupCalls.groupCallGroupId, groupId)
            XCTAssertEqual(try notes(box).map(\.kind), [joining ? "joined" : "started"])
            await model.groupCalls.leaveGroupCall()
        }
    }

    /// When the box does not take the note, no call opens.
    @MainActor
    func testAGroupCallTheBoxRefusedDoesNotOpen() async throws {
        for joining in [false, true] {
            let box = PretendBox()
            let (model, _, group) = try await inAGroup(box)
            if joining {
                try give(box, notes: [GroupCallNoteRecords.buildEnvelope(
                    groupId: try TinyWebHex.decode(groupId), groupCallId: try TinyWebHex.decode(callId),
                    kind: .start, identity: try person(), now: UInt64(Date().timeIntervalSince1970) - 5)])
                await model.groupCalls.refreshGroupCallNotes()
            }
            box.broken = ["/content/submit"]
            await model.groupCalls.joinOrStartGroupCall(group: group)
            XCTAssertFalse(model.groupCalls.isInGroupCall, joining ? "join" : "start")
            XCTAssertNotNil(model.errorMessage)
        }
    }

    /// A one-to-one call cannot start during a group call, and a
    /// group call cannot start or be joined during a one-to-one call.
    @MainActor
    func testOneCallAtATime() async throws {
        let box = PretendBox()
        let (model, _, group) = try await inAGroup(box)
        await model.groupCalls.joinOrStartGroupCall(group: group)
        XCTAssertTrue(model.groupCalls.isInGroupCall)
        await model.calls.startCall(partnerHex: try person().memberPubkeyHex, media: .voice)
        XCTAssertEqual(model.calls.callPhase, .idle)
        XCTAssertEqual(model.errorMessage, GroupCallsModel.busyMessage)
        XCTAssertTrue(try signals(box).isEmpty)
        XCTAssertTrue(model.groupCalls.isInGroupCall)
        await model.groupCalls.leaveGroupCall()

        // In a one-to-one call: no group call starts.
        let other = PretendBox()
        let (busy, _, room) = try await inAGroup(other)
        busy.calls.callPhase = .inCall(callId: callId, partnerHex: try person().memberPubkeyHex, media: .voice)
        await busy.groupCalls.joinOrStartGroupCall(group: room)
        XCTAssertFalse(busy.groupCalls.isInGroupCall)
        XCTAssertEqual(busy.errorMessage, GroupCallsModel.busyMessage)
        XCTAssertTrue(try notes(other).isEmpty)
        busy.calls.callPhase = .idle
    }

    // MARK: The voice lobby

    @MainActor
    func testAFullLobbyTurnsYouAway() async throws {
        let box = PretendBox()
        let (model, _, _) = try await inAGroup(box)
        XCTAssertFalse(model.lobby.isGameRoomLobbyLive)
        let rows = (0..<GameRoomLobby.maxOccupants).map {
            #"{"member_pubkey":"\#(String(repeating: "\($0)", count: 64))","device_pubkey":"\#(String(repeating: "\($0)", count: 64))"}"#
        }
        box.answer("/lobby/presence", "{\"members\":[\(rows.joined(separator: ","))]}")
        await model.lobby.refreshGameRoomLobbyPresence()
        XCTAssertEqual(model.lobby.gameRoomLobbyOccupants.count, GameRoomLobby.maxOccupants)
        XCTAssertTrue(model.lobby.isGameRoomLobbyLive)
        await model.lobby.joinGameRoomLobby()
        XCTAssertEqual(
            model.errorMessage,
            "The voice lobby is full — it holds up to \(GameRoomLobby.maxOccupants) people.")
        XCTAssertFalse(model.lobby.isInGameRoomLobby)

        model.errorMessage = nil
        box.broken = ["/lobby/presence"]
        await model.lobby.refreshGameRoomLobbyPresence()
        XCTAssertNotNil(model.errorMessage)
        XCTAssertEqual(model.lobby.gameRoomLobbyOccupants.count, GameRoomLobby.maxOccupants)
    }

    /// Starting a group call and joining one both take you out.
    @MainActor
    func testAGroupCallTakesYouOutOfTheLobby() async throws {
        for joining in [false, true] {
            let box = PretendBox()
            let (model, _, group) = try await inAGroup(box)
            box.answer("/lobby/signals", #"{"signals":[],"count":0}"#)
            if joining {
                try give(box, notes: [GroupCallNoteRecords.buildEnvelope(
                    groupId: try TinyWebHex.decode(groupId), groupCallId: try TinyWebHex.decode(callId),
                    kind: .start, identity: try person(), now: UInt64(Date().timeIntervalSince1970) - 5)])
                await model.groupCalls.refreshGroupCallNotes()
            }
            await model.lobby.joinGameRoomLobby()
            XCTAssertTrue(model.lobby.isInGameRoomLobby)
            model.errorMessage = nil
            await model.groupCalls.joinOrStartGroupCall(group: group)
            XCTAssertNil(model.errorMessage)
            XCTAssertTrue(model.groupCalls.isInGroupCall)
            XCTAssertFalse(model.lobby.isInGameRoomLobby)
            XCTAssertFalse(LobbyAudioEngine.sessionClaimed)
            await model.groupCalls.leaveGroupCall()
        }
    }

    // MARK: Missed calls

    @MainActor
    func testAMissedCallShowsItsVoiceNoteUntilDismissed() async throws {
        let box = PretendBox()
        let model = try await box.phone().model
        let ann = try person()
        let now = UInt64(Date().timeIntervalSince1970)
        var old = invite(callId, from: ann)
        old.created_at = now - 3600
        await model.calls.handleCallSignal(old)
        XCTAssertEqual(model.calls.callPhase, .idle)
        XCTAssertTrue(model.missedCalls.hasMissedCall(from: ann.memberPubkeyHex))
        XCTAssertNil(model.missedCalls.voiceNote(forPartnerHex: ann.memberPubkeyHex))

        func row(_ at: UInt64, _ blob: String) -> NodeMissedNote {
            NodeMissedNote(
                call_id: callId, caller_member_pubkey: ann.memberPubkeyHex,
                caller_device_pubkey: ann.devicePubkeyHex, callee_member_pubkey: "",
                created_at: at, voice_blob_id: blob, voice_duration_seconds: 3, voice_format: "m4a")
        }
        // Too old for this miss, then one without a voice, then the one.
        try box.answer("/missed-notes", "notes", [row(now - 900, "aa"), row(now, ""), row(now, "cc")])
        await model.missedCalls.refreshMissedNotes()
        XCTAssertEqual(model.missedCalls.voiceNote(forPartnerHex: ann.memberPubkeyHex)?.voice_blob_id, "cc")

        model.missedCalls.dismissMissedCall(from: ann.memberPubkeyHex)
        XCTAssertFalse(model.missedCalls.hasMissedCall(from: ann.memberPubkeyHex))
        XCTAssertNil(model.missedCalls.voiceNote(forPartnerHex: ann.memberPubkeyHex))
    }

    @MainActor
    func testAVoiceNoteIsUploadedThenPointedAt() async throws {
        let box = PretendBox()
        let model = try await box.phone().model
        let ann = try person()
        let offer = VoiceNoteOffer(callIdHex: callId, partnerHex: ann.memberPubkeyHex)
        model.missedCalls.voiceNoteOffer = offer
        let audio = Data("sound".utf8)
        await model.missedCalls.sendVoiceNote(offer: offer, audio: audio, durationSeconds: 4)
        XCTAssertNil(model.errorMessage)
        XCTAssertNil(model.missedCalls.voiceNoteOffer)
        let blob = Digests.sha256(audio).twHex
        XCTAssertEqual(box.sent.first { $0.what == "PUT /blobs/\(blob)" }?.body, audio)
        let note = try XCTUnwrap(envelopes(box, type: TinyWebContentType.missedCallNote)
            .map { try MissedNotes.note(inEnvelopeBytes: $0) }.first)
        XCTAssertEqual(note.voiceBlobId.twHex, blob)
        XCTAssertEqual(note.calleeMemberPubkey.twHex, ann.memberPubkeyHex)
        XCTAssertEqual(note.voiceDurationSeconds, 4)
    }

    // MARK: Push registration

    @MainActor
    private func count(_ box: PretendBox, _ what: String, reaches wanted: Int) async -> Bool {
        for _ in 0..<200 {
            if box.sent.filter({ $0.what == what }).count >= wanted { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return false
    }

    @MainActor
    func testTheBoxHasThisPhonesTokenUntilItIsWithdrawn() async throws {
        let box = PretendBox()
        let model = try await box.phone().model
        model.wakes.pushTokenUpdated("a1b2")
        let registered = await count(box, "POST /push/register", reaches: 1)
        XCTAssertTrue(registered)
        // Coming back to the app registers again, in case it failed.
        model.wakes.setAppActive(true)
        let again = await count(box, "POST /push/register", reaches: 2)
        XCTAssertTrue(again)

        model.wakes.pushTokenInvalidated()
        let withdrawn = await count(box, "POST /push/unregister", reaches: 1)
        XCTAssertTrue(withdrawn)
        model.wakes.setAppActive(true)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(box.sent.filter { $0.what == "POST /push/register" }.count, 2)
    }
}

import XCTest
@testable import TinyWeb

/// Who may answer, change or end a call: the person in it, on whichever
/// phone of theirs took it. Someone else in the family who knows the
/// call's id may not.
@MainActor
final class CallPeerTests: XCTestCase {
    private let callId = String(repeating: "51", count: 16)
    private let mom = String(repeating: "61", count: 32)
    private let momsPhone = String(repeating: "62", count: 32)
    private let momsOther = String(repeating: "63", count: 32)
    private let stranger = String(repeating: "71", count: 32)

    private func signal(
        _ kind: String, from member: String, on phone: String, call: String? = nil,
        payload: String = "", fingerprint: String = ""
    ) -> NodeCallSignal {
        NodeCallSignal(
            call_id: call ?? callId, kind: kind, from_member_pubkey: member, from_device_pubkey: phone,
            media_fingerprint: fingerprint, payload: payload,
            created_at: UInt64(Date().timeIntervalSince1970))
    }

    private func sent(_ box: PretendBox) throws -> [CallSignal] {
        try box.sent.filter { $0.what == "POST /content/submit" }.map(\.body)
            .filter { try Envelope(decoding: $0).header.contentType == TinyWebContentType.callSignal }
            .map { try Calls.signal(inEnvelopeBytes: $0) }
    }

    private struct NoCall: Error { let why: String? }

    /// Mom has two phones, and a call to her is ringing on both.
    private func callingMom() async throws -> (box: PretendBox, model: AppModel, call: String, offer: CallSignal) {
        let box = PretendBox()
        let (model, _) = try await box.phone()
        let phones = [momsPhone, momsOther].map {
            #"{"device_pubkey":"\#($0)","label":"Phone","status":"active","issued_at":1,"expires_at":0}"#
        }
        box.answer("/household/devices", #"""
        {"members":[{"member":"\#(mom)","username":"Mom","parents":[],
        "devices":[\#(phones.joined(separator: ","))]}]}
        """#)
        model.mediaPermissionRequester = { _ in true }
        await model.calls.startCall(partnerHex: mom, media: .voice)
        guard case .outgoing(let call, _, _) = model.calls.callPhase else {
            throw NoCall(why: model.errorMessage)
        }
        let offers = try sent(box).filter { $0.kind == "invite" }
        XCTAssertEqual(Set(offers.map(\.toDevicePubkey.twHex)), [momsPhone, momsOther])
        return (box, model, call, try XCTUnwrap(offers.first))
    }

    /// What a phone of hers would answer, with no sound flowing (see
    /// `CallTests.realOfferInvite`).
    private func answer(to offer: CallSignal) async throws -> (sdp: String, fingerprint: String) {
        let hers = CallEngine()
        defer { hers.close() }
        hers.prepare(wantsVideo: false, iceServers: [])
        try await hers.setRemoteOffer(offer.payload.replacingOccurrences(of: "a=sendrecv", with: "a=inactive"))
        return try await hers.makeAnswer()
    }

    func testTheSecondPhoneInvitedAnswersAndTheFirstCannotEndIt() async throws {
        let (_, model, call, offer) = try await callingMom()
        let real = try await answer(to: offer)

        // Someone else answers, declines or hangs up: it goes on ringing.
        for kind in ["accept", "decline", "end", "restart", "candidate"] {
            await model.calls.handleCallSignal(signal(
                kind, from: stranger, on: momsPhone, call: call, payload: real.sdp, fingerprint: real.fingerprint))
            guard case .outgoing = model.calls.callPhase else {
                return XCTFail("\(kind) from someone else: \(model.calls.callPhase)")
            }
        }
        // One of hers is busy, the other still rings.
        await model.calls.handleCallSignal(signal("decline", from: mom, on: momsPhone, call: call))
        guard case .outgoing = model.calls.callPhase else {
            return XCTFail("one busy phone: \(model.calls.callPhase)")
        }
        await model.calls.handleCallSignal(signal(
            "accept", from: mom, on: momsOther, call: call, payload: real.sdp, fingerprint: real.fingerprint))
        guard case .connecting = model.calls.callPhase else {
            return XCTFail("her other phone answered: \(model.calls.callPhase)")
        }
        for kind in ["decline", "end"] {
            for (who, phone) in [(mom, momsPhone), (stranger, momsOther)] {
                await model.calls.handleCallSignal(signal(kind, from: who, on: phone, call: call))
                guard case .connecting = model.calls.callPhase else {
                    return XCTFail("\(kind) from a phone not in the call: \(model.calls.callPhase)")
                }
            }
        }
        await model.calls.handleCallSignal(signal("end", from: mom, on: momsOther, call: call))
        XCTAssertEqual(model.calls.callPhase, .idle)
    }

    func testBothPhonesBusyEndsTheRinging() async throws {
        let (_, model, call, _) = try await callingMom()
        await model.calls.handleCallSignal(signal("decline", from: mom, on: momsOther, call: call))
        guard case .outgoing = model.calls.callPhase else {
            return XCTFail("one busy phone: \(model.calls.callPhase)")
        }
        await model.calls.handleCallSignal(signal("decline", from: mom, on: momsPhone, call: call))
        XCTAssertEqual(model.calls.callPhase, .idle)
    }

    func testOnlyTheCallerCanStopMyPhoneRinging() async throws {
        let (model, _) = try await PretendBox().phone()
        // Hers came ahead of the invite, and so did one that isn't hers.
        await model.calls.handleCallSignal(signal("candidate", from: stranger, on: momsPhone, payload: "not hers"))
        await model.calls.handleCallSignal(signal("candidate", from: mom, on: momsPhone, payload: "hers"))
        await model.calls.handleCallSignal(signal("invite", from: mom, on: momsPhone, payload: "v=0"))
        XCTAssertEqual(model.calls.queuedCandidates, ["hers"])
        for kind in ["decline", "end", "restart", "accept", "candidate"] {
            await model.calls.handleCallSignal(signal(kind, from: stranger, on: momsPhone, payload: "not hers"))
            guard case .incoming = model.calls.callPhase else {
                return XCTFail("\(kind) from someone else: \(model.calls.callPhase)")
            }
        }
        XCTAssertEqual(model.calls.queuedCandidates, ["hers"])
        await model.calls.handleCallSignal(signal("end", from: mom, on: momsPhone))
        XCTAssertEqual(model.calls.callPhase, .idle)
    }

    func testAPairInAGroupCallIsOnlyForItsTwoPeople() async throws {
        let box = PretendBox()
        let (model, me) = try await box.phone()
        let ann = TinyWebIdentity(
            member: try SodiumKit.generateSignKeyPair(), device: try SodiumKit.generateSignKeyPair())
        let groupId = String(repeating: "0a", count: 16)
        box.answer("/groups", #"""
        {"groups":[{"group_id":"\#(groupId)","name":"Cousins","creator":"\#(me)",
        "created_at":1,"members":["\#(me)","\#(ann.memberPubkeyHex)"]}]}
        """#)
        let started = try GroupCallNoteRecords.buildEnvelope(
            groupId: try TinyWebHex.decode(groupId), groupCallId: try TinyWebHex.decode(callId),
            kind: .start, identity: ann, now: UInt64(Date().timeIntervalSince1970) - 5)
        try box.answer("/content/recent", "envelopes", [FetchedEnvelope(
            content_type: TinyWebContentType.groupCallNote, timestamp: 1, envelope: started.twHex)])
        model.mediaPermissionRequester = { _ in true }
        await model.messages.loadGroups()
        await model.groupCalls.refreshGroupCallNotes()
        await model.groupCalls.joinGroupCall(group: try XCTUnwrap(model.messages.groups.first))

        // Anyone can work this out from the notes.
        let pair = try XCTUnwrap(GroupCallPairing.pairCallId(
            groupCallIdHex: callId, memberA: me, memberB: ann.memberPubkeyHex))
        XCTAssertEqual(model.groupCalls.groupCallMesh?.pairStates[pair], .connecting)
        await model.calls.handleCallSignal(signal("end", from: stranger, on: ann.devicePubkeyHex, call: pair))
        XCTAssertEqual(model.groupCalls.groupCallMesh?.pairStates[pair], .connecting)
        XCTAssertEqual(model.calls.callPhase, .idle, "and it never rings")
        await model.calls.handleCallSignal(signal("end", from: ann.memberPubkeyHex, on: ann.devicePubkeyHex, call: pair))
        XCTAssertEqual(model.groupCalls.groupCallMesh?.pairStates[pair], .ended)
        await model.groupCalls.leaveGroupCall()
    }
}

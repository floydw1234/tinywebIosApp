import AVFoundation
import Combine
import Foundation
import os
import WebRTC

/// What a group call needs from the family or neighborhood whose
/// group it is in.
@MainActor
protocol GroupCallsHost: CallHost {
    var messages: MessagesModel { get }
    var lobby: LobbyModel { get }
    func knownDevices(forMemberHex memberHex: String) -> [String]
}

extension AppModel: GroupCallsHost {}

/// Group calls (mesh v1): rosters folded from the signed notes on
/// the box, plus one engine per other person while I am in a call.
@MainActor
public final class GroupCallsModel: ObservableObject, CallFeature {
    weak var host: (any GroupCallsHost)?
    var callHost: (any CallHost)? { host }

    /// Folded rosters by group id hex, in start order.
    @Published public private(set) var groupCallRostersByGroup: [String: [GroupCallRoster]] = [:]
    /// My mesh state while in a group call; nil when not in one.
    @Published public private(set) var groupCallMesh: GroupCallMesh?
    /// The group my current group call belongs to.
    @Published public private(set) var groupCallGroupId: String?
    @Published public private(set) var groupCallMedia: CallMedia = .voice
    /// Remote video tracks by peer member hex, for the tile grid.
    @Published public private(set) var groupCallRemoteTracks: [String: RTCVideoTrack] = [:]
    private var groupCallEngines: [String: CallEngine] = [:]
    /// The group call's one shared camera source (H18), created
    /// when a video group call starts/joins and fanned out to
    /// every pair engine; self-preview reads its stable track.
    private var groupSharedVideo: SharedLocalVideo?
    private var groupCallPeerDeviceHex: [String: String] = [:]
    private var groupCallQueuedCandidates: [String: [String]] = [:]
    @Published public private(set) var isMuted = false
    @Published public private(set) var isCameraOn = true
    /// True while the group call (the lobby) keeps running with
    /// its grid hidden, so the board can hold the screen.
    @Published public var groupCallMinimized: Bool = false

    /// The live group-call roster for a group, if one stands.
    public func liveGroupCall(for groupId: String) -> GroupCallRoster? {
        GroupCallRosters.liveRoster(in: groupCallRostersByGroup[groupId] ?? [])
    }

    /// True while I am in any group call.
    public var isInGroupCall: Bool { groupCallMesh != nil }

    /// Tiles for the in-call grid, or empty when not in a call.
    public var groupCallTiles: [GroupCallTile] {
        guard let mesh = groupCallMesh,
              let roster = liveGroupCall(for: groupCallGroupId ?? "")
                ?? groupCallRostersByGroup[groupCallGroupId ?? ""]?.last
        else { return [] }
        return GroupCallTile.tiles(roster: roster, mesh: mesh) { [weak self] hex in
            self?.userName(forPubkeyHex: hex) ?? TinyWebHex.short(hex)
        }
    }

    /// Whether the starter controls (End for everyone) show.
    public var groupCallIAmStarter: Bool {
        guard let groupId = groupCallGroupId, let me = myPubkeyHex else { return false }
        return groupCallRostersByGroup[groupId]?.last?.starterHex == me
    }

    /// Refolds one group's rosters from its loaded thread and,
    /// when I am in that group's call, syncs the mesh to the new
    /// roster (newcomers connect, leavers' pairs end, an ended
    /// call tears my side down).
    /// Fetches the household's group-call note records
    /// (content type 173) and refolds every known group's
    /// roster from them, then syncs my mesh to my call's
    /// new roster: newcomers connect, leavers' pairs end,
    /// an ended call tears my side down. A failed fetch
    /// leaves the last fold in place — rosters are
    /// derived state, refreshed on every thread load and
    /// after every note I post.
    public func refreshGroupCallNotes() async {
        guard let client = signedClient,
              let identity = try? activeIdentity() else { return }
        let fetched: [FetchedEnvelope]
        do {
            fetched = try await client.getContentRecent(
                forHex: identity.device.publicKey.twHex,
                contentType: TinyWebContentType.groupCallNote,
                limit: 200)
        } catch { return }
        var recordsByGroup: [String: [GroupCallNoteRecord]] = [:]
        for item in fetched {
            guard let bytes = try? TinyWebHex.decode(item.envelope),
                  let record = try? GroupCallNoteRecord(
                    decoding: Envelope(decoding: bytes).payloadCiphertext)
            else { continue }
            recordsByGroup[record.groupId.twHex, default: []].append(record)
        }
        for group in host?.messages.groups ?? [] {
            groupCallRostersByGroup[group.group_id] = GroupCallRosters.fold(
                records: recordsByGroup[group.group_id] ?? [],
                groupId: group.group_id)
        }
        guard let groupId = groupCallGroupId, var mesh = groupCallMesh,
              let roster = groupCallRostersByGroup[groupId]?
                .first(where: { $0.groupCallId == mesh.groupCallId })
        else { return }
        if !roster.isLive {
            teardownGroupCallLocally()
            return
        }
        let added = mesh.syncRoster(roster)
        groupCallMesh = mesh
        for pair in added where pair.isOfferer {
            Task { await self.connectGroupPair(pairCallId: pair.pairCallId, peerHex: pair.peerHex) }
        }
        // Pairs whose peer left: close just that engine.
        for (pairId, peer) in mesh.peerByPair where !roster.participants.contains(peer) {
            groupCallEngines[pairId]?.close()
            groupCallEngines.removeValue(forKey: pairId)
            groupCallRemoteTracks.removeValue(forKey: peer)
        }
    }

    /// The lobby door: one Join for the user. If a call is
    /// already standing in the group, join it; if the room
    /// is empty, this starts the call. Whether a call is
    /// being created is an implementation detail the room
    /// never shows (William, Nov 20, 2026).
    /// The phone takes one call at a time, whichever family has it.
    static let busyMessage = "Finish your call before starting another one."

    public func joinOrStartGroupCall(group: NodeGroup) async {
        if liveGroupCall(for: group.group_id) != nil {
            await joinGroupCall(group: group)
        } else {
            await startGroupCall(group: group, media: .voice)
        }
    }

    /// Starts a group call in `group`: posts the signed start
    /// note with a fresh group call id, then waits in the call
    /// for others to join. Never rings anyone.
    public func startGroupCall(group: NodeGroup, media: CallMedia) async {
        guard host?.isBusyWithACall == false else {
            if host != nil { errorMessage = Self.busyMessage }
            return
        }
        guard liveGroupCall(for: group.group_id) == nil else {
            errorMessage = "A group call is already going on here — join it instead."
            return
        }
        guard let me = myPubkeyHex else { return }
        if media == .video {
            guard await requestMediaPermission(.video) else {
                errorMessage = "Camera permission is needed for a video call."
                return
            }
        }
        guard await requestMediaPermission(.audio) else {
            errorMessage = "Microphone permission is needed for a call."
            return
        }
        let groupCallId = GroupCallNote.freshGroupCallId()
        // A call may have begun while the permission was asked.
        guard host?.isBusyWithACall == false else {
            errorMessage = Self.busyMessage
            return
        }
        // Go by whether this post worked, not by the banner: an
        // older error still showing must not stop the call.
        guard await postGroupCallNote(
            group: group, note: GroupCallNote(kind: .start, groupCallId: groupCallId, media: media))
        else { return }
        // The lobby lets go of the audio before the call takes it.
        callHost?.leaveLobbyForCall()
        groupCallGroupId = group.group_id
        groupCallMedia = media
        groupSharedVideo = media == .video ? SharedLocalVideo() : nil
        _ = groupSharedVideo?.acquireSource()
        isMuted = false
        isCameraOn = media == .video
        groupCallMinimized = false
        groupCallMesh = GroupCallMesh(groupCallId: groupCallId, myHex: me)
        // One CallKit call for the whole mesh, so CallKit
        // activates the shared audio session like any call.
        voIPPushManager?.startOutgoingCall(
            callId: groupCallId, handle: "Group call", hasVideo: media == .video)
        await refreshGroupCallNotes()
    }

    /// Joins the live group call in `group`: posts a join note,
    /// then connects a pair to everyone currently in the call.
    public func joinGroupCall(group: NodeGroup) async {
        guard host?.isBusyWithACall == false else {
            if host != nil { errorMessage = Self.busyMessage }
            return
        }
        guard let me = myPubkeyHex, let roster = liveGroupCall(for: group.group_id) else { return }
        guard roster.canJoin(memberHex: me) else {
            errorMessage = roster.isFull
                ? GroupCallRoster.fullMessage
                : "You are already in this group call."
            return
        }
        if roster.media == .video {
            guard await requestMediaPermission(.video) else {
                errorMessage = "Camera permission is needed for a video call."
                return
            }
        }
        guard await requestMediaPermission(.audio) else {
            errorMessage = "Microphone permission is needed for a call."
            return
        }
        guard host?.isBusyWithACall == false else {
            errorMessage = Self.busyMessage
            return
        }
        guard await postGroupCallNote(
            group: group, note: GroupCallNote(kind: .join, groupCallId: roster.groupCallId))
        else { return }
        // The lobby lets go of the audio before the call takes it.
        callHost?.leaveLobbyForCall()
        groupCallGroupId = group.group_id
        groupCallMedia = roster.media
        groupSharedVideo = roster.media == .video ? SharedLocalVideo() : nil
        _ = groupSharedVideo?.acquireSource()
        isMuted = false
        isCameraOn = roster.media == .video
        var mesh = GroupCallMesh(groupCallId: roster.groupCallId, myHex: me)
        let added = mesh.syncRoster(roster)
        groupCallMinimized = false
        groupCallMesh = mesh
        // One CallKit call for the whole mesh, so CallKit
        // activates the shared audio session like any call.
        voIPPushManager?.startOutgoingCall(
            callId: roster.groupCallId, handle: "Group call", hasVideo: roster.media == .video)
        for pair in added where pair.isOfferer {
            await connectGroupPair(pairCallId: pair.pairCallId, peerHex: pair.peerHex)
        }
        await refreshGroupCallNotes()
    }

    /// Leaves the group call: ends my pairs and posts a leave
    /// note. If I was the last person in, the fold ends the call
    /// and the room keeps the summary line.
    public func leaveGroupCall() async {
        guard let groupId = groupCallGroupId, groupCallMesh != nil,
              let group = host?.messages.groups.first(where: { $0.group_id == groupId }) else {
            teardownGroupCallLocally()
            return
        }
        guard let mesh = groupCallMesh else { return }
        for pairId in mesh.pairCallIds {
            if let peer = mesh.peerByPair[pairId] {
                await sendGroupPairSignal(kind: "end", pairCallId: pairId, peerHex: peer)
            }
        }
        // If I am the last one out, my leave empties the
        // call: post the ended note too, carrying the peak
        // and the duration, so every phone keeps the same
        // summary (the Android stream does the same).
        let rosterBefore = liveGroupCall(for: group.group_id)
        let iAmLastOut = rosterBefore?.participants.count == 1
            && rosterBefore?.participants.first == mesh.myHex
        teardownGroupCallLocally()
        await postGroupCallNote(group: group, note: GroupCallNote(kind: .leave, groupCallId: mesh.groupCallId))
        if iAmLastOut, let rosterBefore {
            let now = UInt64(Date().timeIntervalSince1970)
            await postGroupCallNote(
                group: group,
                note: GroupCallNote(kind: .end, groupCallId: mesh.groupCallId),
                participantCount: UInt64(rosterBefore.peakParticipants),
                durationSeconds: now > rosterBefore.startedAt ? now - rosterBefore.startedAt : 0)
        }
        await refreshGroupCallNotes()
    }

    /// Starter only: ends the call for everyone — ends my pairs
    /// and posts the ended note; the fold then tears down every
    /// other participant's side and leaves the summary line.
    public func endGroupCallForEveryone() async {
        guard let groupId = groupCallGroupId, let mesh = groupCallMesh,
              let group = host?.messages.groups.first(where: { $0.group_id == groupId }) else { return }
        guard groupCallIAmStarter else {
            errorMessage = "Only the person who started this call can end it for everyone."
            return
        }
        for pairId in mesh.pairCallIds {
            if let peer = mesh.peerByPair[pairId] {
                await sendGroupPairSignal(kind: "end", pairCallId: pairId, peerHex: peer)
            }
        }
        let roster = liveGroupCall(for: group.group_id)
        let now = UInt64(Date().timeIntervalSince1970)
        teardownGroupCallLocally()
        await postGroupCallNote(
            group: group,
            note: GroupCallNote(kind: .end, groupCallId: mesh.groupCallId),
            participantCount: UInt64(roster?.peakParticipants ?? 0),
            durationSeconds: roster.map { now > $0.startedAt ? now - $0.startedAt : 0 } ?? 0)
        await refreshGroupCallNotes()
    }

    /// Posts one group-call note as a signed 173 record
    /// (TWGCALL, actor device key, carried in the clear)
    /// — the design the server and the Android app speak,
    /// so every phone folds the same roster.
    @discardableResult
    private func postGroupCallNote(
        group: NodeGroup, note: GroupCallNote,
        participantCount: UInt64 = 0, durationSeconds: UInt64 = 0
    ) async -> Bool {
        await request { client in
            let identity = try activeIdentity()
            let bytes = try GroupCallNoteRecords.buildEnvelope(
                groupId: try TinyWebHex.decode(group.group_id),
                groupCallId: try TinyWebHex.decode(note.groupCallId),
                kind: note.kind,
                participantCount: participantCount,
                durationSeconds: durationSeconds,
                media: note.media,
                identity: identity)
            try await client.submitContent(bytes)
        }
    }

    /// Closes every pair engine and clears my group-call state.
    /// Posts nothing; callers post their leave/end note.
    func teardownGroupCallLocally() {
        // End the mesh's CallKit call too (only when the bound
        // call is this group call — never a 1:1 call's).
        if let mesh = groupCallMesh, voIPPushManager?.reportedCallIdHex == mesh.groupCallId {
            voIPPushManager?.endReportedCall(reason: "group call ended")
        }
        for engine in groupCallEngines.values { engine.close() }
        groupCallEngines = [:]
        // Engines released their leases on close; release the
        // preview lease too (capturer stops at last release).
        groupSharedVideo?.release()
        groupSharedVideo = nil
        groupCallPeerDeviceHex = [:]
        groupCallQueuedCandidates = [:]
        groupCallRemoteTracks = [:]
        groupCallMesh = nil
        groupCallGroupId = nil
    }

    /// Sends one pair signal through the existing signed 1:1
    /// signal path, addressed to the peer's known device (or
    /// their first household device when not yet known).
    private func sendGroupPairSignal(
        kind: String, pairCallId: String, peerHex: String,
        fingerprint: String = "", payload: String = ""
    ) async {
        guard let callId = try? TinyWebHex.decode(pairCallId),
              let toMember = try? TinyWebHex.decode(peerHex) else { return }
        let deviceHex: String?
        if let known = groupCallPeerDeviceHex[pairCallId] {
            deviceHex = known
        } else {
            deviceHex = await devices(forMemberHex: peerHex).first
        }
        guard let deviceHex, let toDevice = try? TinyWebHex.decode(deviceHex) else { return }
        groupCallPeerDeviceHex[pairCallId] = deviceHex
        await sendSignal(kind: kind, callId: callId, toMember: toMember, toDevice: toDevice, fingerprint: fingerprint, payload: payload)
    }

    /// Creates the engine for one pair and, when I am the
    /// offerer, makes the offer and sends the pair invite. The
    /// answerer side is driven by the incoming invite instead.
    private func connectGroupPair(pairCallId: String, peerHex: String) async {
        guard groupCallMesh != nil, groupCallEngines[pairCallId] == nil else { return }
        let iceServers = await relayIceServers()
        guard groupCallMesh != nil else { return }
        let engine = makeGroupEngine(pairCallId: pairCallId, peerHex: peerHex)
        groupCallEngines[pairCallId] = engine
        if groupCallMedia == .video, groupSharedVideo == nil {
            groupSharedVideo = SharedLocalVideo()
        }
        engine.prepare(
            wantsVideo: groupCallMedia == .video, iceServers: iceServers,
            sharedVideo: groupCallMedia == .video ? groupSharedVideo : nil)
        if groupCallMesh?.myHex != nil,
           GroupCallPairing.isOfferer(myHex: groupCallMesh!.myHex, peerHex: peerHex) {
            do {
                let offer = try await engine.makeOffer()
                guard !offer.sdp.isEmpty, !offer.fingerprint.isEmpty else { throw CallEngineError.noDescription }
                await sendGroupPairSignal(kind: "invite", pairCallId: pairCallId, peerHex: peerHex, fingerprint: offer.fingerprint, payload: offer.sdp)
            } catch {
                Logger.calls.error("Group pair \(String(pairCallId.prefix(8)), privacy: .public) offer failed: \(error.localizedDescription, privacy: .public)")
                markGroupPair(pairCallId: pairCallId, state: .failed)
            }
        }
    }

    private func markGroupPair(pairCallId: String, state: GroupPairState) {
        guard var mesh = groupCallMesh else { return }
        mesh.setPairState(pairCallId: pairCallId, state: state)
        groupCallMesh = mesh
    }

    private func makeGroupEngine(pairCallId: String, peerHex: String) -> CallEngine {
        let engine = CallEngine()
        engine.onLocalCandidate = { [weak self] json in
            Task { @MainActor in
                guard let self else { return }
                await self.sendGroupPairSignal(kind: "candidate", pairCallId: pairCallId, peerHex: peerHex, payload: json)
            }
        }
        engine.onRemoteVideoTrack = { [weak self] track in
            Task { @MainActor in
                guard let self else { return }
                if let track { self.groupCallRemoteTracks[peerHex] = track }
                else { self.groupCallRemoteTracks.removeValue(forKey: peerHex) }
                self.objectWillChange.send()
            }
        }
        engine.onConnectionState = { [weak self] state in
            Task { @MainActor in
                guard let self, self.groupCallMesh != nil else { return }
                switch state {
                case .connected: self.markGroupPair(pairCallId: pairCallId, state: .connected)
                case .disconnected: self.markGroupPair(pairCallId: pairCallId, state: .reconnecting)
                case .failed:
                    // One pair dropping never ends the call.
                    self.markGroupPair(pairCallId: pairCallId, state: .failed)
                case .closed: self.markGroupPair(pairCallId: pairCallId, state: .ended)
                case .connecting: break
                }
            }
        }
        return engine
    }

    /// Local video track for the grid's self tile: the shared
    /// camera's stable preview track (H18), never an arbitrary
    /// pair engine's track.
    public var groupCallLocalVideoTrack: RTCVideoTrack? {
        groupSharedVideo?.previewTrack
            ?? groupCallEngines.values.first?.localVideoTrackForPreview
    }

    /// Routes one signal to the group mesh. Returns true when
    /// the signal belongs to a group pair (handled or knowingly
    /// swallowed), false when the 1:1 path should see it.
    public func handleGroupCallSignal(_ signal: NodeCallSignal) async -> Bool {
        // Known group pair? Check my active mesh first, then the
        // pair indexes of every live roster I have folded.
        var knownGroupCallId: String?
        if let mesh = groupCallMesh, mesh.pairStates[signal.call_id] != nil {
            knownGroupCallId = mesh.groupCallId
        } else {
            for rosters in groupCallRostersByGroup.values {
                for roster in rosters where roster.isLive {
                    if GroupCallPairing.pairIndex(roster: roster)[signal.call_id] != nil {
                        knownGroupCallId = roster.groupCallId
                    }
                }
            }
        }
        guard knownGroupCallId != nil else { return false }
        guard let mesh = groupCallMesh, mesh.pairStates[signal.call_id] != nil,
              let peerHex = mesh.peerByPair[signal.call_id] else {
            // A pair signal for a call I am not in: swallow it —
            // group calls never ring and never busy-decline.
            return true
        }
        // Every member can work a pair's id out from the call's notes, so
        // the id alone doesn't make someone the other half of it.
        guard signal.from_member_pubkey.lowercased() == peerHex.lowercased() else {
            Logger.calls.error("Group pair \(String(signal.call_id.prefix(8)), privacy: .public) \(signal.kind, privacy: .public) from someone else was dropped")
            return true
        }
        let pairId = signal.call_id
        groupCallPeerDeviceHex[pairId] = signal.from_device_pubkey
        switch signal.kind {
        case "invite", "restart":
            guard !signal.payload.isEmpty,
                  Calls.fingerprintMatchesSDP(signal.media_fingerprint, sdp: signal.payload) else {
                Logger.calls.error("Group pair \(String(pairId.prefix(8)), privacy: .public) offer failed fingerprint verification and was dropped")
                return true
            }
            if groupCallEngines[pairId] == nil {
                await connectGroupPair(pairCallId: pairId, peerHex: peerHex)
            }
            guard let engine = groupCallEngines[pairId] else { return true }
            do {
                try await engine.setRemoteOffer(signal.payload)
                let answer = try await engine.makeAnswer()
                guard !answer.sdp.isEmpty else { throw CallEngineError.noDescription }
                await sendGroupPairSignal(kind: "accept", pairCallId: pairId, peerHex: peerHex, fingerprint: answer.fingerprint, payload: answer.sdp)
                for candidate in groupCallQueuedCandidates.removeValue(forKey: pairId) ?? [] {
                    await engine.addCandidate(json: candidate)
                }
            } catch {
                Logger.calls.error("Group pair \(String(pairId.prefix(8)), privacy: .public) answer failed: \(error.localizedDescription, privacy: .public)")
                markGroupPair(pairCallId: pairId, state: .failed)
            }
        case "accept":
            guard !signal.payload.isEmpty,
                  Calls.fingerprintMatchesSDP(signal.media_fingerprint, sdp: signal.payload) else {
                Logger.calls.error("Group pair \(String(pairId.prefix(8)), privacy: .public) answer failed fingerprint verification and was dropped")
                return true
            }
            guard let engine = groupCallEngines[pairId] else { return true }
            do {
                try await engine.setRemoteAnswer(signal.payload)
                for candidate in groupCallQueuedCandidates.removeValue(forKey: pairId) ?? [] {
                    await engine.addCandidate(json: candidate)
                }
            } catch {
                Logger.calls.error("Group pair \(String(pairId.prefix(8)), privacy: .public) remote answer failed: \(error.localizedDescription, privacy: .public)")
                markGroupPair(pairCallId: pairId, state: .failed)
            }
        case "candidate":
            guard !signal.payload.isEmpty else { return true }
            if let engine = groupCallEngines[pairId] {
                await engine.addCandidate(json: signal.payload)
            } else {
                groupCallQueuedCandidates[pairId, default: []].append(signal.payload)
            }
        case "decline", "end":
            // Only this pair ends; the call goes on without them.
            groupCallEngines[pairId]?.close()
            groupCallEngines.removeValue(forKey: pairId)
            groupCallRemoteTracks.removeValue(forKey: peerHex)
            markGroupPair(pairCallId: pairId, state: .ended)
        default:
            break
        }
        return true
    }

    /// Group-call mute/camera, applied to every pair engine so
    /// audio is never degraded per pair to save video.
    public func toggleGroupMute() {
        isMuted.toggle()
        for engine in groupCallEngines.values { engine.setMuted(isMuted) }
    }

    public func toggleGroupCamera() {
        isCameraOn.toggle()
        for engine in groupCallEngines.values { engine.setCameraEnabled(isCameraOn) }
    }

    public func flipGroupCamera() {
        // Flip the one shared camera once — looping the pair
        // engines would flip it once per pair.
        if let groupSharedVideo {
            groupSharedVideo.flipCamera()
        } else {
            for engine in groupCallEngines.values { engine.flipCamera() }
        }
    }

    /// The end signals of every pair whose device is known.
    func leaveEnds(client: TinyWebClient, identity: TinyWebIdentity) -> [CallLeaveEnd] {
        guard let mesh = groupCallMesh else { return [] }
        return mesh.pairCallIds.compactMap { pairId -> CallLeaveEnd? in
            guard let peer = mesh.peerByPair[pairId],
                  let deviceHex = groupCallPeerDeviceHex[pairId]
                    ?? host?.knownDevices(forMemberHex: peer).first,
                  let callId = try? TinyWebHex.decode(pairId),
                  let toMember = try? TinyWebHex.decode(peer),
                  let toDevice = try? TinyWebHex.decode(deviceHex) else { return nil }
            return CallLeaveEnd(
                client: client, identity: identity, callId: callId,
                toMember: toMember, toDevice: toDevice)
        }
    }
}

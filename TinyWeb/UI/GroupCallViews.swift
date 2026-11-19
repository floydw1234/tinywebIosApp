import SwiftUI
import WebRTC

/// Banner for one group: "Group call going on — Join" while a
/// call stands, a plain full note at the cap, or Start buttons
/// when no call is live. Group calls never ring, so this banner
/// (in the room and in the living room) is how people find one.
struct GroupCallBanner: View {
    @ObservedObject var model: AppModel
    let group: NodeGroup

    var body: some View {
        if model.isInGroupCall, model.groupCallGroupId == group.group_id {
            // Already in it: the in-call grid is the surface.
            EmptyView()
        } else if let roster = model.liveGroupCall(for: group.group_id) {
            HStack(spacing: 10) {
                Image(systemName: "person.3.fill").foregroundStyle(.green)
                VStack(alignment: .leading, spacing: 2) {
                    Text(GroupCallRoster.liveBannerText).font(.subheadline).bold()
                    Text("\(roster.participants.count) in the call")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if roster.isFull {
                    Text("Full")
                        .font(.subheadline).bold().foregroundStyle(.secondary)
                } else {
                    Button("Join") { Task { await model.joinGroupCall(group: group) } }
                        .buttonStyle(.glassProminent)
                        .accessibilityIdentifier("groupcall.join.\(group.group_id)")
                }
            }
            .padding(12)
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16))
            .padding(.horizontal)
            .padding(.top, 8)
            if roster.isFull {
                Text(GroupCallRoster.fullMessage)
                    .font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal)
                    .accessibilityIdentifier("groupcall.full.\(group.group_id)")
            }
        } else {
            HStack(spacing: 10) {
                Button {
                    Task { await model.startGroupCall(group: group, media: .voice) }
                } label: {
                    Label("Group voice", systemImage: "phone")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glass)
                .disabled(model.callPhase.isActive)
                .accessibilityIdentifier("groupcall.startVoice.\(group.group_id)")
                Button {
                    Task { await model.startGroupCall(group: group, media: .video) }
                } label: {
                    Label("Group video", systemImage: "video")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glass)
                .disabled(model.callPhase.isActive)
                .accessibilityIdentifier("groupcall.startVideo.\(group.group_id)")
            }
            .padding(.horizontal)
            .padding(.top, 8)
        }
    }
}

/// How one group-call note reads in the thread. Start/join/leave
/// are plain lines; the ended note is the summary the room keeps.
struct GroupCallNoteRow: View {
    let note: GroupCallNote
    let senderName: String
    let summaryLine: String?

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "phone.fill")
                .font(.caption).foregroundStyle(.secondary)
            Text(label)
                .font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 4)
        .accessibilityIdentifier("groupcall.note.\(note.kind.rawValue).\(note.groupCallId)")
    }

    private var label: String {
        switch note.kind {
        case .start: return "\(senderName) started a group call"
        case .join: return "\(senderName) joined the group call"
        case .leave: return "\(senderName) left the group call"
        case .end: return summaryLine ?? "Group call ended"
        }
    }
}

/// Full-screen group-call surface: a grid of video tiles with
/// names, plus mute / camera / leave controls in the existing
/// call UI pattern. Audio is never degraded to save video: mute
/// and camera apply to every pair engine at once.
struct GroupCallOverlayView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        if model.isInGroupCall && !model.groupCallMinimized {
            ZStack {
                AppBackground()
                VStack(spacing: 12) {
                    HStack {
                        Text("Group call")
                            .font(.headline)
                        Spacer()
                        Button("Hide") { model.groupCallMinimized = true }
                            .buttonStyle(.glass)
                            .accessibilityIdentifier("groupcall.control.hide")
                    }
                    .padding(.top, 12)
                    .padding(.horizontal)
                    tileGrid
                    Spacer()
                    controls
                }
            }
        }
    }

    private var tileGrid: some View {
        let tiles = model.groupCallTiles
        let columns = Array(
            repeating: GridItem(.flexible(), spacing: 8),
            count: GroupCallTile.columnCount(tileCount: tiles.count))
        return LazyVGrid(columns: columns, spacing: 8) {
            ForEach(tiles) { tile in
                ZStack(alignment: .bottomLeading) {
                    if model.groupCallMedia == .video,
                       let track = tile.isMe
                        ? model.groupCallLocalVideoTrack
                        : model.groupCallRemoteTracks[tile.memberHex] {
                        RTCVideoViewWrapper(track: track)
                    } else {
                        Color.secondary.opacity(0.25)
                        Image(systemName: "person.crop.circle.fill")
                            .font(.system(size: 44)).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    Text(tile.isMe ? "You" : tile.name)
                        .font(.caption).bold()
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .glassEffect(.regular, in: Capsule())
                        .padding(6)
                    if !tile.isConnected && !tile.isMe {
                        Text("Connecting…")
                            .font(.caption2).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                .frame(height: 180)
                .clipShape(RoundedRectangle(cornerRadius: 16))
                .clipped()
                .accessibilityIdentifier("groupcall.tile.\(tile.memberHex)")
            }
        }
        .padding(.horizontal)
    }

    private var controls: some View {
        HStack(spacing: 10) {
            Button { model.toggleGroupMute() } label: {
                Label("Mute", systemImage: model.isMuted ? "mic.slash.fill" : "mic.fill")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.glass)
            .accessibilityIdentifier("groupcall.control.mute")
            if model.groupCallMedia == .video {
                Button { model.toggleGroupCamera() } label: {
                    Label("Camera", systemImage: model.isCameraOn ? "video.fill" : "video.slash.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glass)
                .accessibilityIdentifier("groupcall.control.camera")
                Button { model.flipGroupCamera() } label: {
                    Label("Flip", systemImage: "camera.rotate.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glass)
                .accessibilityIdentifier("groupcall.control.flip")
            }
            Button {
                Task { await model.leaveGroupCall() }
            } label: {
                Label("Leave", systemImage: "phone.down.fill")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.glassProminent)
            .tint(.red)
            .accessibilityIdentifier("groupcall.control.leave")
            if model.groupCallIAmStarter {
                Button {
                    Task { await model.endGroupCallForEveryone() }
                } label: {
                    Label("End", systemImage: "phone.down.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glass)
                .accessibilityIdentifier("groupcall.control.end")
            }
        }
        .padding(.horizontal)
        .padding(.bottom, 12)
    }
}

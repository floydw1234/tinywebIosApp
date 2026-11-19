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
            if let last = model.groupCallRostersByGroup[group.group_id]?.last,
               !last.isLive {
                // The room keeps the last call's summary.
                Text(last.summaryLine(now: last.endedAt ?? last.startedAt))
                    .font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.horizontal)
                    .padding(.top, 4)
                    .accessibilityIdentifier("groupcall.summary.\(group.group_id)")
            }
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

/// One group-call control, described as data so the bar's
/// shape (short single-line titles, Leave destructive) is
/// testable without rendering the view — the same pattern
/// as the 1-to-1 bar's CallControlItem.
struct GroupCallControlItem: Identifiable, Equatable {
    enum Kind: String, Equatable {
        case mute, camera, flip, leave
    }

    let kind: Kind
    let title: String
    let systemImage: String
    let isDestructive: Bool

    var id: String { kind.rawValue }
}

/// The group-call control bar's contents: mute always,
/// camera and flip on video calls, Leave last and
/// destructive. The starter's End-for-everyone is a
/// separate action above the bar, not a second red
/// button inside it.
enum GroupCallControls {
    static func items(
        isMuted: Bool, isCameraOn: Bool, media: CallMedia
    ) -> [GroupCallControlItem] {
        var items: [GroupCallControlItem] = [
            GroupCallControlItem(
                kind: .mute, title: "Mute",
                systemImage: isMuted ? "mic.slash.fill" : "mic.fill",
                isDestructive: false
            ),
        ]
        if media == .video {
            items.append(GroupCallControlItem(
                kind: .camera, title: "Camera",
                systemImage: isCameraOn ? "video.fill" : "video.slash.fill",
                isDestructive: false
            ))
            items.append(GroupCallControlItem(
                kind: .flip, title: "Flip",
                systemImage: "camera.rotate.fill",
                isDestructive: false
            ))
        }
        items.append(GroupCallControlItem(
            kind: .leave, title: "Leave",
            systemImage: "phone.down.fill",
            isDestructive: true
        ))
        return items
    }
}

/// Dedicated full-screen group-call surface — the same
/// pattern as the 1-to-1 call screen: opaque black
/// full-bleed, the group's name and headcount in a dark
/// header panel, tiles filling the middle, and ONE
/// control bar of fixed-size round buttons at the
/// bottom. Nothing of the room underneath shows through.
/// Hide minimizes without leaving (the lobby bar in the
/// game room takes over from there).
struct GroupCallOverlayView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        if model.isInGroupCall && !model.groupCallMinimized {
            ZStack {
                Color.black.ignoresSafeArea()
                VStack(spacing: 12) {
                    header
                    tileGrid
                    if model.groupCallIAmStarter {
                        endForEveryone
                    }
                    controls
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private var title: String {
        if let groupId = model.groupCallGroupId,
           let group = model.groups.first(where: { $0.group_id == groupId }) {
            return group.name
        }
        return "Group call"
    }

    /// Group name and headcount at the top, Hide as a
    /// round button on the right — same dark panel as the
    /// 1-to-1 call header.
    private var header: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.title3).bold().foregroundStyle(.white)
                    .lineLimit(1)
                Text("\(model.groupCallTiles.count) in the call")
                    .font(.subheadline).foregroundStyle(.white.opacity(0.75))
            }
            Spacer()
            Button { model.groupCallMinimized = true } label: {
                ZStack {
                    Circle().fill(Color.white.opacity(0.22))
                    Image(systemName: "chevron.down")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(.white)
                }
                .frame(width: 44, height: 44)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("groupcall.control.hide")
            .accessibilityLabel("Hide")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Color.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 16))
        .padding(.top, 12)
        .padding(.horizontal, 16)
    }

    /// Tiles fill whatever height the screen leaves
    /// between the header and the control bar.
    private var tileGrid: some View {
        let tiles = model.groupCallTiles
        let columns = GroupCallTile.columnCount(tileCount: tiles.count)
        return GeometryReader { geo in
            let rows = max(1, Int(ceil(Double(max(1, tiles.count)) / Double(columns))))
            let spacing: CGFloat = 8
            let tileHeight = max(
                120, (geo.size.height - spacing * CGFloat(rows - 1)) / CGFloat(rows))
            LazyVGrid(
                columns: Array(
                    repeating: GridItem(.flexible(), spacing: spacing),
                    count: columns),
                spacing: spacing
            ) {
                ForEach(tiles) { tile in
                    tileView(tile, height: tileHeight)
                }
            }
        }
        .padding(.horizontal, 16)
    }

    private func tileView(_ tile: GroupCallTile, height: CGFloat) -> some View {
        ZStack(alignment: .bottomLeading) {
            RoundedRectangle(cornerRadius: 16)
                .fill(Color.white.opacity(0.08))
            if model.groupCallMedia == .video,
               let track = tile.isMe
                ? model.groupCallLocalVideoTrack
                : model.groupCallRemoteTracks[tile.memberHex] {
                RTCVideoViewWrapper(track: track)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                Text(tile.isMe ? "You" : tile.name)
                    .font(.caption).bold().foregroundStyle(.white)
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(Color.black.opacity(0.55), in: Capsule())
                    .padding(6)
            } else {
                VStack(spacing: 8) {
                    Image(systemName: "person.crop.circle.fill")
                        .font(.system(size: 52))
                        .foregroundStyle(.white.opacity(0.9))
                    Text(tile.isMe ? "You" : tile.name)
                        .font(.subheadline).bold().foregroundStyle(.white)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(height: height)
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .clipped()
        .overlay {
            if !tile.isConnected && !tile.isMe {
                Text("Connecting\u{2026}")
                    .font(.caption).bold().foregroundStyle(.white)
                    .padding(.horizontal, 10).padding(.vertical, 4)
                    .background(Color.orange, in: Capsule())
            }
        }
        .accessibilityIdentifier("groupcall.tile.\(tile.memberHex)")
    }

    /// The starter's separate action, above the bar.
    private var endForEveryone: some View {
        Button {
            Task { await model.endGroupCallForEveryone() }
        } label: {
            Text("End call for everyone")
                .font(.subheadline).bold().foregroundStyle(.red)
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(Color.white.opacity(0.14), in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("groupcall.control.end")
    }

    /// The one control bar, shaped exactly like the
    /// 1-to-1 bar: fixed-size round buttons in a dark
    /// panel, sized so the row always fits.
    private var controls: some View {
        let items = GroupCallControls.items(
            isMuted: model.isMuted,
            isCameraOn: model.isCameraOn,
            media: model.groupCallMedia
        )
        let size = CallControls.buttonSize(
            forContainerWidth: 375, count: items.count
        )
        return HStack(spacing: CallControls.interButtonSpacing) {
            ForEach(items) { item in
                controlButton(item: item, size: size)
            }
        }
        .padding(.horizontal, CallControls.panelHorizontalPadding)
        .padding(.vertical, 10)
        .background(Color(white: 0.14), in: RoundedRectangle(cornerRadius: 24))
        .padding(.horizontal, CallControls.screenHorizontalInset)
        .padding(.bottom, 12)
    }

    private func controlButton(item: GroupCallControlItem, size: CGFloat) -> some View {
        Button { perform(item.kind) } label: {
            ZStack {
                Circle().fill(
                    item.isDestructive ? Color.red : Color.white.opacity(0.22)
                )
                VStack(spacing: 2) {
                    Image(systemName: item.systemImage)
                        .font(.system(size: 20, weight: .semibold))
                    Text(item.title)
                        .font(.system(size: 10, weight: .medium))
                        .lineLimit(1)
                }
                .foregroundStyle(.white)
            }
            .frame(width: size, height: size)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("groupcall.control.\(item.id)")
        .accessibilityLabel(item.title)
    }

    private func perform(_ kind: GroupCallControlItem.Kind) {
        switch kind {
        case .mute: model.toggleGroupMute()
        case .camera: model.toggleGroupCamera()
        case .flip: model.flipGroupCamera()
        case .leave: Task { await model.leaveGroupCall() }
        }
    }
}

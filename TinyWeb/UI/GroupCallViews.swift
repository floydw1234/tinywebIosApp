import SwiftUI
import WebRTC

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
/// Leave last and destructive. Group calls are voice-only
/// (William, Nov 20, 2026) — no camera or flip items,
/// whatever the call's media says. The starter's
/// End-for-everyone is a separate action above the bar,
/// not a second red button inside it.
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
        if model.groupCalls.isInGroupCall && !model.groupCalls.groupCallMinimized {
            ZStack {
                Color.black.ignoresSafeArea()
                VStack(spacing: 12) {
                    header
                    tileGrid
                    if model.groupCalls.groupCallIAmStarter {
                        endForEveryone
                    }
                    controls
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private var title: String {
        if let groupId = model.groupCalls.groupCallGroupId,
           let group = model.messages.groups.first(where: { $0.group_id == groupId }) {
            return NeighborhoodPolicy.title(of: group, isClan: model.isClanFamily)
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
                Text("\(model.groupCalls.groupCallTiles.count) in the call")
                    .font(.subheadline).foregroundStyle(.white.opacity(0.75))
            }
            Spacer()
            Button { model.groupCalls.groupCallMinimized = true } label: {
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
        let tiles = model.groupCalls.groupCallTiles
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
            if model.groupCalls.groupCallMedia == .video,
               let track = tile.isMe
                ? model.groupCalls.groupCallLocalVideoTrack
                : model.groupCalls.groupCallRemoteTracks[tile.memberHex] {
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
            Task { await model.groupCalls.endGroupCallForEveryone() }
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
            isMuted: model.groupCalls.isMuted,
            isCameraOn: model.groupCalls.isCameraOn,
            media: model.groupCalls.groupCallMedia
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
        case .mute: model.groupCalls.toggleGroupMute()
        case .camera: model.groupCalls.toggleGroupCamera()
        case .flip: model.groupCalls.flipGroupCamera()
        case .leave: Task { await model.groupCalls.leaveGroupCall() }
        }
    }
}

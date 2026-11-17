import SwiftUI

/// Messages feature (id `chat`): Direct + Groups conversation list.
struct ChatView: View {
    @ObservedObject var model: AppModel
    @State private var showNewGroup = false

    var body: some View {
        NavigationStack(path: $model.chatPath) {
        ZStack {
            AppBackground()
            VStack(spacing: 0) {
                ErrorBanner(model: model).padding(.top, 8)
                if model.conversations.isEmpty && model.groups.isEmpty {
                    ContentUnavailableView(
                        "No Conversations", systemImage: "bubble.left.and.bubble.right.slash",
                        description: Text("Message someone from People, or create a group.")
                    )
                } else {
                    List {
                        Section("Direct") {
                            ForEach(model.conversations, id: \.partnerPubkeyHex) { summary in
                                NavigationLink(value: ChatDestination.direct(summary.partnerPubkeyHex)) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(model.userName(forPubkeyHex: summary.partnerPubkeyHex))
                                        Text("Encrypted message · \(AppModel.formatTime(summary.lastMessageTimestamp))")
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                        Section("Groups") {
                            ForEach(model.groups, id: \.group_id) { group in
                                NavigationLink(value: ChatDestination.group(group.group_id)) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(group.name)
                                        Text("\(group.members.count) members")
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    }
                    .scrollContentBackground(.hidden)
                }
            }
        }
        .navigationTitle("Messages")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { showNewGroup = true } label: {
                    Label("New group", systemImage: "person.3.badge.plus")
                }
            }
        }
        .sheet(isPresented: $showNewGroup) { NewGroupSheet(model: model) }
        .refreshable { await model.loadConversations(); await model.loadGroups() }
        .task {
            if model.conversations.isEmpty { await model.loadConversations() }
            if model.groups.isEmpty { await model.loadGroups() }
        }
        .navigationDestination(for: ChatDestination.self) { destination in
            switch destination {
            case .direct(let partnerHex):
                DirectThreadView(model: model, partnerHex: partnerHex)
            case .group(let groupId):
                if let group = model.groups.first(where: { $0.group_id == groupId }) {
                    GroupThreadView(model: model, group: group)
                } else {
                    ContentUnavailableView(
                        "Group Unavailable", systemImage: "person.3.slash",
                        description: Text("Pull to refresh the group list.")
                    )
                }
            }
        }
        }
    }
}

struct DirectThreadView: View {
    @ObservedObject var model: AppModel
    let partnerHex: String
    @State private var draft = ""
    @State private var replyState = ComposerReplyState()
    @State private var revealTimestamps = false

    private var textById: [String: String] {
        Dictionary(model.directThread.compactMap { item in item.text.map { (item.id, $0) } }, uniquingKeysWith: { first, _ in first })
    }

    var body: some View {
        VStack(spacing: 0) {
            ErrorBanner(model: model).padding(.top, 8)
            if model.directThread.isEmpty {
                ContentUnavailableView(
                    "No Messages", systemImage: "bubble.left.slash",
                    description: Text("Send the first encrypted message.")
                )
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(spacing: 8) {
                            ForEach(model.directThread) { item in
                                ThreadMessageRow(
                                    text: item.text,
                                    errorText: item.text == nil ? "message could not be decrypted" : nil,
                                    isMine: item.isMine,
                                    timeLabel: AppModel.formatTime(item.message.header.timestamp),
                                    quotedText: item.replyTo.flatMap { textById[$0] },
                                    badges: model.badges(for: item.id),
                                    revealTimestamp: revealTimestamps,
                                    onTapQuoted: {
                                        if let target = item.replyTo {
                                            withAnimation { proxy.scrollTo(target, anchor: .center) }
                                        }
                                    },
                                    onReact: { emoji in
                                        Task { await model.toggleReaction(targetId: item.id, context: partnerHex, emoji: emoji) }
                                    },
                                    onBadgeTap: { emoji in
                                        Task { await model.toggleReaction(targetId: item.id, context: partnerHex, emoji: emoji) }
                                    },
                                    onReply: {
                                        replyState.beginReply(to: item.id, preview: item.text)
                                    }
                                )
                                .id(item.id)
                            }
                        }
                        .padding()
                        .simultaneousGesture(
                            DragGesture(minimumDistance: 20)
                                .onChanged { value in
                                    if value.translation.width < -30 { revealTimestamps = true }
                                }
                                .onEnded { _ in revealTimestamps = false }
                        )
                    }
                    .defaultScrollAnchor(.bottom)
                }
            }
        }
        .background(AppBackground())
        .navigationTitle(model.userName(forPubkeyHex: partnerHex))
        .safeAreaInset(edge: .bottom) {
            ComposeBar(
                draft: $draft,
                replyPreview: replyState.replyPreview,
                onCancelReply: { replyState.cancelReply() }
            ) {
                let text = draft
                let replyTo = replyState.replyToId
                Task {
                    await model.sendDirectMessage(to: partnerHex, text: text, replyTo: replyTo)
                    if model.errorMessage == nil { draft = ""; replyState.clearAfterSend() }
                }
            }
        }
        .refreshable { await model.loadDirectThread(partnerHex: partnerHex) }
        .task { await model.loadDirectThread(partnerHex: partnerHex) }
    }
}

/// One thread row: bubble plus the drag-revealed side timestamp.
/// Long-press picks a tapback; dragging right starts a reply.
struct ThreadMessageRow: View {
    let text: String?
    let errorText: String?
    let isMine: Bool
    let timeLabel: String
    var quotedText: String? = nil
    var badges: [ReactionBadge] = []
    var revealTimestamp: Bool = false
    var onTapQuoted: (() -> Void)? = nil
    var onReact: ((String) -> Void)? = nil
    var onBadgeTap: ((String) -> Void)? = nil
    var onReply: (() -> Void)? = nil
    @GestureState private var dragX: CGFloat = 0

    var body: some View {
        HStack(alignment: .center, spacing: 6) {
            MessageBubble(
                text: text, errorText: errorText, isMine: isMine, timeLabel: timeLabel,
                quotedText: quotedText, badges: badges, showsTime: false,
                onTapQuoted: onTapQuoted, onBadgeTap: onBadgeTap
            )
            if revealTimestamp {
                Text(timeLabel)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .transition(.opacity)
            }
        }
        .offset(x: min(max(dragX, 0), 64))
        .animation(.easeOut(duration: 0.15), value: revealTimestamp)
        .contextMenu {
            ForEach(Reactions.pickerEmojis, id: \.self) { emoji in
                Button(emoji) { onReact?(emoji) }
            }
            Divider()
            Button {
                onReply?()
            } label: {
                Label("Reply", systemImage: "arrowshape.turn.up.left")
            }
        }
        .gesture(
            DragGesture(minimumDistance: 24)
                .updating($dragX) { value, state, _ in
                    state = value.translation.width
                }
                .onEnded { value in
                    if value.translation.width > 60 { onReply?() }
                }
        )
    }
}

struct GroupThreadView: View {
    @ObservedObject var model: AppModel
    let group: NodeGroup
    @State private var draft = ""
    @State private var replyState = ComposerReplyState()
    @State private var revealTimestamps = false

    private var textById: [String: String] {
        Dictionary(model.groupThread.compactMap { item in item.text.map { (item.id, $0) } }, uniquingKeysWith: { first, _ in first })
    }

    var body: some View {
        VStack(spacing: 0) {
            ErrorBanner(model: model).padding(.top, 8)
            if model.groupThread.isEmpty {
                ContentUnavailableView(
                    "No Group Messages", systemImage: "person.3.slash",
                    description: Text("Send the first group message.")
                )
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(spacing: 8) {
                            ForEach(model.groupThread) { item in
                                VStack(alignment: item.isMine ? .trailing : .leading, spacing: 2) {
                                    if !item.isMine {
                                        Text(model.userName(forPubkeyHex: item.senderHex))
                                            .font(.caption2).foregroundStyle(.secondary)
                                    }
                                    ThreadMessageRow(
                                        text: item.text, errorText: item.error,
                                        isMine: item.isMine,
                                        timeLabel: AppModel.formatTime(item.timestamp),
                                        quotedText: item.replyTo.flatMap { textById[$0] },
                                        badges: model.badges(for: item.id),
                                        revealTimestamp: revealTimestamps,
                                        onTapQuoted: {
                                            if let target = item.replyTo {
                                                withAnimation { proxy.scrollTo(target, anchor: .center) }
                                            }
                                        },
                                        onReact: { emoji in
                                            Task { await model.toggleReaction(targetId: item.id, context: group.group_id, emoji: emoji) }
                                        },
                                        onBadgeTap: { emoji in
                                            Task { await model.toggleReaction(targetId: item.id, context: group.group_id, emoji: emoji) }
                                        },
                                        onReply: {
                                            replyState.beginReply(to: item.id, preview: item.text)
                                        }
                                    )
                                }
                                .id(item.id)
                            }
                        }
                        .padding()
                        .simultaneousGesture(
                            DragGesture(minimumDistance: 20)
                                .onChanged { value in
                                    if value.translation.width < -30 { revealTimestamps = true }
                                }
                                .onEnded { _ in revealTimestamps = false }
                        )
                    }
                    .defaultScrollAnchor(.bottom)
                }
            }
        }
        .background(AppBackground())
        .navigationTitle(group.name)
        .safeAreaInset(edge: .bottom) {
            ComposeBar(
                draft: $draft,
                replyPreview: replyState.replyPreview,
                onCancelReply: { replyState.cancelReply() }
            ) {
                let text = draft
                let replyTo = replyState.replyToId
                Task {
                    // On "group keys rotated" errorMessage is set and
                    // the draft is kept so the user presses Send again.
                    await model.sendGroupMessage(group: group, text: text, replyTo: replyTo)
                    if model.errorMessage == nil { draft = ""; replyState.clearAfterSend() }
                }
            }
        }
        .refreshable { await model.loadGroupThread(group: group) }
        .task { await model.loadGroupThread(group: group) }
    }
}

struct NewGroupSheet: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var selected: Set<String> = []

    private var candidates: [NodeUser] {
        model.users.filter { $0.pubkey != model.myPubkeyHex }
    }
    private var canCreate: Bool {
        !name.trimmingCharacters(in: .whitespaces).isEmpty && !selected.isEmpty
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Name") {
                    TextField("Group name", text: $name)
                }
                Section("Members") {
                    if candidates.isEmpty {
                        Text("No other people yet.").foregroundStyle(.secondary)
                    }
                    ForEach(candidates, id: \.pubkey) { user in
                        Button {
                            if selected.contains(user.pubkey) {
                                selected.remove(user.pubkey)
                            } else { selected.insert(user.pubkey) }
                        } label: {
                            HStack {
                                Text(user.username).foregroundStyle(.primary)
                                Spacer()
                                if selected.contains(user.pubkey) {
                                    Image(systemName: "checkmark.circle.fill")
                                }
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
                if let error = model.errorMessage {
                    Text(error).font(.footnote).foregroundStyle(.red)
                }
            }
            .navigationTitle("New Group")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Create") {
                        Task {
                            await model.createGroup(name: name, memberPubkeys: Array(selected))
                            if model.errorMessage == nil { dismiss() }
                        }
                    }
                    .disabled(!canCreate)
                }
            }
        }
    }
}

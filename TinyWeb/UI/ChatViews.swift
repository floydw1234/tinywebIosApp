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

    var body: some View {
        VStack(spacing: 0) {
            ErrorBanner(model: model).padding(.top, 8)
            if model.directThread.isEmpty {
                ContentUnavailableView(
                    "No Messages", systemImage: "bubble.left.slash",
                    description: Text("Send the first encrypted message.")
                )
            } else {
                ScrollView {
                    VStack(spacing: 8) {
                        ForEach(Array(model.directThread.enumerated()), id: \.offset) { _, item in
                            MessageBubble(
                                text: item.text,
                                errorText: item.text == nil ? "message could not be decrypted" : nil,
                                isMine: item.isMine,
                                timeLabel: AppModel.formatTime(item.message.header.timestamp)
                            )
                        }
                    }
                    .padding()
                }
                .defaultScrollAnchor(.bottom)
            }
        }
        .background(AppBackground())
        .navigationTitle(model.userName(forPubkeyHex: partnerHex))
        .safeAreaInset(edge: .bottom) {
            ComposeBar(draft: $draft) {
                let text = draft
                Task {
                    await model.sendDirectMessage(to: partnerHex, text: text)
                    if model.errorMessage == nil { draft = "" }
                }
            }
        }
        .refreshable { await model.loadDirectThread(partnerHex: partnerHex) }
        .task { await model.loadDirectThread(partnerHex: partnerHex) }
    }
}

struct GroupThreadView: View {
    @ObservedObject var model: AppModel
    let group: NodeGroup
    @State private var draft = ""

    var body: some View {
        VStack(spacing: 0) {
            ErrorBanner(model: model).padding(.top, 8)
            if model.groupThread.isEmpty {
                ContentUnavailableView(
                    "No Group Messages", systemImage: "person.3.slash",
                    description: Text("Send the first group message.")
                )
            } else {
                ScrollView {
                    VStack(spacing: 8) {
                        ForEach(model.groupThread) { item in
                            VStack(alignment: item.isMine ? .trailing : .leading, spacing: 2) {
                                if !item.isMine {
                                    Text(model.userName(forPubkeyHex: item.senderHex))
                                        .font(.caption2).foregroundStyle(.secondary)
                                }
                                MessageBubble(
                                    text: item.text, errorText: item.error,
                                    isMine: item.isMine,
                                    timeLabel: AppModel.formatTime(item.timestamp)
                                )
                            }
                        }
                    }
                    .padding()
                }
                .defaultScrollAnchor(.bottom)
            }
        }
        .background(AppBackground())
        .navigationTitle(group.name)
        .safeAreaInset(edge: .bottom) {
            ComposeBar(draft: $draft) {
                let text = draft
                Task {
                    // On "group keys rotated" errorMessage is set and
                    // the draft is kept so the user presses Send again.
                    await model.sendGroupMessage(group: group, text: text)
                    if model.errorMessage == nil { draft = "" }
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

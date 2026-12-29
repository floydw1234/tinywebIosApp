import SwiftUI

/// Chats: the family chat, the other groups and every person, one
/// full-width row each.
struct ChatsView: View {
    @ObservedObject var model: AppModel
    @State private var showNewMessage = false

    var body: some View {
        ZStack {
            AppBackground()
            VStack(spacing: 0) {
                ErrorBanner(model: model)
                list
            }
        }
        .navigationTitle(AppTab.chats.title)
        .toolbar {
            if !model.houseLayout.bedrooms.isEmpty {
                ToolbarItem(placement: .primaryAction) {
                    Button { showNewMessage = true } label: {
                        Label("New message", systemImage: "square.and.pencil")
                    }
                }
            }
        }
        .sheet(isPresented: $showNewMessage) { NewMessageSheet(model: model) }
        .onAppear { model.refreshChatLines() }
    }

    private var list: some View {
        List {
            if let banner = model.intercom.houseAnnouncementBanner {
                FamilyAnnouncementBanner(model: model, announcement: banner)
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
            }
            if let helperCaption = model.helperMembershipCaption {
                Text(helperCaption)
                    .font(.subheadline).foregroundStyle(.secondary)
                    .listRowBackground(Color.clear)
            }
            ForEach(model.chatRows) { row in
                NavigationLink(value: row.destination) {
                    ChatRowView(row: row, missedCall: hasMissedCall(row))
                }
                .listRowBackground(Color.clear)
            }
            if !model.isLoading, model.houseLayout.bulletin == nil {
                Text("Your family box sets up the family chat. It will appear here once the box has it ready.")
                    .font(.subheadline).foregroundStyle(.secondary)
                    .listRowBackground(Color.clear)
            }
            NavigationLink(value: HouseDestination.addSomeone) {
                HStack(spacing: 12) {
                    ChatCircle(symbol: "plus", color: .secondary)
                    Text("Add someone").font(.headline)
                }
                .padding(.vertical, 4)
            }
            .listRowBackground(Color.clear)
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .refreshable { await model.refreshAll() }
    }

    private func hasMissedCall(_ row: ChatRow) -> Bool {
        guard case .bedroom(let pubkeyHex) = row.room else { return false }
        return model.missedCalls.hasMissedCall(from: pubkeyHex)
    }
}

/// One chat in the list. The name takes as many lines as it needs and
/// is never cut. At large text everything stands under one another, so
/// the words get the whole width, and the time is left out.
struct ChatRowView: View {
    let row: ChatRow
    var missedCall = false
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        Group {
            if typeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        circle
                        Spacer()
                        RoomBadge(count: row.unread)
                    }
                    words
                }
            } else {
                HStack(alignment: .top, spacing: 12) {
                    circle
                    words
                    VStack(alignment: .trailing, spacing: 2) {
                        if let timestamp = row.timestamp {
                            Text(ChatList.when(timestamp))
                                .font(.caption).foregroundStyle(.secondary)
                                .fixedSize()
                        }
                        RoomBadge(count: row.unread)
                    }
                }
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }

    private var circle: some View {
        row.kind == .person
            ? ChatCircle(name: row.name, id: row.id.storageKey)
            : ChatCircle(symbol: row.kind == .familyChat ? "person.3.fill" : "person.2.fill",
                         color: row.kind == .familyChat ? .accentColor : .indigo)
    }

    private var words: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(row.name)
                .font(.headline)
                .fixedSize(horizontal: false, vertical: true)
            if missedCall {
                Label("Missed call", systemImage: "phone.arrow.down.left")
                    .font(.subheadline).foregroundStyle(.red)
            } else if let preview = row.preview {
                Text(preview)
                    .font(.subheadline)
                    .foregroundStyle(row.unread > 0 ? .primary : .secondary)
                    .lineLimit(2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A round picture for a chat: the person's first letter, always in the
/// same color, or a symbol.
struct ChatCircle: View {
    private var letter: String?
    private var symbol: String?
    private let color: Color
    var size: CGFloat = 44

    init(symbol: String, color: Color, size: CGFloat = 44) {
        self.symbol = symbol
        self.color = color
        self.size = size
    }

    init(name: String, id: String, size: CGFloat = 44) {
        letter = name.first.map { String($0).uppercased() } ?? "?"
        let colors: [Color] = [.blue, .green, .orange, .pink, .purple, .teal]
        color = colors[id.unicodeScalars.reduce(0) { $0 + Int($1.value) } % colors.count]
        self.size = size
    }

    var body: some View {
        Circle()
            .fill(color.gradient)
            .frame(width: size, height: size)
            .overlay {
                Group {
                    if let symbol {
                        Image(systemName: symbol).font(size > 60 ? .title : .subheadline)
                    } else {
                        Text(letter ?? "").font(size > 60 ? .largeTitle : .title3).bold()
                    }
                }
                .foregroundStyle(.white)
                .dynamicTypeSize(...LargeText.insideFixedShape)
            }
            .accessibilityHidden(true)
    }
}

/// Who a new message is for. One person opens the chat with them; more
/// than one makes a group.
struct NewMessageSheet: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var picked: [String] = []
    @State private var name = ""
    @State private var isMaking = false

    private var people: [BedroomDoor] { model.houseLayout.bedrooms }

    private var suggestedName: String {
        ChatList.groupName(for: people.filter { picked.contains($0.pubkeyHex) }.map(\.name))
    }

    var body: some View {
        NavigationStack {
            Form {
                if picked.count > 1 {
                    Section("Name of the group") {
                        TextField(suggestedName, text: $name)
                    }
                }
                Section {
                    ForEach(people) { person in
                        Button { toggle(person.pubkeyHex) } label: { personRow(person) }
                            .buttonStyle(.plain)
                    }
                } header: {
                    Text("Who is it for?")
                } footer: {
                    Text("Pick more than one to make a group.")
                }
                if let error = model.errorMessage {
                    Text(error).font(.footnote).foregroundStyle(.red)
                }
            }
            .navigationTitle("New message")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(picked.count > 1 ? "Make group" : "Next") { goOn() }
                        .disabled(picked.isEmpty || isMaking)
                }
            }
        }
    }

    private func personRow(_ person: BedroomDoor) -> some View {
        let isPicked = picked.contains(person.pubkeyHex)
        return HStack(spacing: 12) {
            ChatCircle(name: person.name, id: person.room.storageKey, size: 36)
            Text(person.name).frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: isPicked ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(isPicked ? Color.accentColor : Color.secondary)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isPicked ? [.isSelected] : [])
    }

    private func toggle(_ pubkeyHex: String) {
        if picked.contains(pubkeyHex) {
            picked.removeAll { $0 == pubkeyHex }
        } else {
            picked.append(pubkeyHex)
        }
    }

    private func goOn() {
        if picked.count == 1 {
            dismiss()
            model.openChat(with: picked[0])
            return
        }
        let typed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        isMaking = true
        model.dismissError()
        Task {
            let made = await model.messages.createGroup(
                name: typed.isEmpty ? suggestedName : typed, memberPubkeys: picked)
            isMaking = false
            // Otherwise the form says why not, with everything still in it.
            guard let made else { return }
            dismiss()
            model.go(to: [.group(made)], in: .chats)
        }
    }
}

/// One person: message and call them, and where they are. Reached by
/// their name on top of the chat.
struct PersonView: View {
    @ObservedObject var model: AppModel
    let pubkeyHex: String

    private var person: BedroomDoor? {
        model.houseLayout.bedrooms.first { $0.pubkeyHex == pubkeyHex }
    }

    private var name: String { person?.name ?? model.userName(forPubkeyHex: pubkeyHex) }

    var body: some View {
        ZStack {
            AppBackground()
            ScrollView {
                VStack(spacing: 14) {
                    ErrorBanner(model: model)
                    ChatCircle(name: name, id: HouseRoomID.bedroom(pubkeyHex).storageKey, size: 96)
                    Text(name)
                        .font(.title).bold()
                        .multilineTextAlignment(.center)
                    // Only what our known activity shows, nothing about
                    // where this person physically is.
                    if let presence = person?.presenceLabel {
                        Text(presence).font(.subheadline).foregroundStyle(.secondary)
                    }
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 10) { buttons }
                        VStack(spacing: 10) { buttons }
                    }
                    PersonLocationCard(model: model, partnerHex: pubkeyHex)
                }
                .padding()
            }
        }
        .navigationBarTitleDisplayMode(.inline)
    }

    @ViewBuilder
    private var buttons: some View {
        action("Message", systemImage: "bubble.left") { model.openChat(with: pubkeyHex) }
        action("Call", systemImage: "phone") {
            Task { await model.calls.startCall(partnerHex: pubkeyHex, media: .voice) }
        }
        .disabled(model.calls.callPhase.isActive)
        action("Video", systemImage: "video") {
            Task { await model.calls.startCall(partnerHex: pubkeyHex, media: .video) }
        }
        .disabled(model.calls.callPhase.isActive)
    }

    private func action(
        _ title: String, systemImage: String, _ press: @escaping () -> Void
    ) -> some View {
        Button(action: press) {
            // Never split a word to keep three equal buttons.
            Label(title, systemImage: systemImage)
                .lineLimit(1).fixedSize()
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.glass)
    }
}

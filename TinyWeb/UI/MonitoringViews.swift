import SwiftUI

/// Parent monitoring (brief A2): read-only browse view, thread
/// view and flagged inbox for one kid member. Only the four
/// `/monitoring/*` GETs are issued; there is no compose box, no
/// reply, no reactions and no edit/delete affordance anywhere.

private func monitoringDate(_ unix: UInt64) -> String {
    Date(timeIntervalSince1970: TimeInterval(unix))
        .formatted(date: .abbreviated, time: .shortened)
}

private func isForbidden(_ error: Error) -> Bool {
    (error as? TinyWebClientError)?.status == 403
}

/// Screen 1 — browse view: header + flagged section pinned at
/// the top + conversation list, with search at Full level.
struct MonitoringMemberView: View {
    @ObservedObject var model: AppModel
    let member: String
    let memberName: String

    @State private var level: MonitoringLevel?
    @State private var chats: [MonitoringChatRow] = []
    @State private var flags: [MonitoringFlag] = []
    @State private var feed: [MonitoringRecord] = []
    @State private var texts: [Int64: String] = [:]
    @State private var previews: [MonitoringChat: String] = [:]
    @State private var notViewable = false
    @State private var loadError: String?
    @State private var query = ""
    @State private var showContentsOffAlert = false

    var body: some View {
        ZStack {
            AppBackground()
            ScrollView {
                VStack(spacing: 16) {
                    header
                    if notViewable {
                        GlassCard {
                            Text("Monitoring isn't on for this member")
                                .font(.subheadline)
                        }
                    } else {
                        flaggedSection
                        conversationSection
                    }
                    if let loadError {
                        Text(loadError).font(.subheadline).foregroundStyle(.red)
                    }
                }
                .padding()
            }
        }
        .navigationTitle(memberName)
        .searchable(text: $query, prompt: "Search messages")
        .alert("Message contents are off at this level.", isPresented: $showContentsOffAlert) {
            Button("OK", role: .cancel) {}
        }
        .task { await load() }
    }

    private var header: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 4) {
                Text("Messages of \(memberName)").font(.title3).bold()
                if let level {
                    Text(level == .full ? "Full access" : "People & times only")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
            }
        }
    }

    private var flaggedSection: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 8) {
                Text("Flagged").font(.headline)
                Text("Flags can miss things and flag innocent things — a flag is worth a look, not a verdict.")
                    .font(.caption).foregroundStyle(.secondary)
                if flags.isEmpty {
                    Text("Nothing flagged.").font(.subheadline).foregroundStyle(.secondary)
                }
                ForEach(flags) { flag in
                    flagRow(flag)
                }
            }
        }
    }

    @ViewBuilder
    private func flagRow(_ flag: MonitoringFlag) -> some View {
        let content = HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 2) {
                Text(flag.categoryDisplayName).font(.subheadline)
                if let sender = flag.senderMember {
                    Text(model.userName(forPubkeyHex: sender))
                        .font(.caption).foregroundStyle(.secondary)
                }
                if level == .full, let record = MonitoringLogic.targetRecord(for: flag, in: feed),
                   let text = texts[record.id] {
                    Text(text).font(.caption).lineLimit(2)
                }
            }
            Spacer()
            Text(monitoringDate(flag.createdAt)).font(.caption).foregroundStyle(.secondary)
        }
        let chat = MonitoringLogic.chat(for: flag, in: feed)
        if level == .full, let chat {
            NavigationLink {
                MonitoringThreadView(
                    model: model, member: member, chat: chat,
                    level: .full, targetMessageId: flag.messageId.stringValue,
                    targetIsJumpable: flag.canJumpToMessage)
            } label: { content }
        } else if level != .full, let chat {
            NavigationLink {
                MonitoringThreadView(
                    model: model, member: member, chat: chat,
                    level: level ?? .recipientsTimes)
            } label: { content }
        } else if level != .full {
            Button { showContentsOffAlert = true } label: { content }
        } else {
            content
        }
    }

    private var searchResults: [MonitoringRecord] {
        MonitoringLogic.search(query: query, in: feed, texts: texts)
    }

    private var conversationSection: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 8) {
                Text("Conversations").font(.headline)
                if !query.trimmingCharacters(in: .whitespaces).isEmpty, level == .full {
                    ForEach(searchResults) { record in
                        let found = VStack(alignment: .leading, spacing: 2) {
                            Text(texts[record.id] ?? "").font(.subheadline).lineLimit(2)
                            Text(monitoringDate(record.timestamp))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        if let chat = record.chat {
                            NavigationLink {
                                MonitoringThreadView(
                                    model: model, member: member, chat: chat,
                                    level: .full, targetRecordId: record.id)
                            } label: { found }
                        } else {
                            found
                        }
                    }
                    if searchResults.isEmpty {
                        Text("No matches.").font(.subheadline).foregroundStyle(.secondary)
                    }
                } else {
                    ForEach(chats) { row in
                        NavigationLink {
                            MonitoringThreadView(
                                model: model, member: member, chat: row.chat,
                                level: level ?? .recipientsTimes)
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(row.people
                                        .map { model.memberName($0) ?? "Someone in another family" }
                                        .joined(separator: ", "))
                                        .font(.subheadline)
                                    if level == .full, let preview = previews[row.chat] {
                                        Text(preview).font(.caption).lineLimit(1)
                                    }
                                }
                                Spacer()
                                Text(monitoringDate(row.lastActivity))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
        }
    }

    private func load() async {
        do {
            let reply = try await model.people.monitoringConversations(member: member)
            level = reply.level
            chats = reply.chats
        } catch {
            if isForbidden(error) { notViewable = true; return }
            loadError = FriendlyError.message(for: error); return
        }
        if let flagsReply = try? await model.people.monitoringFlags(member: member) {
            flags = flagsReply.flags
        } else {
            // Flags 403 at the same gate reads as not viewable.
            notViewable = true; return
        }
        guard level == .full else { return }
        if let feedReply = try? await model.people.monitoringMessages(member: member) {
            feed = feedReply.messages
            var decoded: [Int64: String] = [:]
            for record in feed {
                if let text = model.people.decryptMonitoringText(record) {
                    decoded[record.id] = text
                }
            }
            texts = decoded
            previews = MonitoringLogic.newestRecordByChat(in: feed).compactMapValues { decoded[$0.id] }
        }
    }
}

/// Thread view: read-only records from `/monitoring/thread`,
/// paging older with `before` as the user scrolls up. At
/// metadata level it never calls thread and shows the
/// contents-off empty state directly.
struct MonitoringThreadView: View {
    @ObservedObject var model: AppModel
    let member: String
    let chat: MonitoringChat
    let level: MonitoringLevel
    var targetMessageId: String? = nil
    var targetRecordId: Int64? = nil
    var targetIsJumpable: Bool = true

    @State private var records: [MonitoringRecord] = []
    @State private var reachedStart = false
    @State private var isLoading = false
    @State private var loadError: String?
    @State private var notFoundNote = false
    @State private var highlightedId: Int64?

    var body: some View {
        ZStack {
            AppBackground()
            if level != .full {
                GlassCard {
                    Text("Message contents are off at this level.")
                        .font(.subheadline)
                }
                .padding()
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 10) {
                            if !reachedStart, !records.isEmpty {
                                Button("Load older messages") {
                                    Task { await pageOlder() }
                                }
                                .font(.subheadline)
                            }
                            if notFoundNote {
                                Text("Flagged message not in this thread view")
                                    .font(.caption).foregroundStyle(.orange)
                            }
                            if !targetIsJumpable {
                                Text("This flag can't be matched to a message, so you're at the end of the conversation.")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            ForEach(records) { record in
                                recordRow(record)
                                    .id(record.id)
                                    .background(highlightedId == record.id
                                        ? Color.yellow.opacity(0.3) : Color.clear)
                            }
                        }
                        .padding()
                    }
                    .task {
                        await loadInitial()
                        await locateTarget(proxy: proxy)
                    }
                }
            }
        }
        .navigationTitle("Messages")
    }

    @ViewBuilder
    private func recordRow(_ record: MonitoringRecord) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(model.userName(forPubkeyHex: record.senderMemberPubkey))
                    .font(.caption).bold()
                Text(monitoringDate(record.timestamp))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let text = model.people.decryptMonitoringText(record) {
                Text(text).font(.subheadline)
            } else {
                Text(unopenedNote)
                    .font(.subheadline).foregroundStyle(.secondary).italic()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var unopenedNote: String {
        if case .direct(let with) = chat, model.memberName(with) == nil { return MonitoringLogic.unopenedNeighborNote }
        return MonitoringLogic.unopenedNote
    }

    private func loadInitial() async {
        guard records.isEmpty, !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            let reply = try await model.people.monitoringThread(member: member, chat: chat)
            records = reply.messages
            reachedStart = reply.messages.count < MonitoringLogic.threadPageLimit
        } catch {
            loadError = FriendlyError.message(for: error)
        }
    }

    private func pageOlder() async {
        guard !reachedStart, !isLoading, let oldest = records.map(\.id).min() else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            let reply = try await model.people.monitoringThread(member: member, chat: chat, before: oldest)
            if reply.messages.count < MonitoringLogic.threadPageLimit { reachedStart = true }
            let known = Set(records.map(\.id))
            records = (reply.messages.filter { !known.contains($0.id) } + records)
                .sorted { $0.id < $1.id }
        } catch {
            loadError = FriendlyError.message(for: error)
        }
    }

    /// Scrolls to the flag/search target, paging older until it
    /// is found or the thread start is reached. Never fails
    /// silently: an unfound target lands at the start with a note.
    private func locateTarget(proxy: ScrollViewProxy) async {
        guard targetIsJumpable else { return }
        var targetId = targetRecordId
        if targetId == nil, let targetMessageId {
            while true {
                if let found = records.first(where: { $0.messageId == targetMessageId }) {
                    targetId = found.id; break
                }
                if reachedStart { break }
                await pageOlder()
                if records.isEmpty { break }
            }
        }
        guard let targetId else {
            if targetMessageId != nil || targetRecordId != nil { notFoundNote = true }
            return
        }
        highlightedId = targetId
        withAnimation { proxy.scrollTo(targetId, anchor: .center) }
        try? await Task.sleep(nanoseconds: 2_500_000_000)
        highlightedId = nil
    }
}

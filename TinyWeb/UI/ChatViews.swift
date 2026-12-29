import SwiftUI
import UIKit

/// The name on top of a chat; tapping it shows more about who is in it.
/// Set beside `navigationTitle`, which names the way back.
struct ChatTitle: ToolbarContent {
    let name: String
    let hint: String
    let action: () -> Void

    var body: some ToolbarContent {
        ToolbarItem(placement: .principal) {
            Button(action: action) {
                HStack(spacing: 4) {
                    Text(name)
                        .font(.headline)
                        .lineLimit(3)
                        .minimumScaleFactor(0.4)
                        .multilineTextAlignment(.center)
                        // The bar offers one line's height, which would
                        // cut the name. All of the bar's height lets a
                        // long one wrap and shrink until it fits.
                        .frame(height: 44)
                    Image(systemName: "chevron.right")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
            .buttonStyle(.plain)
            .accessibilityHint(hint)
        }
    }
}

/// Opens a chat at its newest message. The default anchor alone places a
/// chat whose messages are already loaded by a height guessed before their
/// words wrap, so one longer than the screen opened too far up: at large
/// text even a short one. Only the opening is corrected; a scroll ends it.
struct OpensAtNewest: ViewModifier {
    @State private var position = ScrollPosition(idType: String.self)
    @State private var isOpening = true

    func body(content: Content) -> some View {
        content
            .defaultScrollAnchor(.bottom)
            .scrollPosition($position)
            .onScrollGeometryChange(for: CGFloat.self) { geometry in
                geometry.contentSize.height + geometry.contentInsets.bottom
                    - geometry.contentOffset.y - geometry.containerSize.height
            } action: { _, below in
                if isOpening, below > 1 { position.scrollTo(edge: .bottom) }
            }
            .onScrollPhaseChange { _, phase in
                if phase != .idle { isOpening = false }
            }
            .task {
                // Not again when coming back from a screen on top of the chat.
                guard isOpening else { return }
                position.scrollTo(edge: .bottom)
                try? await Task.sleep(for: .seconds(1))
                isOpening = false
            }
    }
}

struct DirectThreadView: View {
    @ObservedObject var model: AppModel
    let partnerHex: String
    @State private var draft = ""
    @State private var atBottom = true
    @State private var replyState = ComposerReplyState()
    @State private var revealTimestamps = false
    @State private var focusedMessageId: String?
    @State private var bubbleFrames: [String: CGRect] = [:]
    @State private var hasOpened = false

    private var thread: [DecodedDirectMessage] { model.messages.directThread(with: partnerHex) }

    private var textById: [String: String] {
        Dictionary(thread.compactMap { item in item.text.map { (item.id, $0) } }, uniquingKeysWith: { first, _ in first })
    }

    var body: some View {
        VStack(spacing: 0) {
            ErrorBanner(model: model).padding(.top, 8)
            MissedCallBanner(model: model, partnerHex: partnerHex)
            if thread.isEmpty {
                ContentUnavailableView(
                    "No Messages Yet", systemImage: "bubble.left",
                    description: Text("Write the first one below.")
                )
            } else {
                GeometryReader { container in
                    let statuses = model.messages.sendStatuses(inChatWith: partnerHex)
                    let texts = textById
                    let older = model.messages.olderMessages(inChatWith: partnerHex)
                    ZStack(alignment: .topLeading) {
                        if focusedMessageId != nil {
                            Color.black.opacity(0.12)
                        }
                        ScrollViewReader { proxy in
                            ScrollView {
                                VStack(spacing: 8) {
                                    if !older.isEmpty {
                                        OlderMessagesRow(load: model.messages.olderLoad) {
                                            Task { await model.messages.loadOlderMessages(withPartner: partnerHex) }
                                        }
                                    }
                                    ForEach(thread) { item in
                                        ThreadMessageRow(
                                            messageId: item.id,
                                            text: item.text,
                                            errorText: item.text == nil ? "message could not be decrypted" : nil,
                                            isMine: item.isMine,
                                            timeLabel: AppModel.formatTime(item.message.header.timestamp),
                                            quotedText: item.replyTo.flatMap { texts[$0] },
                                            badges: model.messages.badges(for: item.id),
                                            revealTimestamp: revealTimestamps,
                                            isFocused: focusedMessageId == item.id,
                                            isDimmed: focusedMessageId != nil && focusedMessageId != item.id,
                                            status: statuses[item.id],
                                            onTryAgain: { model.messages.trySendingAgain(item.id) },
                                            onTapQuoted: {
                                                if let target = item.replyTo {
                                                    withAnimation { proxy.scrollTo(target, anchor: .center) }
                                                }
                                            },
                                            onBadgeTap: { emoji in
                                                Task { await model.messages.toggleReaction(targetId: item.id, context: partnerHex, emoji: emoji) }
                                            },
                                            onReply: {
                                                guard !model.messages.isOnItsWay(item.id) else { return }
                                                replyState.beginReply(to: item.id, preview: item.text)
                                            },
                                            onLongPress: {
                                                guard !model.messages.isOnItsWay(item.id) else { return }
                                                withAnimation(.spring(response: 0.32, dampingFraction: 0.82)) {
                                                    focusedMessageId = item.id
                                                }
                                            }
                                        )
                                        .id(item.id)
                                    }
                                }
                                .padding()
                                .background(ChatPlaceKeeper(rowsOnTop: model.messages.addedOnTop(ofChatWith: partnerHex)))
                                .simultaneousGesture(
                                    DragGesture(minimumDistance: 20)
                                        .onChanged { value in
                                            if value.translation.width < -30 { revealTimestamps = true }
                                        }
                                        .onEnded { _ in revealTimestamps = false }
                                )
                            }
                            .scrollDisabled(focusedMessageId != nil)
                            .modifier(OpensAtNewest())
                            .onScrollGeometryChange(for: Bool.self) { geometry in
                                geometry.contentOffset.y + geometry.containerSize.height >= geometry.contentSize.height - 60
                            } action: { _, nowAtBottom in
                                atBottom = nowAtBottom
                            }
                            .readsOlderMessages(from: older) {
                                await model.messages.loadOlderMessages(withPartner: partnerHex)
                            }
                            .onChange(of: model.messages.rowsAtEnd(ofChatWith: partnerHex)) { _, _ in
                                // Follow the newest message
                                // (William, Nov 20, 2026): pinned
                                // to the bottom, new arrivals keep
                                // you there; your own sends always
                                // land in view.
                                guard let last = thread.last, atBottom || last.isMine else { return }
                                withAnimation { proxy.scrollTo(last.id, anchor: .bottom) }
                            }
                        }
                        if let focusedId = focusedMessageId,
                           let item = thread.first(where: { $0.id == focusedId }),
                           let frame = bubbleFrames[focusedId] {
                            ReactionPickerOverlay(
                                bubbleFrame: frame,
                                containerSize: container.size,
                                isMine: item.isMine,
                                myEmoji: model.messages.myReactionEmoji(for: item.id),
                                canCopy: item.text != nil,
                                onPick: { emoji in
                                    focusedMessageId = nil
                                    Task { await model.messages.toggleReaction(targetId: item.id, context: partnerHex, emoji: emoji) }
                                },
                                onReply: {
                                    focusedMessageId = nil
                                    replyState.beginReply(to: item.id, preview: item.text)
                                },
                                onCopy: {
                                    focusedMessageId = nil
                                    if let text = item.text { UIPasteboard.general.string = text }
                                },
                                onDismiss: { focusedMessageId = nil }
                            )
                            .transition(.opacity)
                            .zIndex(1)
                        }
                    }
                    .coordinateSpace(name: "thread")
                    .onPreferenceChange(BubbleFramePreferenceKey.self) { frames in
                        withAnimation(.easeOut(duration: 0.15)) { bubbleFrames = frames }
                    }
                }
            }
        }
        .background(AppBackground())
        .navigationTitle(model.userName(forPubkeyHex: partnerHex))
        .navigationBarTitleDisplayMode(.inline)
        // The keyboard and the messages need the room.
        .toolbar(.hidden, for: .tabBar)
        .toolbar {
            ChatTitle(name: model.userName(forPubkeyHex: partnerHex), hint: "Call them, or see where they are") {
                model.push(.person(partnerHex))
            }
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    Task { await model.calls.startCall(partnerHex: partnerHex, media: .voice) }
                } label: {
                    Label("Voice call", systemImage: "phone")
                }
                .disabled(model.calls.callPhase.isActive)
                Button {
                    Task { await model.calls.startCall(partnerHex: partnerHex, media: .video) }
                } label: {
                    Label("Video call", systemImage: "video")
                }
                .disabled(model.calls.callPhase.isActive)
            }
        }
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 4) {
                if let note = model.messages.readers(ofChatWith: partnerHex).note(name: { model.memberName($0) }) {
                    Label(note, systemImage: "eye")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 20)
                }
                ComposeBar(
                    draft: $draft,
                    replyPreview: replyState.replyPreview,
                    onCancelReply: { replyState.cancelReply() }
                ) {
                    model.messages.sendDirectMessage(to: partnerHex, text: draft, replyTo: replyState.replyToId)
                    draft = ""
                    replyState.clearAfterSend()
                }
            }
        }
        .onAppear {
            // Not when coming back from a screen on top of the chat.
            guard !hasOpened else { return }
            hasOpened = true
            model.messages.startOver()
        }
        .refreshable { await model.messages.loadDirectThread(partnerHex: partnerHex) }
        .task {
            // Chat auto-refresh (William, Nov 20, 2026):
            // while the thread is on screen, reload every
            // five seconds so new messages just appear -
            // no leaving and coming back.
            await model.messages.loadDirectThread(partnerHex: partnerHex)
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                if Task.isCancelled { break }
                await model.messages.loadDirectThread(partnerHex: partnerHex)
            }
        }
    }
}

/// The pressed bubble's frame in the thread container's coordinate
/// space, under its thread-item id, so the picker can anchor to the
/// pressed bubble where it already sits (no copy is rendered).
struct BubbleFramePreferenceKey: PreferenceKey {
    static var defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue()) { _, new in new }
    }
}

/// iMessage-style picker for one pressed bubble: a dim tap-catcher
/// (tap dismisses), one horizontal glass pill, and a compact
/// glass Reply/Copy menu below. Placement comes from
/// `ReactionPickerLayout` (pill drops below at the top edge).
struct ReactionPickerOverlay: View {
    let bubbleFrame: CGRect
    let containerSize: CGSize
    let isMine: Bool
    var myEmoji: String? = nil
    var canCopy: Bool = true
    var onPick: (String) -> Void
    var onReply: () -> Void
    var onCopy: () -> Void
    var onDismiss: () -> Void

    var body: some View {
        let pill = ReactionPickerLayout.pillFrame(
            bubbleFrame: bubbleFrame, containerSize: containerSize, isMine: isMine)
        let menu = ReactionPickerLayout.menuFrame(
            bubbleFrame: bubbleFrame, containerSize: containerSize, isMine: isMine)
        ZStack(alignment: .topLeading) {
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture { onDismiss() }
            ReactionPill(myEmoji: myEmoji, onPick: onPick)
                .offset(x: pill.minX, y: pill.minY)
                .transition(.scale(scale: 0.85).combined(with: .opacity))
            ReactionActionMenu(canCopy: canCopy, onReply: onReply, onCopy: onCopy)
                .offset(x: menu.minX, y: menu.minY)
                .transition(.scale(scale: 0.9).combined(with: .opacity))
        }
        .frame(width: containerSize.width, height: containerSize.height)
    }
}

/// The six tapbacks in one horizontal glass pill, in picker order.
struct ReactionPill: View {
    var myEmoji: String? = nil
    var onPick: (String) -> Void

    var body: some View {
        HStack(spacing: 4) {
            ForEach(Reactions.pickerEmojis, id: \.self) { emoji in
                Button {
                    onPick(emoji)
                } label: {
                    Text(emoji)
                        .font(.title3)
                        .dynamicTypeSize(...LargeText.insideFixedShape)
                        .frame(width: 38, height: 38)
                        .background(
                            myEmoji == emoji ? Color.secondary.opacity(0.4) : Color.clear,
                            in: Circle()
                        )
                }
                .buttonStyle(.plain)
                .accessibilityLabel("React \(emoji)")
                .accessibilityAddTraits(myEmoji == emoji ? [.isSelected] : [])
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 5)
        .frame(
            width: ReactionPickerLayout.pillSize.width,
            height: ReactionPickerLayout.pillSize.height)
        .glassEffect(.regular, in: Capsule())
        .shadow(color: .black.opacity(0.2), radius: 10, y: 4)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Reactions")
    }
}

/// Compact glass menu below the pressed bubble: Reply, Copy only.
struct ReactionActionMenu: View {
    var canCopy: Bool = true
    var onReply: () -> Void
    var onCopy: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            menuRow("Reply", systemImage: "arrowshape.turn.up.left", action: onReply)
            Divider().padding(.leading, 16)
            menuRow("Copy", systemImage: "doc.on.doc", action: onCopy)
                .disabled(!canCopy)
                .opacity(canCopy ? 1 : 0.4)
        }
        .frame(
            width: ReactionPickerLayout.menuSize.width,
            height: ReactionPickerLayout.menuSize.height)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16))
        .shadow(color: .black.opacity(0.2), radius: 10, y: 4)
    }

    private func menuRow(_ title: String, systemImage: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Text(title)
                Spacer()
                Image(systemName: systemImage)
            }
            .font(.body)
            .dynamicTypeSize(...LargeText.insideFixedShape)
            .foregroundStyle(.primary)
            .padding(.horizontal, 16)
            .frame(maxWidth: .infinity)
            .frame(height: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// One thread row: bubble plus the drag-revealed side timestamp.
/// Long-press focuses the bubble in place (the thread overlay
/// shows the reaction pill); dragging right starts a reply.
struct ThreadMessageRow: View {
    let messageId: String
    let text: String?
    let errorText: String?
    let isMine: Bool
    let timeLabel: String
    var quotedText: String? = nil
    var badges: [ReactionBadge] = []
    var revealTimestamp: Bool = false
    var isFocused: Bool = false
    var isDimmed: Bool = false
    var status: SendStatus? = nil
    var onTryAgain: () -> Void = {}
    var onTapQuoted: (() -> Void)? = nil
    var onBadgeTap: ((String) -> Void)? = nil
    var onReply: (() -> Void)? = nil
    var onLongPress: (() -> Void)? = nil
    @GestureState private var dragX: CGFloat = 0

    var body: some View {
        VStack(alignment: .trailing, spacing: 2) {
            bubble
            if let status { SendStatusLabel(status: status, onTryAgain: onTryAgain) }
        }
        .zIndex(isFocused ? 1 : 0)
    }

    private var bubble: some View {
        HStack(alignment: .center, spacing: 6) {
            MessageBubble(
                text: text, errorText: errorText, isMine: isMine, timeLabel: timeLabel,
                quotedText: quotedText, badges: badges, showsTime: false,
                onTapQuoted: onTapQuoted, onBadgeTap: onBadgeTap
            )
            .background {
                // Only the pressed one: a long chat would tell of every
                // bubble again at each step of a scroll.
                if isFocused {
                    GeometryReader { geometry in
                        Color.clear.preference(
                            key: BubbleFramePreferenceKey.self,
                            value: [messageId: geometry.frame(in: .named("thread"))])
                    }
                }
            }
            .scaleEffect(isFocused ? 1.04 : 1)
            .shadow(
                color: .black.opacity(isFocused ? 0.25 : 0),
                radius: isFocused ? 12 : 0, y: isFocused ? 4 : 0)
            if revealTimestamp {
                Text(timeLabel)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .transition(.opacity)
            }
        }
        .offset(x: min(max(dragX, 0), 64))
        .opacity(isDimmed ? 0.35 : 1)
        .blur(radius: isDimmed ? 1.5 : 0)
        .animation(.easeOut(duration: 0.15), value: revealTimestamp)
        .animation(.spring(response: 0.32, dampingFraction: 0.82), value: isFocused)
        .animation(.easeOut(duration: 0.2), value: isDimmed)
        .onLongPressGesture(minimumDuration: 0.4) {
            onLongPress?()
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
    @State private var atBottom = true
    @State private var replyState = ComposerReplyState()
    @State private var revealTimestamps = false
    @State private var focusedMessageId: String?
    @State private var bubbleFrames: [String: CGRect] = [:]
    @State private var hasOpened = false
    @State private var showGroupMembers = false

    /// Live copy of the group from the refreshed list, so a
    /// membership change made in `GroupMembersView` is reflected
    /// here (member count, and the roster a send encrypts for)
    /// without leaving and reopening the thread.
    private var currentGroup: NodeGroup {
        model.messages.groups.first(where: { $0.group_id == group.group_id }) ?? group
    }

    private var title: String {
        NeighborhoodPolicy.title(of: currentGroup, isClan: model.isClanFamily)
    }

    private var thread: [GroupThreadItem] { model.messages.groupThread(for: group.group_id) }

    private var textById: [String: String] {
        Dictionary(thread.compactMap { item in item.text.map { (item.id, $0) } }, uniquingKeysWith: { first, _ in first })
    }

    /// Summary line for an ended call's note, from its folded
    /// roster; nil while the call still stands.
    private func groupCallSummary(for note: GroupCallNote) -> String? {
        guard let roster = model.groupCalls.groupCallRostersByGroup[group.group_id]?
            .first(where: { $0.groupCallId == note.groupCallId }),
              let endedAt = roster.endedAt else { return nil }
        return roster.summaryLine(now: endedAt)
    }

    var body: some View {
        VStack(spacing: 0) {
            ErrorBanner(model: model).padding(.top, 8)
            // No voice chat here (William, Nov 20, 2026): it lives
            // with the games only.
            if thread.isEmpty {
                switch model.messages.groupThreadLoad(for: group.group_id) {
                case .loading:
                    ProgressView("Loading messages…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                case .failed(let reason):
                    ContentUnavailableView {
                        Label("Messages Couldn't Load", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(reason)
                    } actions: {
                        Button("Try Again") {
                            Task { await model.messages.retryGroupThread(group: currentGroup) }
                        }
                        .buttonStyle(.borderedProminent)
                    }
                case .loaded:
                    ContentUnavailableView(
                        "No Messages Yet", systemImage: "bubble.left.and.bubble.right",
                        description: Text("Write the first one below.")
                    )
                }
            } else {
                GeometryReader { container in
                    let statuses = model.messages.sendStatuses(inGroup: group.group_id)
                    let texts = textById
                    let older = model.messages.olderMessages(inGroup: group.group_id)
                    ZStack(alignment: .topLeading) {
                        if focusedMessageId != nil {
                            Color.black.opacity(0.12)
                        }
                        ScrollViewReader { proxy in
                            ScrollView {
                                VStack(spacing: 8) {
                                    if !older.isEmpty {
                                        OlderMessagesRow(load: model.messages.olderLoad) {
                                            Task { await model.messages.loadOlderMessages(inGroup: group.group_id) }
                                        }
                                    }
                                    ForEach(thread) { item in
                                        Group {
                                        if item.lacksKey {
                                            Text("Messages that this phone has no key for")
                                                .font(.footnote).foregroundStyle(.secondary)
                                                .multilineTextAlignment(.center)
                                                .frame(maxWidth: .infinity)
                                                .padding(.vertical, 4)
                                        } else if let note = GroupCallNote.parse(item.text) {
                                            GroupCallNoteRow(
                                                note: note,
                                                senderName: model.userName(forPubkeyHex: item.senderHex),
                                                summaryLine: groupCallSummary(for: note)
                                            )
                                        } else {
                                        VStack(alignment: item.isMine ? .trailing : .leading, spacing: 2) {
                                            if !item.isMine {
                                                Text(model.userName(forPubkeyHex: item.senderHex))
                                                    .font(.caption2).foregroundStyle(.secondary)
                                            }
                                            ThreadMessageRow(
                                                messageId: item.id,
                                                text: item.text, errorText: item.error,
                                                isMine: item.isMine,
                                                timeLabel: AppModel.formatTime(item.timestamp),
                                                quotedText: item.replyTo.flatMap { texts[$0] },
                                                badges: model.messages.badges(for: item.id),
                                                revealTimestamp: revealTimestamps,
                                                isFocused: focusedMessageId == item.id,
                                                isDimmed: focusedMessageId != nil && focusedMessageId != item.id,
                                                status: statuses[item.id],
                                                onTryAgain: { model.messages.trySendingAgain(item.id) },
                                                onTapQuoted: {
                                                    if let target = item.replyTo {
                                                        withAnimation { proxy.scrollTo(target, anchor: .center) }
                                                    }
                                                },
                                                onBadgeTap: { emoji in
                                                    Task { await model.messages.toggleReaction(targetId: item.id, context: group.group_id, emoji: emoji) }
                                                },
                                                onReply: {
                                                    guard !model.messages.isOnItsWay(item.id) else { return }
                                                    replyState.beginReply(to: item.id, preview: item.text)
                                                },
                                                onLongPress: {
                                                    guard !model.messages.isOnItsWay(item.id) else { return }
                                                    withAnimation(.spring(response: 0.32, dampingFraction: 0.82)) {
                                                        focusedMessageId = item.id
                                                    }
                                                }
                                            )
                                        }
                                        }
                                        }
                                        .id(item.id)
                                    }
                                }
                                .padding()
                                .background(ChatPlaceKeeper(rowsOnTop: model.messages.addedOnTop(ofGroup: group.group_id)))
                                .simultaneousGesture(
                                    DragGesture(minimumDistance: 20)
                                        .onChanged { value in
                                            if value.translation.width < -30 { revealTimestamps = true }
                                        }
                                        .onEnded { _ in revealTimestamps = false }
                                )
                            }
                            .scrollDisabled(focusedMessageId != nil)
                            .modifier(OpensAtNewest())
                            .onScrollGeometryChange(for: Bool.self) { geometry in
                                geometry.contentOffset.y + geometry.containerSize.height >= geometry.contentSize.height - 60
                            } action: { _, nowAtBottom in
                                atBottom = nowAtBottom
                            }
                            .readsOlderMessages(from: older) {
                                await model.messages.loadOlderMessages(inGroup: group.group_id)
                            }
                            .onChange(of: model.messages.rowsAtEnd(ofGroup: group.group_id)) { _, _ in
                                // Follow the newest message
                                // (William, Nov 20, 2026): pinned
                                // to the bottom, new arrivals keep
                                // you there; your own sends always
                                // land in view.
                                guard let last = thread.last, atBottom || last.isMine else { return }
                                withAnimation { proxy.scrollTo(last.id, anchor: .bottom) }
                            }
                        }
                        if let focusedId = focusedMessageId,
                           let item = thread.first(where: { $0.id == focusedId }),
                           let frame = bubbleFrames[focusedId] {
                            ReactionPickerOverlay(
                                bubbleFrame: frame,
                                containerSize: container.size,
                                isMine: item.isMine,
                                myEmoji: model.messages.myReactionEmoji(for: item.id),
                                canCopy: item.text != nil,
                                onPick: { emoji in
                                    focusedMessageId = nil
                                    Task { await model.messages.toggleReaction(targetId: item.id, context: group.group_id, emoji: emoji) }
                                },
                                onReply: {
                                    focusedMessageId = nil
                                    replyState.beginReply(to: item.id, preview: item.text)
                                },
                                onCopy: {
                                    focusedMessageId = nil
                                    if let text = item.text { UIPasteboard.general.string = text }
                                },
                                onDismiss: { focusedMessageId = nil }
                            )
                            .transition(.opacity)
                            .zIndex(1)
                        }
                    }
                    .coordinateSpace(name: "thread")
                    .onPreferenceChange(BubbleFramePreferenceKey.self) { frames in
                        withAnimation(.easeOut(duration: 0.15)) { bubbleFrames = frames }
                    }
                }
            }
        }
        .background(AppBackground())
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .toolbar {
            ChatTitle(name: title, hint: "Shows who is in it") { showGroupMembers = true }
            ToolbarItem(placement: .primaryAction) {
                Button { showGroupMembers = true } label: {
                    Label("\(currentGroup.members.count) members", systemImage: "person.2")
                }
            }
        }
        .sheet(isPresented: $showGroupMembers) {
            GroupMembersView(model: model, group: currentGroup)
        }
        .safeAreaInset(edge: .bottom) {
            ComposeBar(
                draft: $draft,
                replyPreview: replyState.replyPreview,
                onCancelReply: { replyState.cancelReply() }
            ) {
                model.messages.sendGroupMessage(group: currentGroup, text: draft, replyTo: replyState.replyToId)
                draft = ""
                replyState.clearAfterSend()
            }
        }
        .onAppear {
            // Not when coming back from a screen on top of the chat.
            guard !hasOpened else { return }
            hasOpened = true
            model.messages.startOver()
        }
        .refreshable { await model.messages.loadGroupThread(group: currentGroup) }
        .task {
            // Same auto-refresh as the direct thread.
            await model.messages.loadGroupThread(group: currentGroup)
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                if Task.isCancelled { break }
                await model.messages.loadGroupThread(group: currentGroup)
            }
        }
    }
}

struct GroupMembersView: View {
    @ObservedObject var model: AppModel
    let group: NodeGroup
    @Environment(\.dismiss) private var dismiss
    @State private var showAddPicker = false
    @State private var memberToRemove: String?
    @State private var showLeaveConfirmation = false

    private var currentGroup: NodeGroup {
        model.messages.groups.first(where: { $0.group_id == group.group_id }) ?? group
    }

    var body: some View {
        NavigationStack {
            List {
                Section("Members") {
                    ForEach(currentGroup.members, id: \.self) { memberHex in
                        WordsRow {
                            HStack {
                                Text(model.userName(forPubkeyHex: memberHex))
                                if memberHex == model.myPubkeyHex {
                                    Text("You")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            if !currentGroup.isBulletin,
                               let myPubkeyHex = model.myPubkeyHex, memberHex != myPubkeyHex {
                                Button("Remove") { memberToRemove = memberHex }
                                    .foregroundStyle(.red)
                            }
                        }
                    }
                }
                if currentGroup.isBulletin {
                    // The box keeps the bulletin's members in step
                    // with the family (or the neighborhood roster)
                    // and refuses hand edits; say so instead.
                    Section {
                        Text(model.isClanFamily
                             ? "Everyone in the neighborhood is in this chat. It follows the neighborhood's families, so nobody is added or removed by hand."
                             : "Everyone in the family is in this chat. It follows who is in the family, so nobody is added or removed by hand.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                } else {
                    Section {
                        Button { showAddPicker = true } label: {
                            Label("Add people", systemImage: "person.badge.plus")
                        }
                    }
                }
                if let error = model.errorMessage {
                    Text(error).font(.footnote).foregroundStyle(.red)
                }
                if !currentGroup.isBulletin,
                   let myPubkeyHex = model.myPubkeyHex,
                   currentGroup.members.contains(myPubkeyHex) {
                    Section {
                        Button("Leave group", role: .destructive) {
                            showLeaveConfirmation = true
                        }
                    }
                }
            }
            .navigationTitle("Members")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .sheet(isPresented: $showAddPicker) {
                AddGroupMembersView(model: model, group: currentGroup)
            }
            .confirmationDialog(
                memberToRemove.map {
                    "Remove \(model.userName(forPubkeyHex: $0)) from this group? They won't see new messages in it."
                } ?? "",
                isPresented: Binding(
                    get: { memberToRemove != nil },
                    set: { if !$0 { memberToRemove = nil } }
                ),
                titleVisibility: .visible
            ) {
                Button("Remove", role: .destructive) {
                    if let memberHex = memberToRemove {
                        Task {
                            await model.messages.removeGroupMember(
                                groupId: currentGroup.group_id, memberPubkey: memberHex)
                        }
                    }
                    memberToRemove = nil
                }
                Button("Cancel", role: .cancel) { memberToRemove = nil }
            }
            .confirmationDialog(
                "Leave this group? You won't see new messages in it.",
                isPresented: $showLeaveConfirmation,
                titleVisibility: .visible
            ) {
                Button("Leave group", role: .destructive) {
                    if let myPubkeyHex = model.myPubkeyHex {
                        Task {
                            await model.messages.removeGroupMember(
                                groupId: currentGroup.group_id, memberPubkey: myPubkeyHex)
                            if model.errorMessage == nil { dismiss() }
                        }
                    }
                }
                Button("Cancel", role: .cancel) {}
            }
        }
    }
}

struct AddGroupMembersView: View {
    @ObservedObject var model: AppModel
    let group: NodeGroup
    @Environment(\.dismiss) private var dismiss

    private var currentGroup: NodeGroup {
        model.messages.groups.first(where: { $0.group_id == group.group_id }) ?? group
    }
    private var candidates: [NodeUser] {
        model.users.filter { !currentGroup.members.contains($0.pubkey) }
    }

    var body: some View {
        NavigationStack {
            List {
                if candidates.isEmpty {
                    Text("No one else to add.").foregroundStyle(.secondary)
                }
                ForEach(candidates, id: \.pubkey) { user in
                    Button {
                        Task {
                            await model.messages.addGroupMember(
                                groupId: currentGroup.group_id, memberPubkey: user.pubkey)
                            if model.messages.groups.first(where: { $0.group_id == currentGroup.group_id })?
                                .members.contains(user.pubkey) == true {
                                dismiss()
                            }
                        }
                    } label: {
                        Text(user.username).foregroundStyle(.primary)
                    }
                    .buttonStyle(.plain)
                }
                if let error = model.errorMessage {
                    Text(error).font(.footnote).foregroundStyle(.red)
                }
            }
            .navigationTitle("Add people")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
    }
}

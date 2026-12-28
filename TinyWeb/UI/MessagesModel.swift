import Combine
import Foundation
import os

/// One decrypted (or visibly undecryptable) group thread row.
public struct GroupThreadItem: Identifiable, Equatable {
    public var id: String
    public var text: String?
    public var error: String?
    public var isMine: Bool
    public var senderHex: String
    public var timestamp: UInt64
    public var replyTo: String?

    public init(id: String, text: String?, error: String?, isMine: Bool, senderHex: String, timestamp: UInt64, replyTo: String? = nil) {
        self.id = id
        self.text = text
        self.error = error
        self.isMine = isMine
        self.senderHex = senderHex
        self.timestamp = timestamp
        self.replyTo = replyTo
    }
}

/// How far reading one group's messages has come. An empty list means
/// "no messages" only once the box has said so.
public enum GroupThreadLoad: Equatable {
    case loading, loaded
    /// The last try did not work, with the reason in plain words.
    case failed(String)
}

/// What stands under a message of one's own.
public enum SendStatus: Equatable {
    /// On its way: nothing is shown.
    case sending
    /// The box has it.
    case delivered
    /// It did not get there, with the reason in plain words.
    case notDelivered(String)
}

/// A message this phone sent that has not been read back from the box.
struct OutgoingMessage: Identifiable {
    enum Chat {
        case direct(String)
        case group(NodeGroup)

        var id: String {
            switch self {
            case .direct(let partnerHex): "direct:\(partnerHex)"
            case .group(let group): "group:\(group.group_id)"
            }
        }
    }

    let id = UUID().uuidString
    let chat: Chat
    let text: String
    let replyTo: String?
    var timestamp: UInt64
    var status = SendStatus.sending
    /// Its sealed bytes, once made.
    var direct: Message?
    var group: (send: EncryptedGroupSend, metadataEnvelopes: [Data])?

    var signature: Data? { direct?.signature ?? group?.send.message.signature }
}

/// What messages need from the family or neighborhood they belong to.
@MainActor
protocol MessagesHost: FeatureHost {
    func userName(forPubkeyHex hex: String) -> String
    var groupSessions: GroupSessionManager { get }
    func openChat(with pubkeyHex: String)
    func closeGroup(_ groupId: String)
    func sawHouseRoom(_ room: HouseRoomID, through newest: UInt64?)
    var groupCalls: GroupCallsModel { get }
}

extension AppModel: MessagesHost {}

/// Messages to one person or a group, and the reactions on them.
@MainActor
public final class MessagesModel: ObservableObject, FeatureModel {
    weak var host: (any MessagesHost)?
    var featureHost: (any FeatureHost)? { host }

    @Published public private(set) var conversations: [ConversationSummary] = []
    @Published public private(set) var groups: [NodeGroup] = []
    @Published public private(set) var directThread: [DecodedDirectMessage] = []
    /// The messages of the group in `selectedGroupId`.
    @Published public private(set) var groupThread: [GroupThreadItem] = []
    /// Sent from here and not read back yet, oldest first. Kept until the
    /// app closes.
    @Published private var outgoing: [OutgoingMessage] = []
    private var lastSend: [String: Task<Bool, Never>] = [:]
    private var lastStamp: UInt64 = 0
    private var readTurn = 0
    private var newestRead: [String: Int] = [:]
    /// Who else reads each chat with one person, by that person, as the
    /// box last said. It says so with the chat's messages.
    @Published private var chatReaders: [String: ChatReaders] = [:]
    @Published private var groupLoads: [String: GroupThreadLoad] = [:]
    /// Resolved reactions for the open thread, by target id.
    @Published public private(set) var reactionsByTarget: [String: [ReactionBadge]] = [:]
    @Published public private(set) var resolvedReactions: [NodeReaction] = []
    private var lastReactionUpdatedAt: [String: UInt64] = [:]
    @Published public var selectedPartnerHex: String?
    @Published public var selectedGroupId: String?

    private static let groupLog = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "TinyWeb", category: "Groups")

    /// No thread is open. What they loaded stays.
    func closeThreads() {
        selectedPartnerHex = nil
        selectedGroupId = nil
    }

    public func loadConversations() async {
        guard let client = signedClient, let me = myPubkeyHex else { return }
        do {
            let fetched = try await client.getConversations(userPubkeyHex: me)
            guard client === signedClient else { return }
            // A conversation with yourself is never surfaced.
            conversations = fetched.filter { $0.partnerPubkeyHex != me }
        } catch {
            guard client === signedClient else { return }
            featureHost?.couldNotLoad(error, "Conversations") { [weak self] in await self?.loadConversations() }
        }
    }

    public func loadGroups() async {
        guard let client = signedClient else { return }
        do {
            let fetched = try await client.getGroups()
            guard client === signedClient else { return }
            groups = fetched
            for group in groups { host?.groupSessions.noteGroupMembers(group) }
        } catch {
            guard client === signedClient else { return }
            featureHost?.couldNotLoad(error, "Groups") { [weak self] in await self?.loadGroups() }
        }
    }

    // MARK: One person

    public func selectPerson(_ user: NodeUser) async {
        // There is no chat with yourself.
        guard user.pubkey != myPubkeyHex else { return }
        host?.openChat(with: user.pubkey)
        await loadDirectThread(partnerHex: user.pubkey)
    }

    /// The chat with this person, never another's that was read before,
    /// with what this phone just sent.
    public func directThread(with partnerHex: String) -> [DecodedDirectMessage] {
        let kept = selectedPartnerHex == partnerHex ? directThread : []
        let chat = OutgoingMessage.Chat.direct(partnerHex).id
        let mine = outgoing.filter { $0.chat.id == chat }.map { message in
            var row = DecodedDirectMessage(
                message: Message(header: MessageHeader(version: 1, timestamp: message.timestamp)),
                text: message.text, senderHex: myPubkeyHex ?? "", isMine: true,
                partnerHex: partnerHex, replyTo: message.replyTo)
            row.localId = message.id
            return row
        }
        return mine.isEmpty ? kept : (kept + mine).sorted { $0.message.header.timestamp < $1.message.header.timestamp }
    }

    public func loadDirectThread(partnerHex: String) async {
        guard let client = signedClient, let me = myPubkeyHex else { return }
        let read = beginRead(OutgoingMessage.Chat.direct(partnerHex).id)
        do {
            let identity = try activeIdentity()
            let list = try await client.readChat(userPubkeyHex: me, withPubkeyHex: partnerHex)
            let messages = list.messages
            // The box sends every message the two of you were both on.
            // A group's posts belong in the group, and only its key
            // opens them.
            let direct = messages.filter { $0.sessionId.isEmpty && ($0.header.groupId ?? Data()).isEmpty }
            let decoded = Messaging.decodeDirect(messages: direct, ourKeyPair: identity.member)
            guard client === signedClient, endRead(read, direct) else { return }
            chatReaders[partnerHex] = list.readers
            // Set the "current" pointer only on success, so a
            // failed load never shows the previous person's
            // messages under the new name.
            selectedPartnerHex = partnerHex
            directThread = decoded
            host?.sawHouseRoom(
                .bedroom(partnerHex),
                through: decoded.filter { !$0.isMine }.map(\.message.header.timestamp).max())
            await loadReactions(context: partnerHex)
        } catch {
            guard client === signedClient else { return }
            // The open chat asks again every few seconds.
            featureHost?.couldNotLoad(error, "Chat", again: nil)
        }
    }

    /// Who reads the chat with this person besides the two of you.
    public func readers(ofChatWith partnerHex: String) -> ChatReaders {
        chatReaders[partnerHex] ?? ChatReaders()
    }

    /// Asks the box who reads the chat now. Throws when that is someone
    /// the refused message was not sealed for: the person who wrote it
    /// sees who, before it goes to them.
    private func learnReaders(ofChatWith partnerHex: String, refused: Message, using client: TinyWebClient) async throws {
        guard let me = myPubkeyHex else { throw BoxRequestError.notConnected }
        chatReaders[partnerHex] = try await client.readChat(userPubkeyHex: me, withPubkeyHex: partnerHex).readers
        let expected = Set((refused.oversight ?? []).map(\.recipientPubkey))
        guard readers(ofChatWith: partnerHex).readers.allSatisfy({ expected.contains($0.pubkey) }) else {
            throw ChatReadersChanged()
        }
    }

    // MARK: Sending

    /// Shows the message in the chat at once and sends it. The task ends
    /// with whether the box took it.
    @discardableResult
    public func sendDirectMessage(to partnerHex: String, text: String, replyTo: String? = nil) -> Task<Bool, Never> {
        send(text, in: .direct(partnerHex), replyTo: replyTo)
    }

    @discardableResult
    public func sendGroupMessage(group: NodeGroup, text: String, replyTo: String? = nil) -> Task<Bool, Never> {
        send(text, in: .group(group), replyTo: replyTo)
    }

    /// The person asked to try a message again that was not delivered.
    /// The chat never ends up with two of it.
    @discardableResult
    public func trySendingAgain(_ id: String) -> Task<Bool, Never> {
        guard let message = outgoing.first(where: { $0.id == id }), case .notDelivered = message.status else {
            return Task { false }
        }
        change(id) { $0.status = .sending }
        return queue(message, again: true)
    }

    /// The box has no name for it yet to react or reply to.
    public func isOnItsWay(_ id: String) -> Bool { outgoing.contains { $0.id == id } }

    /// What stands under the messages of one chat, by row: every one that
    /// failed says so, and only the newest the box has says "Delivered".
    public func sendStatuses(inChatWith partnerHex: String) -> [String: SendStatus] {
        statuses(directThread(with: partnerHex).filter(\.isMine).map(\.id))
    }

    public func sendStatuses(inGroup groupId: String) -> [String: SendStatus] {
        statuses(groupThread(for: groupId)
            .filter { $0.isMine && GroupCallNote.parse($0.text) == nil }.map(\.id))
    }

    private func statuses(_ mine: [String]) -> [String: SendStatus] {
        var shown: [String: SendStatus] = [:]
        for message in outgoing where message.status != .delivered { shown[message.id] = message.status }
        if let newest = mine.last(where: { shown[$0] == nil }) { shown[newest] = .delivered }
        return shown
    }

    private func send(_ text: String, in chat: OutgoingMessage.Chat, replyTo: String?) -> Task<Bool, Never> {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return Task { false } }
        let message = OutgoingMessage(chat: chat, text: trimmed, replyTo: replyTo, timestamp: nextStamp())
        outgoing.append(message)
        return queue(message, again: false)
    }

    /// One at a time in each chat, so messages land in the order written.
    private func queue(_ message: OutgoingMessage, again: Bool) -> Task<Bool, Never> {
        let before = lastSend[message.chat.id]
        let task = Task {
            _ = await before?.value
            return await deliver(message.id, again: again)
        }
        lastSend[message.chat.id] = task
        return task
    }

    private func deliver(_ id: String, again: Bool) async -> Bool {
        var reason = ""
        let taken = await request(failing: { reason = FriendlyError.message(for: $0) }) { client in
            do {
                try await submit(id, using: client)
            } catch where again && Self.refusedForGood(error) {
                // The box will never take those bytes now. It may have
                // taken them before, when only its answer was lost.
                guard try await !boxHas(id, using: client) else { return }
                change(id) { $0.direct = nil; $0.group = nil }
                try await submit(id, using: client)
            }
        }
        change(id) { $0.status = taken ? .delivered : .notDelivered(reason) }
        guard taken, let chat = outgoing.first(where: { $0.id == id })?.chat else { return taken }
        // Only the chat that is open: reading one also marks it as seen.
        switch chat {
        case .direct(let partnerHex):
            if selectedPartnerHex == partnerHex { await loadDirectThread(partnerHex: partnerHex) }
        case .group(let group):
            if selectedGroupId == group.group_id { await loadGroupThread(group: group) }
        }
        return true
    }

    /// Sealed once: the box keeps the same bytes only the first time.
    private func submit(_ id: String, using client: TinyWebClient) async throws {
        // Gone from the list once the box has shown it.
        guard let message = outgoing.first(where: { $0.id == id }) else { return }
        switch message.chat {
        case .direct(let partnerHex):
            func seal() throws -> Message {
                let now = nextStamp()
                let sealed = try Messaging.makeDirectMessage(
                    recipientPubkey: TinyWebHex.decode(partnerHex), text: message.text,
                    identity: activeIdentity(), timestamp: now, replyTo: message.replyTo,
                    readers: readers(ofChatWith: partnerHex))
                change(id) { $0.direct = sealed; $0.timestamp = now }
                return sealed
            }
            let sealed = try message.direct ?? seal()
            do {
                try await client.submitMessage(sealed.encoded())
            } catch let refusal as TinyWebClientError where refusal.status == 409 {
                // Sealed for other readers than the chat has now, and not
                // kept. Fewer than this person knew of: seal it for them.
                change(id) { $0.direct = nil }
                try await learnReaders(ofChatWith: partnerHex, refused: sealed, using: client)
                try await client.submitMessage(seal().encoded())
            }
        case .group(let opened):
            guard let host else { throw BoxRequestError.notConnected }
            // Whoever is in it now, not when the message was written.
            let group = groups.first { $0.group_id == opened.group_id } ?? opened
            var sealed = message.group
            if sealed == nil {
                let now = nextStamp()
                sealed = try await host.groupSessions.sealGroupText(
                    using: client, group: group, text: message.text, now: now, replyTo: message.replyTo)
                change(id) { $0.group = sealed; $0.timestamp = now }
            }
            guard let sealed else { return }
            let sent = try await host.groupSessions.submitGroupText(using: client, group: group, sealed: sealed)
            let news = host.groupSessions.takeReaderNews()
                .words(me: myPubkeyHex, name: host.userName(forPubkeyHex:))
            let warnings = sent.shareWarnings + sent.metadataWarnings
            if !warnings.isEmpty {
                for warning in warnings {
                    Self.groupLog.error("Group send warning: \(warning, privacy: .public)")
                }
                host.warningMessage = "Your message was sent, but it may not reach everyone yet."
            }
            if let news { host.warningMessage = news }
        }
    }

    private func boxHas(_ id: String, using client: TinyWebClient) async throws -> Bool {
        guard let message = outgoing.first(where: { $0.id == id }) else { return true }
        guard let signature = message.signature, let me = myPubkeyHex else { return false }
        let kept: [Message]
        switch message.chat {
        case .direct(let partnerHex):
            kept = try await client.getConversation(userPubkeyHex: me, withPubkeyHex: partnerHex)
        case .group:
            kept = try await client.getRecentMessages(userPubkeyHex: me, limit: 1000)
        }
        return kept.contains { $0.signature == signature }
    }

    /// The box takes a message for a minute after its time, and never one
    /// under a group key it has retired.
    private static func refusedForGood(_ error: Error) -> Bool {
        if case .sessionRetired? = error as? GroupSessionError { return true }
        guard let refusal = error as? TinyWebClientError else { return false }
        return refusal.status == 400 && refusal.message.lowercased().contains("expired")
    }

    private func change(_ id: String, _ edit: (inout OutgoingMessage) -> Void) {
        guard let index = outgoing.firstIndex(where: { $0.id == id }) else { return }
        edit(&outgoing[index])
    }

    /// Never the same second twice: rows are told apart and put in order
    /// by it.
    private func nextStamp() -> UInt64 {
        lastStamp = max(UInt64(Date().timeIntervalSince1970), lastStamp + 1)
        return lastStamp
    }

    /// A read of one chat that is under way.
    private struct Read {
        let chat: String
        let turn: Int
        /// What the box had already taken when it was asked.
        let taken: Set<String>
    }

    private func beginRead(_ chat: String) -> Read {
        readTurn += 1
        return Read(chat: chat, turn: readTurn, taken: Set(outgoing.filter { $0.status == .delivered }.map(\.id)))
    }

    /// The box's messages take the place of this phone's own copies.
    /// False when a later read of the chat already came back.
    private func endRead(_ read: Read, _ messages: [Message]) -> Bool {
        guard read.turn > newestRead[read.chat] ?? 0 else { return false }
        newestRead[read.chat] = read.turn
        let kept = Set(messages.map(\.signature))
        outgoing.removeAll {
            $0.chat.id == read.chat && (read.taken.contains($0.id) || $0.signature.map(kept.contains) == true)
        }
        return true
    }

    // MARK: Reactions

    public func loadReactions(context: String) async {
        guard let client = signedClient else { return }
        do {
            let fetched = try await client.getReactions(context: context)
            resolvedReactions = Reactions.resolve(fetched)
            var byTarget: [String: [ReactionBadge]] = [:]
            for targetId in Set(resolvedReactions.map(\.target_id)) {
                byTarget[targetId] = Reactions.badges(for: targetId, in: resolvedReactions, myMemberHex: myPubkeyHex)
            }
            reactionsByTarget = byTarget
            for reaction in resolvedReactions where reaction.actor_member_pubkey == myPubkeyHex {
                lastReactionUpdatedAt[reaction.target_id] = max(lastReactionUpdatedAt[reaction.target_id] ?? 0, reaction.updated_at)
            }
        } catch {
            featureHost?.couldNotLoad(error, "Reactions", again: nil)
        }
    }

    public func badges(for targetId: String) -> [ReactionBadge] { reactionsByTarget[targetId] ?? [] }

    public func myReactionEmoji(for targetId: String) -> String? {
        Reactions.myEmoji(for: targetId, in: resolvedReactions, myMemberHex: myPubkeyHex)
    }

    /// Tapping your own existing reaction removes it; any other
    /// pick sets (or replaces) yours on that message.
    public func toggleReaction(targetId: String, context: String, emoji: String) async {
        await request { client in
            let identity = try activeIdentity()
            let removing = myReactionEmoji(for: targetId) == emoji
            let now = UInt64(Date().timeIntervalSince1970)
            let updatedAt = max(now, (lastReactionUpdatedAt[targetId] ?? 0) + 1)
            lastReactionUpdatedAt[targetId] = updatedAt
            let bytes = try Reactions.buildReactionEnvelope(
                targetId: targetId, context: context,
                emoji: removing ? "" : emoji, removed: removing,
                identity: identity, now: updatedAt
            )
            try await client.submitReaction(bytes)
            await loadReactions(context: context)
        }
    }

    // MARK: Groups

    /// The new group's id, once the box has made it.
    @discardableResult
    public func createGroup(name: String, memberPubkeys: [String]) async -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !memberPubkeys.isEmpty else { return nil }
        var made: String?
        await request { client in
            made = try await client.createGroup(name: trimmed, members: memberPubkeys).group_id
            await loadGroups()
        }
        return made
    }

    public func addGroupMember(groupId: String, memberPubkey: String) async {
        await request { client in
            let updated = try await client.addGroupMember(groupId: groupId, memberPubkey: memberPubkey)
            await loadGroups()
            await loadGroupThread(group: groups.first(where: { $0.group_id == groupId }) ?? updated)
        }
    }

    public func removeGroupMember(groupId: String, memberPubkey: String) async {
        await request { client in
            let updated = try await client.removeGroupMember(groupId: groupId, memberPubkey: memberPubkey)
            await loadGroups()
            if memberPubkey == myPubkeyHex {
                if selectedGroupId == groupId {
                    selectedGroupId = nil
                    groupThread = []
                }
                host?.closeGroup(groupId)
            } else {
                await loadGroupThread(group: groups.first(where: { $0.group_id == groupId }) ?? updated)
            }
        }
    }

    public func selectGroup(_ group: NodeGroup) async {
        await loadGroupThread(group: group)
    }

    /// This group's messages, never another's that were read before, with
    /// what this phone just sent.
    public func groupThread(for groupId: String) -> [GroupThreadItem] {
        let kept = selectedGroupId == groupId ? groupThread : []
        let mine = outgoing.filter { $0.chat.id == "group:\(groupId)" }.map {
            GroupThreadItem(
                id: $0.id, text: $0.text, error: nil, isMine: true,
                senderHex: myPubkeyHex ?? "", timestamp: $0.timestamp, replyTo: $0.replyTo)
        }
        return mine.isEmpty ? kept : (kept + mine).sorted { $0.timestamp < $1.timestamp }
    }

    public func groupThreadLoad(for groupId: String) -> GroupThreadLoad {
        groupLoads[groupId] ?? .loading
    }

    /// The person asked to try again after a failure.
    public func retryGroupThread(group: NodeGroup) async {
        groupLoads[group.group_id] = .loading
        await loadGroupThread(group: group)
    }

    /// Accepts pending shares first (warnings surfaced), then
    /// loads recent messages, filters to the group and decrypts
    /// each. Undecryptable messages stay visible with a reason.
    public func loadGroupThread(group: NodeGroup) async {
        guard let host, let client = signedClient, let me = myPubkeyHex else {
            groupLoads[group.group_id] = .failed(FriendlyError.message(for: BoxRequestError.notConnected))
            return
        }
        let groupSessions = host.groupSessions
        let read = beginRead("group:\(group.group_id)")
        do {
            let accepted = try await groupSessions.acceptPendingShares(using: client)
            if !accepted.warnings.isEmpty {
                for warning in accepted.warnings {
                    Self.groupLog.error("Group share warning: \(warning, privacy: .public)")
                }
                host.warningMessage = "A group key couldn't be used, so some messages may not show yet. Try reopening the group."
            }
            let recent = try await client.getRecentMessages(userPubkeyHex: me, limit: 100)
            let mine = recent
                .filter { $0.header.groupId?.twHex == group.group_id }
                .sorted { $0.header.timestamp < $1.header.timestamp }
            let items = mine.map { message in
                let result = groupSessions.decryptGroupMessage(message)
                let payload = result.text.map { MessagePayload.decode($0) }
                return GroupThreadItem(
                    id: message.threadItemId,
                    text: payload?.text ?? result.text,
                    error: result.error,
                    isMine: message.header.senderPubkey.twHex == me,
                    senderHex: message.header.senderPubkey.twHex,
                    timestamp: message.header.timestamp,
                    replyTo: payload?.replyTo
                )
            }
            guard client === signedClient, endRead(read, mine) else { return }
            // Set the "current" pointer only on success (see
            // `loadDirectThread`).
            if selectedGroupId != group.group_id || groupThread.count != items.count
                || groupThreadLoad(for: group.group_id) != .loaded {
                // Counts only: tells an empty group from messages that
                // belong to another one.
                let unread = items.filter { $0.error != nil }.count
                Self.groupLog.notice("Group \(group.group_id.prefix(8), privacy: .public) read: \(items.count) of \(recent.count) recent messages are its own, \(unread) can't be opened")
            }
            selectedGroupId = group.group_id
            groupThread = items
            groupLoads[group.group_id] = .loaded
            host.sawHouseRoom(
                .group(group.group_id), through: items.filter { !$0.isMine }.map(\.timestamp).max())
            await host.groupCalls.refreshGroupCallNotes()
            await loadReactions(context: group.group_id)
        } catch {
            guard client === signedClient else { return }
            // The thread was left while this was being read, which says
            // nothing about the box.
            guard !Task.isCancelled else { return }
            // The open chat asks again every few seconds. What was read
            // before stays, and a phone that only just woke waits.
            let waits = groupThreadLoad(for: group.group_id) == .loaded || !host.phoneAwake.hasSettled
            if !waits || !FriendlyError.boxIsAway(error) {
                groupLoads[group.group_id] = .failed(FriendlyError.message(for: error))
            }
            host.couldNotLoad(error, "Chat", again: nil)
        }
    }
}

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

/// What messages need from the family or neighborhood they belong to.
@MainActor
protocol MessagesHost: FeatureHost {
    var groupSessions: GroupSessionManager { get }
    var housePath: [HouseDestination] { get set }
    var chatPath: [ChatDestination] { get set }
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
            featureHost?.surface(error)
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
            featureHost?.surface(error)
        }
    }

    // MARK: One person

    public func selectPerson(_ user: NodeUser) async {
        // You cannot open your own room.
        guard user.pubkey != myPubkeyHex else { return }
        host?.housePath = [.bedroom(user.pubkey)]
        host?.chatPath = [.direct(user.pubkey)]
        await loadDirectThread(partnerHex: user.pubkey)
    }

    public func loadDirectThread(partnerHex: String) async {
        guard let client = signedClient, let me = myPubkeyHex else { return }
        do {
            let identity = try activeIdentity()
            let messages = try await client.getConversation(
                userPubkeyHex: me, withPubkeyHex: partnerHex
            )
            // The box sends every message the two of you were both on.
            // A group's posts belong in the group, and only its key
            // opens them.
            let direct = messages.filter { $0.sessionId.isEmpty && ($0.header.groupId ?? Data()).isEmpty }
            let decoded = Messaging.decodeDirect(messages: direct, ourKeyPair: identity.member)
            guard client === signedClient else { return }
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
            featureHost?.surface(error)
        }
    }

    /// Whether the box took the message. The composer empties on that
    /// alone: an error shown for anything else, from anywhere in the app,
    /// says nothing about this message.
    @discardableResult
    public func sendDirectMessage(to partnerHex: String, text: String, replyTo: String? = nil) async -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return await request { client in
            let identity = try activeIdentity()
            let message = try Messaging.makeDirectMessage(
                recipientPubkey: TinyWebHex.decode(partnerHex),
                text: trimmed, identity: identity, replyTo: replyTo
            )
            try await client.submitMessage(message.encoded())
            await loadDirectThread(partnerHex: partnerHex)
        }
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
            // The thread was left while this was being read.
            if !Task.isCancelled { featureHost?.surface(error) }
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

    public func createGroup(name: String, memberPubkeys: [String]) async {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !memberPubkeys.isEmpty else { return }
        await request { client in
            _ = try await client.createGroup(name: trimmed, members: memberPubkeys)
            await loadGroups()
        }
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

    /// This group's messages, never another's that were read before.
    public func groupThread(for groupId: String) -> [GroupThreadItem] {
        selectedGroupId == groupId ? groupThread : []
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
            guard client === signedClient else { return }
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
            groupLoads[group.group_id] = .failed(FriendlyError.message(for: error))
            host.surface(error)
        }
    }

    /// Whether the box took the message, as for a direct message. On
    /// sessionRetired it did not: the draft is kept by the view and the
    /// user presses Send again — never silently resent.
    @discardableResult
    public func sendGroupMessage(group: NodeGroup, text: String, replyTo: String? = nil) async -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return await request { client in
            guard let host else { throw BoxRequestError.notConnected }
            let sent = try await host.groupSessions.sendGroupText(using: client, group: group, text: trimmed, replyTo: replyTo)
            let warnings = sent.shareWarnings + sent.metadataWarnings
            if !warnings.isEmpty {
                for warning in warnings {
                    Self.groupLog.error("Group send warning: \(warning, privacy: .public)")
                }
                host.warningMessage = "Your message was sent, but it may not reach everyone yet."
            }
            await loadGroupThread(group: group)
        }
    }
}

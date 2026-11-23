import Foundation

/// Message payload versions. v1 is the plain UTF-8 text itself
/// and must decode forever; v2 is JSON
/// `{"v":2,"text":...,"reply_to":"<thread item id>"}` and is
/// only emitted when the send replies to a specific message.
public enum MessagePayload {
    public static func encode(text: String, replyTo: String?) -> String {
        guard let replyTo, !replyTo.isEmpty else { return text }
        let object: [String: Any] = ["v": 2, "text": text, "reply_to": replyTo]
        guard let data = try? JSONSerialization.data(withJSONObject: object),
              let string = String(data: data, encoding: .utf8) else { return text }
        return string
    }

    /// Returns the display text and the replied-to thread-item
    /// id, if any. Anything that is not a well-formed v2 object
    /// is v1 plain text, returned verbatim.
    public static func decode(_ raw: String) -> (text: String, replyTo: String?) {
        guard let data = raw.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data),
              let dictionary = object as? [String: Any],
              let version = dictionary["v"] as? NSNumber, version.intValue == 2,
              let text = dictionary["text"] as? String else {
            return (raw, nil)
        }
        let replyTo = dictionary["reply_to"] as? String
        return (text, (replyTo?.isEmpty == false) ? replyTo : nil)
    }
}

/// The composer's reply state for one thread: which message a
/// draft replies to, plus the quoted preview shown above the
/// compose bar. Pure value state so it is unit-testable.
public struct ComposerReplyState: Equatable {
    public private(set) var replyToId: String?
    public private(set) var replyPreview: String?

    public init(replyToId: String? = nil, replyPreview: String? = nil) {
        self.replyToId = replyToId
        self.replyPreview = replyPreview
    }

    public var isReplying: Bool { replyToId != nil }

    public mutating func beginReply(to id: String, preview: String?) {
        replyToId = id
        replyPreview = preview
    }

    public mutating func cancelReply() {
        replyToId = nil
        replyPreview = nil
    }

    /// After a successful send the next draft is a plain send.
    public mutating func clearAfterSend() { cancelReply() }
}

/// Pure placement math for the iMessage-style reaction picker:
/// one horizontal pill above the pressed bubble (dropped below
/// it when there is no room above) and a compact menu below.
/// Frames are in the thread container's coordinate space, whose
/// origin is the top of the visible conversation area.
public enum ReactionPickerLayout {
    /// Six 40pt emoji buttons + spacing + pill padding.
    public static let pillSize = CGSize(width: 264, height: 48)
    /// Two 44pt rows plus the divider between them.
    public static let menuSize = CGSize(width: 224, height: 89)
    public static let spacing: CGFloat = 8
    public static let horizontalMargin: CGFloat = 12

    /// True when the pill cannot fit above the bubble without
    /// clipping off the top of the container.
    public static func pillIsBelow(bubbleFrame: CGRect) -> Bool {
        bubbleFrame.minY < pillSize.height + spacing + horizontalMargin
    }

    public static func pillFrame(bubbleFrame: CGRect, containerSize: CGSize, isMine: Bool) -> CGRect {
        let y = pillIsBelow(bubbleFrame: bubbleFrame)
            ? bubbleFrame.maxY + spacing
            : bubbleFrame.minY - spacing - pillSize.height
        return CGRect(
            x: alignedX(width: pillSize.width, bubbleFrame: bubbleFrame, containerSize: containerSize, isMine: isMine),
            y: y, width: pillSize.width, height: pillSize.height)
    }

    public static func menuFrame(bubbleFrame: CGRect, containerSize: CGSize, isMine: Bool) -> CGRect {
        var y = bubbleFrame.maxY + spacing
        if pillIsBelow(bubbleFrame: bubbleFrame) {
            y = pillFrame(bubbleFrame: bubbleFrame, containerSize: containerSize, isMine: isMine).maxY + spacing
        }
        // Keep the menu on screen at the bottom edge too.
        y = min(y, max(horizontalMargin, containerSize.height - horizontalMargin - menuSize.height))
        return CGRect(
            x: alignedX(width: menuSize.width, bubbleFrame: bubbleFrame, containerSize: containerSize, isMine: isMine),
            y: y, width: menuSize.width, height: menuSize.height)
    }

    /// Right-aligned to the bubble for my messages, left-aligned
    /// for theirs, clamped inside the screen margins so long
    /// bubbles never push the pill/menu off-screen.
    private static func alignedX(width: CGFloat, bubbleFrame: CGRect, containerSize: CGSize, isMine: Bool) -> CGFloat {
        let desired = isMine ? bubbleFrame.maxX - width : bubbleFrame.minX
        let maxX = max(horizontalMargin, containerSize.width - horizontalMargin - width)
        return min(max(desired, horizontalMargin), maxX)
    }
}

/// One reaction as `GET /reactions` returns it (already resolved
/// by the node to the newest per (target, member)).
public struct NodeReaction: Codable, Equatable {
    public var target_id: String
    public var context: String
    public var emoji: String
    public var removed: Bool
    public var actor_member_pubkey: String // hex
    public var updated_at: UInt64

    public init(target_id: String, context: String, emoji: String, removed: Bool, actor_member_pubkey: String, updated_at: UInt64) {
        self.target_id = target_id
        self.context = context
        self.emoji = emoji
        self.removed = removed
        self.actor_member_pubkey = actor_member_pubkey
        self.updated_at = updated_at
    }
}

/// Reactions on one message, grouped for the bubble badge row.
public struct ReactionBadge: Equatable {
    public var emoji: String
    public var count: Int
    public var actorMemberHexes: [String]
    public var includesMine: Bool

    public init(emoji: String, count: Int, actorMemberHexes: [String], includesMine: Bool) {
        self.emoji = emoji
        self.count = count
        self.actorMemberHexes = actorMemberHexes
        self.includesMine = includesMine
    }
}

/// Reaction record construction, resolution and grouping.
public enum Reactions {
    /// The tapback picker, in iMessage order.
    public static let pickerEmojis = ["❤️", "👍", "👎", "😂", "‼️", "❓"]

    /// Newest-wins per (target_id, actor_member_pubkey); removed
    /// records are dropped unless `includeRemoved` is set.
    public static func resolve(_ reactions: [NodeReaction], includeRemoved: Bool = false) -> [NodeReaction] {
        var newest: [String: NodeReaction] = [:]
        for reaction in reactions {
            let key = "\(reaction.target_id)\u{1}\(reaction.actor_member_pubkey)"
            if let existing = newest[key], existing.updated_at > reaction.updated_at { continue }
            newest[key] = reaction
        }
        return newest.values
            .filter { includeRemoved || !$0.removed }
            .sorted { ($0.target_id, $0.updated_at, $0.actor_member_pubkey) < ($1.target_id, $1.updated_at, $1.actor_member_pubkey) }
    }

    /// Badges for one target, grouped by emoji in picker order.
    public static func badges(for targetId: String, in reactions: [NodeReaction], myMemberHex: String?) -> [ReactionBadge] {
        let mine = reactions.filter { $0.target_id == targetId && !$0.removed && !$0.emoji.isEmpty }
        var byEmoji: [String: [String]] = [:]
        for reaction in mine { byEmoji[reaction.emoji, default: []].append(reaction.actor_member_pubkey) }
        let order = pickerEmojis + byEmoji.keys.filter { !pickerEmojis.contains($0) }.sorted()
        return order.compactMap { emoji in
            guard let actors = byEmoji[emoji], !actors.isEmpty else { return nil }
            return ReactionBadge(
                emoji: emoji, count: actors.count, actorMemberHexes: actors,
                includesMine: myMemberHex.map { actors.contains($0) } ?? false
            )
        }
    }

    /// The emoji `memberHex` currently has on `targetId`, if any.
    public static func myEmoji(for targetId: String, in reactions: [NodeReaction], myMemberHex: String?) -> String? {
        guard let myMemberHex else { return nil }
        return reactions.first {
            $0.target_id == targetId && $0.actor_member_pubkey == myMemberHex && !$0.removed && !$0.emoji.isEmpty
        }?.emoji
    }

    /// Builds the signed reaction envelope for POST
    /// /content/submit, exactly like the calendar-event envelope:
    /// the MessageReaction record is signed by the DEVICE key
    /// over TWREACT and carried in the clear (content type 163).
    public static func buildReactionEnvelope(
        targetId: String,
        context: String,
        emoji: String,
        removed: Bool,
        identity: TinyWebIdentity,
        now: UInt64 = UInt64(Date().timeIntervalSince1970)
    ) throws -> Data {
        var record = MessageReaction(
            targetId: targetId, context: context, emoji: removed ? "" : emoji,
            removed: removed, updatedAt: now,
            actorMemberPubkey: identity.member.publicKey,
            actorDevicePubkey: identity.device.publicKey
        )
        record.signature = try SodiumKit.signDetached(
            message: try Digests.reactionDigest(reaction: record),
            secretKey: identity.device.secretKey
        )
        let payload = record.encoded()
        let header = EnvelopeHeader(
            version: 1,
            contentType: TinyWebContentType.messageReaction,
            schemaVersion: 1,
            timestamp: record.updatedAt,
            senderPubkey: identity.device.publicKey,
            recipientsPubkey: [],
            groupId: nil
        )
        let envelopeDigest = try Digests.envelopeDigest(header: header, ciphertext: payload)
        let envelopeSignature = try SodiumKit.signDetached(
            message: envelopeDigest, secretKey: identity.device.secretKey
        )
        return Envelope(
            header: header,
            payloadNonce: Data(repeating: 0, count: 24),
            ephemeralPubkey: identity.device.publicKey,
            payloadCiphertext: payload,
            keywraps: [],
            signature: envelopeSignature
        ).encoded()
    }

    /// The record inside a reaction envelope built locally.
    public static func reaction(inEnvelopeBytes bytes: Data) throws -> MessageReaction {
        try MessageReaction(decoding: Envelope(decoding: bytes).payloadCiphertext)
    }
}

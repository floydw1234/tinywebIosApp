import Foundation

/// The messages of one chat this phone has read, oldest first: always the
/// newest, and as many pages before those as were scrolled up to.
struct ChatHistory<Row: Identifiable & Equatable>: Equatable {
    /// How many messages the box gives at a time.
    static var pageSize: Int { 100 }

    private(set) var rows: [Row] = []
    /// Where the next page further back begins. Empty when `rows` start at
    /// the chat's first message, or the box knows no pages.
    private(set) var older = ""
    /// How many rows came with older pages.
    private(set) var addedOnTop = 0
    private var startsOver = false

    /// Takes the newest page. Older ones stay as they were read, unless so
    /// much was written since that something is missing in between.
    mutating func lay(newest: [Row], older: String) {
        if !startsOver, let first = newest.first, let place = rows.firstIndex(where: { $0.id == first.id }), place > 0 {
            rows.replaceSubrange(place..., with: newest)
        } else {
            rows = newest
            self.older = older
            addedOnTop = 0
        }
        startsOver = false
    }

    /// Puts the page that was asked for with `before` on top. False when
    /// the chat has moved on since, and that is no longer the place.
    @discardableResult
    mutating func add(olderPage: [Row], before: String, older: String) -> Bool {
        guard !before.isEmpty, before == self.older, !startsOver else { return false }
        let known = Set(rows.map(\.id))
        let new = olderPage.filter { !known.contains($0.id) }
        rows.insert(contentsOf: new, at: 0)
        addedOnTop += new.count
        self.older = older
        return true
    }

    /// The chat is opened anew: only its newest messages, so that it opens
    /// as quickly after a long look back as before it.
    mutating func startOver() {
        guard addedOnTop > 0 else { return }
        rows = Array(rows.suffix(Self.pageSize))
        older = ""
        addedOnTop = 0
        startsOver = true
    }
}

/// How the page before the ones on screen is coming along.
public enum OlderMessagesLoad: Equatable {
    case idle, loading, failed
}

/// The reactions of the open chat. The box is asked for all of them once
/// for as far back as the chat was read, and then for what is new.
struct ReactionLog {
    private(set) var context = ""
    private var from: UInt64 = .max
    private var latest: UInt64 = 0
    private var byKey: [String: NodeReaction] = [:]

    /// Phones' clocks differ, and a second box passes some on late.
    private static let overlap: UInt64 = 3600

    /// Turns to a chat read back to `oldest`; nil stays as far back as it
    /// is. Answers what to ask the box for.
    mutating func ask(_ context: String, backTo oldest: UInt64?) -> UInt64 {
        if context != self.context {
            self = ReactionLog()
            self.context = context
        }
        let oldest = oldest ?? (from == .max ? 0 : from)
        guard oldest >= from else { return oldest }
        return max(from, latest > Self.overlap ? latest - Self.overlap : 0)
    }

    /// Takes what the box answered to `since`. False for another chat's.
    mutating func take(_ reactions: [NodeReaction], of context: String, since: UInt64) -> Bool {
        guard context == self.context else { return false }
        for reaction in reactions {
            let key = "\(reaction.target_id)\u{1}\(reaction.actor_member_pubkey)"
            if let known = byKey[key], known.updated_at > reaction.updated_at { continue }
            byKey[key] = reaction
            latest = max(latest, reaction.updated_at)
        }
        from = min(from, since)
        return true
    }

    var resolved: [NodeReaction] { Reactions.resolve(Array(byKey.values)) }
}

extension GroupThreadItem {
    /// One quiet line stands for a run of messages this phone has no key
    /// for, under the last one's id: a page added on top never changes it.
    static func withoutRunsLackingKeys(_ items: [GroupThreadItem]) -> [GroupThreadItem] {
        guard items.contains(where: \.lacksKey) else { return items }
        return items.enumerated().compactMap { place, item in
            let next = items.indices.contains(place + 1) ? items[place + 1] : nil
            return item.lacksKey && next?.lacksKey == true ? nil : item
        }
    }
}

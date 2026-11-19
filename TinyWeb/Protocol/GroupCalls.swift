import Foundation

/// Group calls (mesh v1): a group call belongs to a group
/// conversation. Starting one posts a signed group-session note
/// (an ordinary encrypted group message carrying a structured
/// group-call payload, so it inherits the group ratchet's member
/// signature); that note is the roster anchor. Join/leave/end are
/// further notes for the same group call id. Media is pairwise
/// mesh: every pair runs the existing 1:1 call machinery with a
/// call id derived from the group call id plus the pair's member
/// keys, so each pair's state is independent.
///
/// This file is the pure core — note codec, roster folding, pair
/// derivation, the cap, and the per-pair mesh coordinator — kept
/// free of views, engines and network so it is unit-testable.
/// `AppModel` owns the engines and the wire.

// MARK: - Note codec

/// One group-call note as carried in a group message's text.
/// Wire text: `twgc1:<kind>:<groupCallIdHex>[:<media>]` where
/// media (`video`/`voice`) is present only on `start`. Anything
/// that does not match exactly is ordinary chat, never a note.
public struct GroupCallNote: Equatable {
    public enum Kind: String, Equatable {
        case start
        case join
        case leave
        case end
    }

    public var kind: Kind
    /// Group call id: hex, 16 bytes, fresh per call.
    public var groupCallId: String
    /// Call media; only meaningful on `start`.
    public var media: CallMedia

    public init(kind: Kind, groupCallId: String, media: CallMedia = .video) {
        self.kind = kind
        self.groupCallId = groupCallId.lowercased()
        self.media = media
    }

    public static let prefix = "twgc1:"

    public var text: String {
        switch kind {
        case .start:
            return "\(Self.prefix)start:\(groupCallId):\(media.rawValue)"
        case .join, .leave, .end:
            return "\(Self.prefix)\(kind.rawValue):\(groupCallId)"
        }
    }

    /// Parses note text, or nil for ordinary chat. Strict on
    /// purpose: a chat message that merely mentions a call must
    /// never move a roster.
    public static func parse(_ text: String?) -> GroupCallNote? {
        guard let text else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix(prefix) else { return nil }
        let parts = trimmed.dropFirst(prefix.count)
            .split(separator: ":", omittingEmptySubsequences: false)
            .map(String.init)
        guard parts.count >= 2, let kind = Kind(rawValue: parts[0]) else { return nil }
        let id = parts[1].lowercased()
        guard id.count == 32, id.allSatisfy({ $0.isHexDigit }) else { return nil }
        switch kind {
        case .start:
            guard parts.count == 3, let media = CallMedia(rawValue: parts[2]) else { return nil }
            return GroupCallNote(kind: kind, groupCallId: id, media: media)
        case .join, .leave, .end:
            guard parts.count == 2 else { return nil }
            return GroupCallNote(kind: kind, groupCallId: id)
        }
    }

    /// A fresh group call id (16 random bytes, hex).
    public static func freshGroupCallId() -> String {
        Data((0..<16).map { _ in UInt8.random(in: UInt8.min...UInt8.max) }).twHex
    }
}

// MARK: - Roster

/// The folded state of one group call, built by applying its
/// notes in timestamp order. The start note anchors the roster;
/// joins and leaves update it; an end note from the starter — or
/// the last person leaving — ends it. Ended rosters keep the
/// peak count and times so the room can show its summary line.
public struct GroupCallRoster: Equatable {
    public static let maxParticipants = 6

    public var groupCallId: String
    public var groupId: String
    public var starterHex: String
    public var media: CallMedia
    public var startedAt: UInt64
    public var endedAt: UInt64?
    /// Current participants, member hexes in join order.
    public var participants: [String]
    /// Most people in the call at once (for the summary line).
    public var peakParticipants: Int

    public init(
        groupCallId: String, groupId: String, starterHex: String,
        media: CallMedia, startedAt: UInt64
    ) {
        self.groupCallId = groupCallId
        self.groupId = groupId
        self.starterHex = starterHex
        self.media = media
        self.startedAt = startedAt
        self.endedAt = nil
        self.participants = [starterHex]
        self.peakParticipants = 1
    }

    public var isLive: Bool { endedAt == nil }
    public var isFull: Bool { participants.count >= Self.maxParticipants }

    /// Whole minutes the call ran (or has run), at least 1 once
    /// it has ended, so a short call still reads plainly.
    public func durationMinutes(now: UInt64) -> Int {
        let end = endedAt ?? now
        guard end > startedAt else { return endedAt == nil ? 0 : 1 }
        let minutes = Int((end - startedAt) / 60)
        return endedAt == nil ? minutes : max(1, minutes)
    }

    /// Plain summary kept in the room after the call ends, e.g.
    /// "Group call · 24 min · 3 people".
    public func summaryLine(now: UInt64) -> String {
        let minutes = durationMinutes(now: now)
        let people = peakParticipants == 1 ? "1 person" : "\(peakParticipants) people"
        return "Group call · \(minutes) min · \(people)"
    }

    /// Banner shown in the room and the living room while live.
    public static let liveBannerText = "Group call going on — Join"

    /// Plain explanation shown when the call is at the cap.
    public static var fullMessage: String {
        "This group call is full — it holds up to \(maxParticipants) people. Someone needs to leave before anyone else can join."
    }

    /// Whether `memberHex` may join: the call is live, they are
    /// not already in it, and it is under the cap.
    public func canJoin(memberHex: String) -> Bool {
        isLive && !participants.contains(memberHex) && !isFull
    }

    /// Applies one note from `senderHex` at `timestamp`. Returns
    /// true when the note changed the roster. Notes for another
    /// call id, joins past the cap, leaves by non-participants
    /// and ends by anyone but the starter are ignored.
    @discardableResult
    public mutating func apply(note: GroupCallNote, senderHex: String, timestamp: UInt64) -> Bool {
        guard note.groupCallId == groupCallId else { return false }
        switch note.kind {
        case .start:
            // The roster already exists (it was created by this
            // note); a repeat start changes nothing.
            return false
        case .join:
            guard isLive, canJoin(memberHex: senderHex) else { return false }
            participants.append(senderHex)
            peakParticipants = max(peakParticipants, participants.count)
            return true
        case .leave:
            guard isLive, participants.contains(senderHex) else { return false }
            participants.removeAll { $0 == senderHex }
            if participants.isEmpty {
                // The last person leaving ends the call.
                endedAt = timestamp
            }
            return true
        case .end:
            guard isLive, senderHex == starterHex else { return false }
            endedAt = timestamp
            return true
        }
    }
}

/// Folds a group's notes (already in timestamp order) into one
/// roster per group call id, in start order. Ordinary chat and
/// notes for calls that never started are skipped.
public enum GroupCallRosters {
    public static func fold(
        notes: [(note: GroupCallNote, senderHex: String, timestamp: UInt64)],
        groupId: String
    ) -> [GroupCallRoster] {
        var rosters: [GroupCallRoster] = []
        var indexById: [String: Int] = [:]
        for entry in notes {
            if entry.note.kind == .start {
                guard indexById[entry.note.groupCallId] == nil else { continue }
                indexById[entry.note.groupCallId] = rosters.count
                rosters.append(GroupCallRoster(
                    groupCallId: entry.note.groupCallId, groupId: groupId,
                    starterHex: entry.senderHex, media: entry.note.media,
                    startedAt: entry.timestamp))
            } else if let index = indexById[entry.note.groupCallId] {
                rosters[index].apply(
                    note: entry.note, senderHex: entry.senderHex,
                    timestamp: entry.timestamp)
            }
        }
        return rosters
    }

    /// The live roster for a group, if one stands.
    public static func liveRoster(in rosters: [GroupCallRoster]) -> GroupCallRoster? {
        rosters.last { $0.isLive }
    }
}

// MARK: - Pair call-id derivation

/// Derives the 1:1 call id for one pair in a group call:
/// SHA256("TWGROUPPAIR\0" || groupCallId || lowMember ||
/// highMember), first 16 bytes. Symmetric in the pair (both
/// sides derive the same id), distinct per pair, and unrelated
/// to any 1:1 call id either side might also have.
public enum GroupCallPairing {
    public static func pairCallId(
        groupCallIdHex: String, memberA: String, memberB: String
    ) -> String? {
        guard let groupCallId = try? TinyWebHex.decode(groupCallIdHex),
              groupCallId.count == 16,
              let a = try? TinyWebHex.decode(memberA), a.count == 32,
              let b = try? TinyWebHex.decode(memberB), b.count == 32,
              memberA.lowercased() != memberB.lowercased() else { return nil }
        let (low, high) = memberA.lowercased() < memberB.lowercased()
            ? (a, b) : (b, a)
        var input = Data("TWGROUPPAIR\0".utf8)
        input.append(groupCallId)
        input.append(low)
        input.append(high)
        return Digests.sha256(input).prefix(16).twHex
    }

    /// The other member of a pair, from one side's view.
    public static func peer(of memberHex: String, inPair pair: (String, String)) -> String? {
        if pair.0 == memberHex { return pair.1 }
        if pair.1 == memberHex { return pair.0 }
        return nil
    }

    /// True when the lexicographically smaller member key makes
    /// the offer. Both sides compute the same answer, so a pair
    /// never has two offerers (no glare) and never none.
    public static func isOfferer(myHex: String, peerHex: String) -> Bool {
        myHex.lowercased() < peerHex.lowercased()
    }

    /// Every pair call id for a roster, keyed by pair call id
    /// with the sorted member pair as the value. Used to route
    /// incoming pair signals to the mesh instead of the 1:1 path.
    public static func pairIndex(roster: GroupCallRoster) -> [String: (String, String)] {
        var index: [String: (String, String)] = [:]
        let members = roster.participants
        for i in members.indices {
            for j in members.indices where j > i {
                let a = members[i], b = members[j]
                if let id = pairCallId(groupCallIdHex: roster.groupCallId, memberA: a, memberB: b) {
                    index[id] = a.lowercased() < b.lowercased() ? (a, b) : (b, a)
                }
            }
        }
        return index
    }
}

// MARK: - Mesh coordinator (per-pair independence)

/// Connection state of one pair inside a group call.
public enum GroupPairState: Equatable {
    case connecting
    case connected
    case reconnecting
    case failed
    case ended
}

/// Owns the per-pair state of one group call for this phone:
/// which pairs exist, which are up, and what joining or a peer
/// leaving means. Dropping or ending one pair never touches the
/// others — that independence is the point of the mesh.
public struct GroupCallMesh: Equatable {
    public var groupCallId: String
    public var myHex: String
    /// Pair state by pair call id.
    public private(set) var pairStates: [String: GroupPairState] = [:]
    /// Peer member hex by pair call id.
    public private(set) var peerByPair: [String: String] = [:]

    public init(groupCallId: String, myHex: String) {
        self.groupCallId = groupCallId
        self.myHex = myHex
    }

    public var pairCallIds: [String] { pairStates.keys.sorted() }
    public var connectedPeerHexes: [String] {
        peerByPair.filter { pairStates[$0.key] == .connected }.map(\.value).sorted()
    }
    /// The call is up for me while at least one pair is not ended.
    public var hasLivePairs: Bool {
        pairStates.values.contains { $0 != .ended && $0 != .failed }
    }
    /// True once every pair has ended or failed: I have left in
    /// effect, whatever the roster says.
    public var allPairsDown: Bool {
        !pairStates.isEmpty && pairStates.values.allSatisfy { $0 == .ended || $0 == .failed }
    }

    /// Pairs I should connect to on joining: one per current
    /// participant other than me. Existing pairs are kept, so
    /// re-running this on a roster update only adds newcomers.
    public mutating func syncRoster(_ roster: GroupCallRoster) -> [(pairCallId: String, peerHex: String, isOfferer: Bool)] {
        var added: [(String, String, Bool)] = []
        for peer in roster.participants where peer != myHex {
            guard let pairId = GroupCallPairing.pairCallId(
                groupCallIdHex: groupCallId, memberA: myHex, memberB: peer)
            else { continue }
            if pairStates[pairId] == nil {
                pairStates[pairId] = .connecting
                peerByPair[pairId] = peer
                added.append((pairId, peer, GroupCallPairing.isOfferer(myHex: myHex, peerHex: peer)))
            }
        }
        // Peers who left: end just their pair.
        for (pairId, peer) in peerByPair where !roster.participants.contains(peer) {
            if pairStates[pairId] != .ended {
                pairStates[pairId] = .ended
            }
        }
        return added.map { (pairCallId: $0.0, peerHex: $0.1, isOfferer: $0.2) }
    }

    /// Records one pair's state change. Only that pair moves;
    /// the group call and every other pair are untouched.
    public mutating func setPairState(pairCallId: String, state: GroupPairState) {
        guard pairStates[pairCallId] != nil else { return }
        pairStates[pairCallId] = state
    }

    /// Ends one pair (peer left, pair failed for good, or I am
    /// leaving). Other pairs keep their state.
    public mutating func endPair(pairCallId: String) {
        guard pairStates[pairCallId] != nil else { return }
        pairStates[pairCallId] = .ended
    }

    /// Ends every pair: I am leaving the group call.
    public mutating func endAllPairs() {
        for key in pairStates.keys { pairStates[key] = .ended }
    }

    public func state(forPeer peerHex: String) -> GroupPairState? {
        guard let pairId = GroupCallPairing.pairCallId(
            groupCallIdHex: groupCallId, memberA: myHex, memberB: peerHex)
        else { return nil }
        return pairStates[pairId]
    }
}

// MARK: - Tiles

/// One video tile in the in-call grid: a participant (or me)
/// with a display name and whether their pair is connected.
public struct GroupCallTile: Equatable, Identifiable {
    public var memberHex: String
    public var name: String
    public var isMe: Bool
    public var isConnected: Bool

    public var id: String { memberHex }

    public init(memberHex: String, name: String, isMe: Bool, isConnected: Bool) {
        self.memberHex = memberHex
        self.name = name
        self.isMe = isMe
        self.isConnected = isConnected
    }

    /// Grid order: me first, then participants in roster order.
    public static func tiles(
        roster: GroupCallRoster, mesh: GroupCallMesh?,
        nameFor: (String) -> String
    ) -> [GroupCallTile] {
        roster.participants.map { member in
            let isMe = member == mesh?.myHex
            let connected = isMe
                || mesh?.state(forPeer: member) == .connected
            return GroupCallTile(
                memberHex: member, name: nameFor(member),
                isMe: isMe, isConnected: connected)
        }
    }

    /// Column count for the tile grid: 1-2 people stack, larger
    /// calls use two columns (three at the 6-person cap reads
    /// better as 2×3 on a phone, so it stays two).
    public static func columnCount(tileCount: Int) -> Int {
        tileCount <= 1 ? 1 : 2
    }
}

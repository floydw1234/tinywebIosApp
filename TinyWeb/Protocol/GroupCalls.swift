import Foundation

/// Group calls (mesh v1): a group call belongs to a group
/// conversation. Starting one posts a signed group-call note
/// as a content-173 record (TWGCALL, signed by the actor's
/// device key, carried in the clear — the design the server
/// and the Android app speak); that note is the roster
/// anchor. Join/leave/end are further records for the same
/// group call id. Media is pairwise mesh: every pair runs
/// the existing 1:1 call machinery with a call id derived
/// from the group call id plus the pair's member keys, so
/// each pair's state is independent.
///
/// The older `twgc1:` text codec below is kept only so
/// thread history written before the record design still
/// renders its note rows; nothing new is posted as text.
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

    public init(kind: Kind, groupCallId: String, media: CallMedia = .voice) {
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

// MARK: - Note records (content type 173)

extension GroupCallNote.Kind {
    /// The kind string the 173 record carries — the same
    /// words the server and the Android app use.
    public var wireString: String {
        switch self {
        case .start: return "started"
        case .join: return "joined"
        case .leave: return "left"
        case .end: return "ended"
        }
    }

    public init?(wireString: String) {
        switch wireString {
        case "started": self = .start
        case "joined": self = .join
        case "left": self = .leave
        case "ended": self = .end
        default: return nil
        }
    }

    /// Deterministic replay order at equal timestamps:
    /// started < joined < left < ended (the Android order,
    /// so both phones fold the same stream identically).
    public var sortRank: Int {
        switch self {
        case .start: return 0
        case .join: return 1
        case .leave: return 2
        case .end: return 3
        }
    }
}

/// One group-call note as a signed record (content type
/// 173, `GroupCallNote` in content.proto fields 1-9 plus
/// the iOS extension field 10): signed by the actor DEVICE
/// key over TWGCALL and carried in the clear — the design
/// the server and the Android app already speak, so an
/// iPhone and a Pixel fold the same notes into the same
/// roster. Field 10 (`media`, start notes only) carries the
/// call media the public API advertises: the box's proto has
/// no such field, and protobuf readers skip unknown fields,
/// while the TWGCALL digest covers fields 1-8 only — so the
/// field is deliberately NOT part of the digest, old readers
/// verify and fold the note exactly as before (defaulting to
/// voice), and new readers fold a video start as video.
public struct GroupCallNoteRecord: Equatable {
    public var groupId: Data // 16 bytes
    public var groupCallId: Data // 16 bytes
    public var kind: String // started | joined | left | ended
    public var actorMemberPubkey: Data
    public var actorDevicePubkey: Data
    public var createdAt: UInt64
    /// Ended notes only: how many people were in at the peak.
    public var participantCount: UInt64
    /// Ended notes only: how long the call ran, in seconds.
    public var durationSeconds: UInt64
    public var signature: Data
    /// Start notes only (field 10, extension): `video` or
    /// `voice`; empty when the writer predates the field.
    public var media: String

    public init(
        groupId: Data = Data(),
        groupCallId: Data = Data(),
        kind: String = "",
        actorMemberPubkey: Data = Data(),
        actorDevicePubkey: Data = Data(),
        createdAt: UInt64 = 0,
        participantCount: UInt64 = 0,
        durationSeconds: UInt64 = 0,
        signature: Data = Data(),
        media: String = ""
    ) {
        self.groupId = groupId
        self.groupCallId = groupCallId
        self.kind = kind
        self.actorMemberPubkey = actorMemberPubkey
        self.actorDevicePubkey = actorDevicePubkey
        self.createdAt = createdAt
        self.participantCount = participantCount
        self.durationSeconds = durationSeconds
        self.signature = signature
        self.media = media
    }

    public func encoded() -> Data {
        var w = ProtobufWriter()
        w.writeBytesField(1, groupId)
        w.writeBytesField(2, groupCallId)
        w.writeStringField(3, kind)
        w.writeBytesField(4, actorMemberPubkey)
        w.writeBytesField(5, actorDevicePubkey)
        w.writeUInt64Field(6, createdAt)
        w.writeUInt64Field(7, participantCount)
        w.writeUInt64Field(8, durationSeconds)
        w.writeBytesField(9, signature)
        // Extension field: skipped by old readers, and excluded
        // from the TWGCALL digest (fields 1-8) so signatures
        // verify identically on the box and older apps.
        w.writeStringField(10, media)
        return w.data
    }

    public init(decoding data: Data) throws {
        self.init()
        var r = ProtobufReader(data)
        while !r.isAtEnd {
            let tag = try r.readTag()
            switch (tag.fieldNumber, tag.wireType) {
            case (1, 2): groupId = try r.readLengthDelimited()
            case (2, 2): groupCallId = try r.readLengthDelimited()
            case (3, 2): kind = String(decoding: try r.readLengthDelimited(), as: UTF8.self)
            case (4, 2): actorMemberPubkey = try r.readLengthDelimited()
            case (5, 2): actorDevicePubkey = try r.readLengthDelimited()
            case (6, 0): createdAt = try r.readVarint()
            case (7, 0): participantCount = try r.readVarint()
            case (8, 0): durationSeconds = try r.readVarint()
            case (9, 2): signature = try r.readLengthDelimited()
            case (10, 2): media = String(decoding: try r.readLengthDelimited(), as: UTF8.self)
            default: try r.skipField(wireType: tag.wireType)
            }
        }
    }
}

/// Building and checking 173 note records, mirroring
/// the missed-note envelope: the record is signed by
/// the DEVICE key over TWGCALL and carried in the
/// clear; the envelope header names the group.
public enum GroupCallNoteRecords {
    public static func buildEnvelope(
        groupId: Data,
        groupCallId: Data,
        kind: GroupCallNote.Kind,
        participantCount: UInt64 = 0,
        durationSeconds: UInt64 = 0,
        media: CallMedia = .voice,
        identity: TinyWebIdentity,
        now: UInt64 = UInt64(Date().timeIntervalSince1970)
    ) throws -> Data {
        var record = GroupCallNoteRecord(
            groupId: groupId,
            groupCallId: groupCallId,
            kind: kind.wireString,
            actorMemberPubkey: identity.member.publicKey,
            actorDevicePubkey: identity.device.publicKey,
            createdAt: now,
            participantCount: kind == .end ? participantCount : 0,
            durationSeconds: kind == .end ? durationSeconds : 0,
            media: kind == .start ? media.rawValue : ""
        )
        record.signature = try SodiumKit.signDetached(
            message: try Digests.groupCallDigest(note: record),
            secretKey: identity.device.secretKey
        )
        let payload = record.encoded()
        let header = EnvelopeHeader(
            version: 1,
            contentType: TinyWebContentType.groupCallNote,
            schemaVersion: 1,
            timestamp: record.createdAt,
            senderPubkey: identity.device.publicKey,
            recipientsPubkey: [],
            groupId: groupId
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

    /// Structure + signature check for a fetched record.
    public static func verify(_ record: GroupCallNoteRecord) -> Bool {
        guard record.groupId.count == 16, record.groupCallId.count == 16,
              GroupCallNote.Kind(wireString: record.kind) != nil,
              record.actorMemberPubkey.count == 32,
              record.actorDevicePubkey.count == 32,
              record.signature.count == 64,
              let digest = try? Digests.groupCallDigest(note: record) else { return false }
        return SodiumKit.verifyDetached(
            signature: record.signature,
            message: digest,
            publicKey: record.actorDevicePubkey
        )
    }

    /// The record inside a note envelope built locally.
    public static func record(inEnvelopeBytes bytes: Data) throws -> GroupCallNoteRecord {
        try GroupCallNoteRecord(decoding: Envelope(decoding: bytes).payloadCiphertext)
    }

    /// Deterministic replay order: time, then kind rank,
    /// then actor — identical on every phone.
    public static func sorted(_ records: [GroupCallNoteRecord]) -> [GroupCallNoteRecord] {
        records.sorted { a, b in
            if a.createdAt != b.createdAt { return a.createdAt < b.createdAt }
            let ra = GroupCallNote.Kind(wireString: a.kind)?.sortRank ?? 4
            let rb = GroupCallNote.Kind(wireString: b.kind)?.sortRank ?? 4
            if ra != rb { return ra < rb }
            return a.actorMemberPubkey.twHex < b.actorMemberPubkey.twHex
        }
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

    /// Folds one group's 173 records into rosters: keeps
    /// only this group's records, checks each signature,
    /// sorts them into the shared replay order, and runs
    /// the same fold as the text era. The start record's
    /// media (extension field 10) folds through; records
    /// without it default to voice-only (.voice).
    public static func fold(
        records: [GroupCallNoteRecord], groupId: String
    ) -> [GroupCallRoster] {
        let mine = GroupCallNoteRecords.sorted(records.filter {
            $0.groupId.twHex == groupId.lowercased()
                && GroupCallNoteRecords.verify($0)
        })
        let notes: [(note: GroupCallNote, senderHex: String, timestamp: UInt64)] =
            mine.compactMap { record in
                guard let kind = GroupCallNote.Kind(wireString: record.kind)
                else { return nil }
                return (
                    note: GroupCallNote(
                        kind: kind, groupCallId: record.groupCallId.twHex,
                        media: CallMedia(rawValue: record.media) ?? .voice),
                    senderHex: record.actorMemberPubkey.twHex,
                    timestamp: record.createdAt
                )
            }
        return fold(notes: notes, groupId: groupId)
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

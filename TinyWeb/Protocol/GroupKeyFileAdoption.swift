import Foundation

/// One family on this phone, as the group-key files see it: the
/// keys that identify its entries and the one file bound to it.
public struct GroupKeyFileOwner: Equatable {
    public var memberHex: String
    public var deviceHex: String
    public var stateFileURL: URL
    /// What this family's file is sealed with.
    public var fileKey: Data

    public init(memberHex: String, deviceHex: String, stateFileURL: URL, fileKey: Data) {
        self.memberHex = memberHex.lowercased()
        self.deviceHex = deviceHex.lowercased()
        self.stateFileURL = stateFileURL
        self.fileKey = fileKey
    }
}

/// Moves group keys out of the unbound file.
///
/// Earlier builds gave the unsuffixed file to whichever family was
/// active at launch, so it can hold several families' keys, and one
/// family's keys can be split between it and that family's own file.
/// Every family now has exactly one file, named by its id. This
/// merges the unbound file into those files once and removes it.
///
/// Nothing is dropped: an entry goes to the family it provably
/// belongs to, and one that names no family on this phone goes to
/// every family. The unbound file is removed only after every
/// family's file was written and read back; any failure throws with
/// it still in place, and running again is safe.
public enum GroupKeyFileAdoption {
    public enum Failure: Error, Equatable {
        case readBackMismatch
    }

    /// Returns false when there is no unbound file (nothing to do).
    @discardableResult
    public static func adopt(unboundFile: URL, owners: [GroupKeyFileOwner]) throws -> Bool {
        guard !owners.isEmpty,
              let unbound = try GroupSessionFile.read(unboundFile, keys: owners.map(\.fileKey))?.state
        else { return false }
        // Read everything before writing anything: an unreadable
        // family file must stop this, never be taken as empty.
        let merged = try owners.map { owner in
            let own = try GroupSessionFile.read(owner.stateFileURL, keys: [owner.fileKey])?.state
                ?? GroupSessionStoreFile()
            return merge(unbound: unbound, into: own, for: owner, among: owners)
        }
        for (owner, file) in zip(owners, merged) {
            try GroupSessionFile.write(file, to: owner.stateFileURL, key: owner.fileKey)
            guard try GroupSessionFile.read(owner.stateFileURL, keys: [owner.fileKey])?.state == file
            else { throw Failure.readBackMismatch }
        }
        try FileManager.default.removeItem(at: unboundFile)
        return true
    }

    static func merge(
        unbound: GroupSessionStoreFile, into own: GroupSessionStoreFile,
        for owner: GroupKeyFileOwner, among owners: [GroupKeyFileOwner]
    ) -> GroupSessionStoreFile {
        var result = own
        func members(_ groupId: String) -> Set<String> {
            Set((unbound.groupState[groupId]?.membersKey ?? "").lowercased()
                .split(separator: ",").map(String.init))
        }
        /// True when the entry is this family's, or no family's.
        func isOurs(_ matches: (GroupKeyFileOwner) -> Bool) -> Bool {
            matches(owner) || !owners.contains(where: matches)
        }
        func isOurs(_ session: StoredGroupSession) -> Bool {
            if session.direction == "own" {
                return isOurs { $0.deviceHex == session.senderDevice.lowercased() }
            }
            let groupMembers = members(session.groupId)
            return isOurs { groupMembers.contains($0.memberHex) }
        }

        for (id, session) in unbound.sessions where isOurs(session) {
            result.sessions[id] = result.sessions[id].map { combine($0, session) } ?? session
        }
        for (groupId, state) in unbound.groupState {
            let groupMembers = members(groupId)
            guard isOurs({ groupMembers.contains($0.memberHex) }) else { continue }
            var adopted = state
            // Only this device's own session may be sent with.
            if let sending = state.ownSessionId,
               unbound.sessions[sending]?.senderDevice.lowercased() != owner.deviceHex {
                adopted.ownSessionId = nil
            }
            guard var current = result.groupState[groupId] else {
                result.groupState[groupId] = adopted
                continue
            }
            // A session made for a different member list must not
            // be sent with again; the next send starts a fresh one.
            if current.ownSessionId == nil, current.membersKey == adopted.membersKey {
                current.ownSessionId = adopted.ownSessionId
                result.groupState[groupId] = current
            }
        }
        for (key, text) in unbound.plaintextCache where result.plaintextCache[key] == nil {
            // "<session>:<sender member>:<index>"
            let parts = key.split(separator: ":").map(String.init)
            if let session = parts.first.flatMap({ unbound.sessions[$0] }) {
                guard isOurs(session) else { continue }
            } else if parts.count == 3 {
                // Its session is gone; only the sender is known.
                guard isOurs({ $0.memberHex == parts[1].lowercased() }) else { continue }
            }
            result.plaintextCache[key] = text
        }
        return result
    }

    /// Two copies of one session, as one that can read whatever
    /// either could. Received copies start from the same root, so
    /// the one that advanced less derives the other's later keys.
    /// Our own sending copy keeps the one that advanced more: an
    /// index is never encrypted with twice.
    private static func combine(
        _ a: StoredGroupSession, _ b: StoredGroupSession
    ) -> StoredGroupSession {
        let aIsBase = a.direction == "own" ? a.nextIndex >= b.nextIndex : a.nextIndex <= b.nextIndex
        var base = aIsBase ? a : b
        let other = aIsBase ? b : a
        base.skipped.merge(other.skipped) { mine, _ in mine }
        base.sentKeys.merge(other.sentKeys) { mine, _ in mine }
        let earliest = a.opensFrom.index <= b.opensFrom.index ? a : b
        base.firstKey = earliest.opensFrom.chainKey
        base.firstIndex = earliest.opensFrom.index
        base.savedFrom = earliest.savedFrom
        return base
    }
}

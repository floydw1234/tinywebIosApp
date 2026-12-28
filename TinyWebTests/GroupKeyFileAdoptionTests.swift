import Foundation
import XCTest
@testable import TinyWeb

/// Adoption of the unbound group-key file into per-family files.
final class GroupKeyFileAdoptionTests: XCTestCase {
    private var directory: URL!
    private var base: URL { directory.appendingPathComponent("keys.json") }
    private var ay: GroupKeyFileOwner { owner("A", member: "aa01", device: "aad1") }
    private var bee: GroupKeyFileOwner { owner("B", member: "bb01", device: "bbd1") }

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("tw-adopt-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: directory) }

    private func owner(_ id: String, member: String, device: String) -> GroupKeyFileOwner {
        GroupKeyFileOwner(
            memberHex: member, deviceHex: device,
            stateFileURL: directory.appendingPathComponent("keys-\(id).json"),
            fileKey: GroupSessionFile.key(deviceSeed: Data(device.utf8)))
    }

    private func session(
        _ id: String, group: String, device: String = "ffd1", direction: String = "received",
        next: UInt64 = 0, skipped: [String: String] = [:], sent: [String: String] = [:]
    ) -> StoredGroupSession {
        StoredGroupSession(
            sessionId: id, groupId: group, senderMember: "ff01", senderDevice: device,
            direction: direction, chainKey: "chain-\(id)-\(next)", nextIndex: next,
            skipped: skipped, sentKeys: sent, createdAt: 1)
    }

    private func file(
        _ sessions: [StoredGroupSession], groups: [String: GroupMembershipState] = [:],
        cache: [String: String] = [:]
    ) -> GroupSessionStoreFile {
        var file = GroupSessionStoreFile()
        for item in sessions { file.sessions[item.sessionId] = item }
        file.groupState = groups
        file.plaintextCache = cache
        return file
    }

    private func write(_ file: GroupSessionStoreFile, _ url: URL) throws {
        try JSONEncoder().encode(file).write(to: url)
    }

    private func read(_ url: URL) throws -> GroupSessionStoreFile {
        try XCTUnwrap(GroupSessionFile.read(url, keys: [ay.fileKey, bee.fileKey])).state
    }

    /// Both families wrote into the shared file (launches with
    /// either active): each gets its own entries and not the other's.
    func testMixedFileIsSplitByOwner() throws {
        try write(file(
            [session("ownA", group: "gA", device: "aad1", direction: "own", next: 3),
             session("ownB", group: "gB", device: "bbd1", direction: "own", next: 2),
             session("recvA", group: "gA"), session("recvB", group: "gB")],
            groups: ["gA": .init(membersKey: "aa01,ff01", ownSessionId: "ownA"),
                     "gB": .init(membersKey: "bb01,ff01", ownSessionId: "ownB")],
            cache: ["recvA:ff01:0": "hi A", "recvB:ff01:0": "hi B"]), base)

        XCTAssertTrue(try GroupKeyFileAdoption.adopt(unboundFile: base, owners: [ay, bee]))

        let a = try read(ay.stateFileURL), b = try read(bee.stateFileURL)
        XCTAssertEqual(Set(a.sessions.keys), ["ownA", "recvA"])
        XCTAssertEqual(Set(b.sessions.keys), ["ownB", "recvB"])
        XCTAssertEqual(a.groupState["gA"]?.ownSessionId, "ownA")
        XCTAssertNil(a.groupState["gB"])
        XCTAssertEqual(a.plaintextCache, ["recvA:ff01:0": "hi A"])
        XCTAssertEqual(b.plaintextCache, ["recvB:ff01:0": "hi B"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: base.path))
        XCTAssertFalse(try GroupKeyFileAdoption.adopt(unboundFile: base, owners: [ay, bee]))
    }

    /// One family split across both files (founded, then relaunched):
    /// the merged session reads what either copy could, and an own
    /// index is never reused.
    func testSplitFamilyIsRejoined() throws {
        try write(file(
            [session("own", group: "g", device: "aad1", direction: "own", next: 5, sent: ["4": "k4"]),
             session("recv", group: "g", next: 1)],
            groups: ["g": .init(membersKey: "aa01", ownSessionId: "own")],
            cache: ["recv:ff01:0": "first"]), base)
        try write(file(
            [session("own", group: "g", device: "aad1", direction: "own", next: 2, sent: ["1": "k1"]),
             session("recv", group: "g", next: 7, skipped: ["3": "k3"]),
             session("early", group: "g")],
            cache: ["recv:ff01:6": "seventh"]), ay.stateFileURL)

        try GroupKeyFileAdoption.adopt(unboundFile: base, owners: [ay])

        let a = try read(ay.stateFileURL)
        XCTAssertEqual(Set(a.sessions.keys), ["own", "recv", "early"])
        XCTAssertEqual(a.sessions["own"]?.nextIndex, 5)
        XCTAssertEqual(a.sessions["own"]?.chainKey, "chain-own-5")
        XCTAssertEqual(a.sessions["own"]?.sentKeys, ["1": "k1", "4": "k4"])
        XCTAssertEqual(a.sessions["recv"]?.nextIndex, 1)
        XCTAssertEqual(a.sessions["recv"]?.skipped, ["3": "k3"])
        XCTAssertEqual(a.plaintextCache, ["recv:ff01:0": "first", "recv:ff01:6": "seventh"])
        XCTAssertEqual(a.groupState["g"]?.ownSessionId, "own")
    }

    /// Entries naming no family on this phone are kept by every
    /// family: never dropped because they could not be attributed.
    func testUnattributableEntriesAreNeverDropped() throws {
        try write(file([session("mystery", group: "unknown")], cache: ["gone:ee01:0": "text"]), base)
        try GroupKeyFileAdoption.adopt(unboundFile: base, owners: [ay, bee])
        for owner in [ay, bee] {
            let file = try read(owner.stateFileURL)
            XCTAssertNotNil(file.sessions["mystery"])
            XCTAssertEqual(file.plaintextCache["gone:ee01:0"], "text")
        }
    }

    /// Two families in one group: both can read it, and neither may
    /// send with the other's session or an outdated member list.
    func testSharedGroupNeverSendsWithAnotherFamilysSession() throws {
        try write(file(
            [session("ownA", group: "g", device: "aad1", direction: "own")],
            groups: ["g": .init(membersKey: "aa01,bb01", ownSessionId: "ownA")]), base)
        try write(file([], groups: ["g": .init(membersKey: "aa01,bb01,cc01")]), ay.stateFileURL)
        try GroupKeyFileAdoption.adopt(unboundFile: base, owners: [ay, bee])
        XCTAssertNil(try read(bee.stateFileURL).groupState["g"]?.ownSessionId)
        XCTAssertNil(try read(bee.stateFileURL).sessions["ownA"])
        XCTAssertNil(try read(ay.stateFileURL).groupState["g"]?.ownSessionId)
        XCTAssertNotNil(try read(ay.stateFileURL).sessions["ownA"])
    }

    /// An unreadable file stops adoption with every file untouched.
    func testUnreadableFileChangesNothing() throws {
        let shared = file([session("recv", group: "g")])
        try write(shared, base)
        try Data("not json".utf8).write(to: bee.stateFileURL)
        XCTAssertThrowsError(try GroupKeyFileAdoption.adopt(unboundFile: base, owners: [ay, bee]))
        XCTAssertEqual(try read(base), shared)
        XCTAssertFalse(FileManager.default.fileExists(atPath: ay.stateFileURL.path))
        XCTAssertEqual(try Data(contentsOf: bee.stateFileURL), Data("not json".utf8))
    }

    /// The unbound file as this build leaves it: sealed by whichever
    /// family was made first, whoever is on screen now. Each family's
    /// own file ends up sealed for that family alone.
    func testASealedFileIsAdoptedWhoeverSealedIt() throws {
        let shared = file([session("recv", group: "g")], cache: ["recv:ff01:0": "hi"])
        try GroupSessionFile.write(shared, to: base, key: bee.fileKey)
        XCTAssertTrue(try GroupKeyFileAdoption.adopt(unboundFile: base, owners: [ay, bee]))
        XCTAssertEqual(try GroupSessionFile.read(ay.stateFileURL, keys: [ay.fileKey])?.state, shared)
        XCTAssertThrowsError(try GroupSessionFile.read(ay.stateFileURL, keys: [bee.fileKey]))
    }

    func testNoFamiliesLeavesTheFileAlone() throws {
        try write(file([session("recv", group: "g")]), base)
        XCTAssertFalse(try GroupKeyFileAdoption.adopt(unboundFile: base, owners: []))
        XCTAssertTrue(FileManager.default.fileExists(atPath: base.path))
    }
}

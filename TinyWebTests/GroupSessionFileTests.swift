import Foundation
import XCTest
@testable import TinyWeb

/// Group chat state at rest: sealed for this phone, with what an
/// older build left carried over.
final class GroupSessionFileTests: XCTestCase {
    private var url: URL!
    private var identity: TinyWebIdentity!

    override func setUpWithError() throws {
        _ = SodiumKit.initialize()
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("tw-sealed-\(UUID().uuidString).json")
        identity = try TinyWebIdentity(
            member: SodiumKit.generateSignKeyPair(), device: SodiumKit.generateSignKeyPair())
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: url)
        try? FileManager.default.removeItem(at: url.appendingPathExtension("unreadable"))
    }

    private func manager(_ who: @escaping () throws -> TinyWebIdentity) -> GroupSessionManager {
        GroupSessionManager(identityProvider: who, stateFileURL: url)
    }

    private func olderBuildsFile() throws -> GroupSessionStoreFile {
        var file = GroupSessionStoreFile()
        file.sessions["aa"] = StoredGroupSession(
            sessionId: "aa", groupId: "bb", senderMember: "cc", senderDevice: "dd",
            direction: "own", chainKey: "secret-chain", nextIndex: 4, createdAt: 1)
        file.groupState["bb"] = GroupMembershipState(membersKey: "cc", ownSessionId: "aa")
        file.plaintextCache["aa:cc:3"] = "see you at the lake"
        try JSONEncoder().encode(file).write(to: url)
        return file
    }

    private func key(_ who: TinyWebIdentity) -> Data {
        GroupSessionFile.key(deviceSeed: who.device.seed)
    }

    /// The first use after an update: everything is still there, and
    /// nothing of it can be read from the file any more.
    func testAnOlderBuildsFileIsCarriedOverAndSealed() throws {
        let before = try olderBuildsFile()
        let who = identity!
        XCTAssertEqual(manager { who }.currentOwnSessionId(groupIdHex: "bb"), "aa")

        let raw = try Data(contentsOf: url)
        for secret in ["lake", "secret-chain", "plaintextCache"] {
            XCTAssertNil(raw.range(of: Data(secret.utf8)), secret)
        }
        let found = try XCTUnwrap(GroupSessionFile.read(url, keys: [key(who)]))
        XCTAssertTrue(found.sealed)
        XCTAssertEqual(found.state, before)
        XCTAssertEqual(manager { who }.currentOwnSessionId(groupIdHex: "bb"), "aa", "next launch")
    }

    func testAnotherPhoneCannotOpenIt() throws {
        try GroupSessionFile.write(olderBuildsFile(), to: url, key: key(identity))
        let other = try SodiumKit.generateSignKeyPair()
        XCTAssertThrowsError(try GroupSessionFile.read(
            url, keys: [GroupSessionFile.key(deviceSeed: other.seed)]))
    }

    /// Woken before the phone's first unlock, the keys are out of
    /// reach: the file is left as it is and read once they are back.
    func testKeysOutOfReachNeverCostTheFile() throws {
        try GroupSessionFile.write(olderBuildsFile(), to: url, key: key(identity))
        let before = try Data(contentsOf: url)
        var locked = true
        let who = identity!
        let sessions = manager {
            if locked { throw EnrollmentError.keysNotLoaded }
            return who
        }
        XCTAssertNil(sessions.currentOwnSessionId(groupIdHex: "bb"))
        sessions.noteGroupMembers(groupIdHex: "bb", membersHex: ["zz"])
        XCTAssertEqual(try Data(contentsOf: url), before)
        locked = false
        XCTAssertEqual(sessions.currentOwnSessionId(groupIdHex: "bb"), "aa")
    }

    /// A damaged file is set aside, not written over.
    func testADamagedFileIsKeptAside() throws {
        try Data("not json".utf8).write(to: url)
        let who = identity!
        let sessions = manager { who }
        sessions.noteGroupMembers(groupIdHex: "bb", membersHex: ["cc"])
        XCTAssertEqual(
            try Data(contentsOf: url.appendingPathExtension("unreadable")), Data("not json".utf8))
        XCTAssertEqual(
            try GroupSessionFile.read(url, keys: [key(who)])?.state.groupState["bb"]?.membersKey, "cc")
    }

    func testLeavingAFamilyNeedsNoKeys() throws {
        try GroupSessionFile.write(olderBuildsFile(), to: url, key: key(identity))
        try manager { throw EnrollmentError.keysNotLoaded }.resetAllState()
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }
}

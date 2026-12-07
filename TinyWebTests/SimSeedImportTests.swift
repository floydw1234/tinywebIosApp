#if DEBUG
import XCTest
@testable import TinyWeb

/// DEBUG-only lab seed import: building a `FamilyRecord` from a
/// fixture `tw-lab-seed.json` (invented seeds only) and refusing
/// a fixture whose stated pubkeys do not match the seeds.
final class SimSeedImportTests: XCTestCase {

    override func setUp() {
        super.setUp()
        SodiumKit.initialize()
    }

    // Invented seeds: 32 bytes of 0x11 (member) and 0x22 (device).
    private let memberSeedHex = String(repeating: "11", count: 32)
    private let deviceSeedHex = String(repeating: "22", count: 32)

    private func derivedPubkeys() throws -> (member: String, device: String) {
        let member = try SodiumKit.signKeyPair(seed: try TinyWebHex.decode(memberSeedHex))
        let device = try SodiumKit.signKeyPair(seed: try TinyWebHex.decode(deviceSeedHex))
        return (member.publicKey.twHex, device.publicKey.twHex)
    }

    private func fixtureData(
        memberPubkey: String? = nil, devicePubkey: String? = nil
    ) throws -> Data {
        let derived = try derivedPubkeys()
        let json = """
            {
              "username": "sim-iphone-a",
              "memberSeedHex": "\(memberSeedHex)",
              "deviceSeedHex": "\(deviceSeedHex)",
              "memberPubkey": "\(memberPubkey ?? derived.member)",
              "devicePubkey": "\(devicePubkey ?? derived.device)",
              "nodeURLString": "https://100.122.205.122:8443"
            }
            """
        return Data(json.utf8)
    }

    func testRecordFromFixtureJSONMatchesDerivedPubkeysAndRoundTrips() throws {
        let derived = try derivedPubkeys()
        let record = try SimSeedImporter.record(fromJSONData: try fixtureData())

        XCTAssertEqual(record.meta.memberPubkey, derived.member)
        XCTAssertEqual(record.meta.devicePubkey, derived.device)
        XCTAssertEqual(record.meta.phase, .enrolled)
        XCTAssertEqual(record.meta.displayName, "sim-iphone-a")
        XCTAssertEqual(record.meta.deviceLabel, "simulator")
        XCTAssertEqual(record.nodeURLString, "https://100.122.205.122:8443")
        XCTAssertEqual(record.memberSeed, try TinyWebHex.decode(memberSeedHex))
        XCTAssertEqual(record.deviceSeed, try TinyWebHex.decode(deviceSeedHex))

        let state = FamilyPersistedState(
            families: [record], activeFamilyId: record.id)
        let data = try JSONEncoder().encode(state)
        let decoded = try JSONDecoder().decode(FamilyPersistedState.self, from: data)
        XCTAssertEqual(decoded, state)
        XCTAssertEqual(decoded.families.first, record)
    }

    func testMismatchedMemberPubkeyFixtureIsRefused() throws {
        let derived = try derivedPubkeys()
        let zeros = String(repeating: "00", count: 32)
        XCTAssertThrowsError(
            try SimSeedImporter.record(fromJSONData: try fixtureData(memberPubkey: zeros))
        ) { error in
            XCTAssertEqual(
                error as? SimSeedImportError,
                .memberPubkeyMismatch(stated: zeros, derived: derived.member))
        }
    }

    func testMismatchedDevicePubkeyFixtureIsRefused() throws {
        let derived = try derivedPubkeys()
        let zeros = String(repeating: "00", count: 32)
        XCTAssertThrowsError(
            try SimSeedImporter.record(fromJSONData: try fixtureData(devicePubkey: zeros))
        ) { error in
            XCTAssertEqual(
                error as? SimSeedImportError,
                .devicePubkeyMismatch(stated: zeros, derived: derived.device))
        }
    }

    func testImportIfPresentImportsRenamesAndIsIdempotent() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("tw-sim-seed-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try fixtureData().write(
            to: directory.appendingPathComponent(SimSeedImporter.seedFileName))
        let store = FamilyStore.inMemory(legacyStore: nil)

        let first = SimSeedImporter.importIfPresent(
            documentsDirectory: directory, familyStore: store)
        guard case .imported = first else {
            return XCTFail("expected .imported, got \(first)")
        }
        XCTAssertEqual(store.families.count, 1)
        XCTAssertEqual(store.activeRecord?.meta.phase, .enrolled)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: directory.appendingPathComponent(SimSeedImporter.seedFileName).path))
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: directory.appendingPathComponent(SimSeedImporter.importedFileName).path))

        // Renamed away, so a relaunch finds nothing to import.
        XCTAssertEqual(
            SimSeedImporter.importIfPresent(documentsDirectory: directory, familyStore: store),
            .noSeedFile)

        // A fresh copy of the file for an already-stored member is skipped.
        try fixtureData().write(
            to: directory.appendingPathComponent(SimSeedImporter.seedFileName))
        guard case .alreadyPresent = SimSeedImporter.importIfPresent(
            documentsDirectory: directory, familyStore: store) else {
            return XCTFail("expected .alreadyPresent")
        }
        XCTAssertEqual(store.families.count, 1)
    }

    func testImportIfPresentLeavesMismatchedFileInPlaceAndStoresNothing() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("tw-sim-seed-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let zeros = String(repeating: "00", count: 32)
        try fixtureData(memberPubkey: zeros).write(
            to: directory.appendingPathComponent(SimSeedImporter.seedFileName))
        let store = FamilyStore.inMemory(legacyStore: nil)

        guard case .failed = SimSeedImporter.importIfPresent(
            documentsDirectory: directory, familyStore: store) else {
            return XCTFail("expected .failed")
        }
        XCTAssertTrue(store.families.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: directory.appendingPathComponent(SimSeedImporter.seedFileName).path))
    }
}
#endif

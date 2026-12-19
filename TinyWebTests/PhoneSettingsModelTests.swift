import XCTest
@testable import TinyWeb

/// What this phone shares of its place and how it backs its key up:
/// what it sends and shows, whichever class holds the code. Devices are
/// in DeviceRevokeTests and recovery in BackupKeyTests.
final class PhoneSettingsModelTests: XCTestCase {
    private let other = String(repeating: "bb", count: 32)

    // MARK: Location

    @MainActor
    func testTurningSharingOffTellsTheBoxToForget() async throws {
        let box = PretendBox()
        let (model, me) = try await box.phone()
        let familyId = try XCTUnwrap(model.activeFamilyId)
        defer { FamilyStateManifest.eraseFamilyDurableState(defaults: .standard, familyId: familyId) }
        try box.answer("/locations", "locations", [
            NodeLocation(member_pubkey: me, latitude: 1, longitude: 2, accuracy: 3, updated_at: 5),
            NodeLocation(member_pubkey: other, latitude: 1, longitude: 2, accuracy: 3, updated_at: 5)])
        await model.loadLocations()
        XCTAssertEqual(model.locationPreferences.mode, .off)
        XCTAssertNotNil(model.location(forMemberHex: me))

        await model.setLocationSharing(mode: .whenInUse, precise: true)
        XCTAssertEqual(model.locationPreferences.mode, .whenInUse)
        XCTAssertEqual(model.locationSharingStore.load(familyId: familyId).mode, .whenInUse)
        XCTAssertTrue(box.sent.isEmpty, "choosing to share sends nothing by itself")

        await model.setLocationSharing(mode: .off, precise: true)
        XCTAssertEqual(model.locationSharingStore.load(familyId: familyId).mode, .off)
        XCTAssertEqual(box.sent.count, 1)
        let record = try Locations.location(inEnvelopeBytes: XCTUnwrap(box.sent.first).body)
        XCTAssertTrue(record.sharingOff)
        XCTAssertEqual(model.locations.map(\.member_pubkey), [other])
    }

    @MainActor
    func testAFixIsSentOnlyWhileSharingAndRoundedWhenAsked() async throws {
        let box = PretendBox()
        let model = try await box.phone().model
        try XCTSkipIf(model.locationPublisher.isDenied, "this phone denies TinyWeb location")
        let familyId = try XCTUnwrap(model.activeFamilyId)
        defer { FamilyStateManifest.eraseFamilyDurableState(defaults: .standard, familyId: familyId) }
        await model.publishCurrentLocation(latitude: 37.7749, longitude: -122.4194, accuracy: 5)
        XCTAssertTrue(box.sent.isEmpty)
        await model.setLocationSharing(mode: .always, precise: false)
        await model.publishCurrentLocation(latitude: 37.7749, longitude: -122.4194, accuracy: 5)
        let record = try Locations.location(inEnvelopeBytes: XCTUnwrap(box.sent.first).body)
        XCTAssertFalse(record.sharingOff)
        XCTAssertEqual(
            record.latitude, Locations.approximate(latitude: 37.7749, longitude: -122.4194).latitude,
            accuracy: 1e-9)
        box.broken = ["/content/submit"]
        model.warningMessage = nil
        await model.publishCurrentLocation(latitude: 1, longitude: 2, accuracy: 5)
        XCTAssertEqual(model.warningMessage?.hasPrefix("Could not share your location."), true)
    }

    // MARK: The backup key

    @MainActor
    func testABackupKeyIsNotDoneUntilItsFileIsSaved() async throws {
        let box = PretendBox()
        let model = try await box.phone().model
        await model.createBackupKey(passphrase: "")
        XCTAssertEqual(model.backupKeyError, "Choose a passphrase for your backup file.")
        XCTAssertTrue(box.sent.isEmpty)

        await model.createBackupKey(passphrase: "open sesame")
        XCTAssertNil(model.backupKeyError)
        XCTAssertEqual(box.sent.map(\.what), ["POST /members/backup-key"])
        XCTAssertTrue(model.backupFileSavePending)
        let data = try XCTUnwrap(model.pendingBackupFileData)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(model.pendingBackupFileURL)), data)
        let keys = try TinyWebBackupFile.decoded(from: data).decrypt(passphrase: "open sesame")
        XCTAssertEqual(keys.member.publicKey.twHex, model.myPubkeyHex)

        box.answer("/members/backup-key", #"{"backup_pubkey":"\#(other)","updated_at":5}"#)
        await model.confirmBackupFileSaved()
        XCTAssertFalse(model.backupFileSavePending)
        XCTAssertNil(model.pendingBackupFileURL)
        XCTAssertEqual(model.backupKeyStatus?.isRegistered, true)
        XCTAssertFalse(model.isBackupKeyBusy)
    }

    @MainActor
    func testLeavingTheScreenForgetsAnUnsavedBackupFile() async throws {
        let box = PretendBox()
        let model = try await box.phone().model
        await model.createBackupKey(passphrase: "open sesame")
        let url = try XCTUnwrap(model.pendingBackupFileURL)
        model.leaveScreen()
        XCTAssertFalse(model.backupFileSavePending)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    @MainActor
    func testABackupKeyIsRemovedOrSaysWhyNot() async throws {
        let box = PretendBox()
        let model = try await box.phone().model
        box.broken = ["/members/backup-key"]
        await model.removeBackupKey()
        XCTAssertNotNil(model.backupKeyError)
        box.broken = []
        await model.removeBackupKey()
        XCTAssertEqual(box.sent.map(\.what), ["DELETE /members/backup-key"])
        XCTAssertNil(model.backupKeyError)
        XCTAssertEqual(model.backupKeyStatus?.isRegistered, false)
    }
}

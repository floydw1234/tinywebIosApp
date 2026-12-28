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
        await model.location.loadLocations()
        XCTAssertEqual(model.location.locationPreferences.mode, .off)
        XCTAssertNotNil(model.location.location(forMemberHex: me))

        await model.location.setLocationSharing(mode: .whenInUse, precise: true)
        XCTAssertEqual(model.location.locationPreferences.mode, .whenInUse)
        XCTAssertEqual(model.locationSharingStore.load(familyId: familyId).mode, .whenInUse)
        XCTAssertTrue(box.sent.isEmpty, "choosing to share sends nothing by itself")

        await model.location.setLocationSharing(mode: .off, precise: true)
        XCTAssertEqual(model.locationSharingStore.load(familyId: familyId).mode, .off)
        XCTAssertEqual(box.sent.count, 1)
        let record = try Locations.location(inEnvelopeBytes: XCTUnwrap(box.sent.first).body)
        XCTAssertTrue(record.sharingOff)
        XCTAssertEqual(model.location.locations.map(\.member_pubkey), [other])
    }

    @MainActor
    func testAFixIsSentOnlyWhileSharingAndRoundedWhenAsked() async throws {
        let box = PretendBox()
        let model = try await box.phone().model
        try XCTSkipIf(model.locationPublisher.isDenied, "this phone denies TinyWeb location")
        let familyId = try XCTUnwrap(model.activeFamilyId)
        defer { FamilyStateManifest.eraseFamilyDurableState(defaults: .standard, familyId: familyId) }
        await model.location.publishCurrentLocation(latitude: 37.7749, longitude: -122.4194, accuracy: 5)
        XCTAssertTrue(box.sent.isEmpty)
        await model.location.setLocationSharing(mode: .always, precise: false)
        await model.location.publishCurrentLocation(latitude: 37.7749, longitude: -122.4194, accuracy: 5)
        let record = try Locations.location(inEnvelopeBytes: XCTUnwrap(box.sent.first).body)
        XCTAssertFalse(record.sharingOff)
        XCTAssertEqual(
            record.latitude, Locations.approximate(latitude: 37.7749, longitude: -122.4194).latitude,
            accuracy: 1e-9)
        box.broken = ["/content/submit"]
        model.warningMessage = nil
        await model.location.publishCurrentLocation(latitude: 1, longitude: 2, accuracy: 5)
        XCTAssertEqual(model.warningMessage?.hasPrefix("Could not share your location."), true)
    }

    // MARK: The backup key

    @MainActor
    func testABackupKeyIsNotDoneUntilItsFileIsSaved() async throws {
        let box = PretendBox()
        let model = try await box.phone().model
        await model.backup.createBackupKey(passphrase: "")
        XCTAssertEqual(model.backup.backupKeyError, "Choose a passphrase for your backup file.")
        XCTAssertTrue(box.sent.isEmpty)

        for short in ["a", "eleven char", "horse            "] {
            await model.backup.createBackupKey(passphrase: short)
            XCTAssertEqual(
                model.backup.backupKeyError,
                "Use at least twelve characters. A few words you will remember work well.", short)
        }
        await model.backup.createBackupKey(passphrase: "open sesame please")
        XCTAssertNil(model.backup.backupKeyError)
        XCTAssertEqual(box.sent.map(\.what), ["POST /members/backup-key"])
        XCTAssertTrue(model.backup.backupFileSavePending)
        let data = try XCTUnwrap(model.backup.pendingBackupFileData)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(model.backup.pendingBackupFileURL)), data)
        let keys = try TinyWebBackupFile.decoded(from: data).decrypt(passphrase: "open sesame please")
        XCTAssertEqual(keys.member.publicKey.twHex, model.myPubkeyHex)

        box.answer("/members/backup-key", #"{"backup_pubkey":"\#(other)","updated_at":5}"#)
        await model.backup.confirmBackupFileSaved()
        XCTAssertFalse(model.backup.backupFileSavePending)
        XCTAssertNil(model.backup.pendingBackupFileURL)
        XCTAssertEqual(model.backup.backupKeyStatus?.isRegistered, true)
        XCTAssertFalse(model.backup.isBackupKeyBusy)
    }

    @MainActor
    func testLeavingTheScreenForgetsAnUnsavedBackupFile() async throws {
        let box = PretendBox()
        let model = try await box.phone().model
        await model.backup.createBackupKey(passphrase: "open sesame please")
        let url = try XCTUnwrap(model.backup.pendingBackupFileURL)
        model.leaveScreen()
        XCTAssertFalse(model.backup.backupFileSavePending)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    @MainActor
    func testABackupKeyIsRemovedOrSaysWhyNot() async throws {
        let box = PretendBox()
        let model = try await box.phone().model
        box.broken = ["/members/backup-key"]
        await model.backup.removeBackupKey()
        XCTAssertNotNil(model.backup.backupKeyError)
        box.broken = []
        await model.backup.removeBackupKey()
        XCTAssertEqual(box.sent.map(\.what), ["DELETE /members/backup-key"])
        XCTAssertNil(model.backup.backupKeyError)
        XCTAssertEqual(model.backup.backupKeyStatus?.isRegistered, false)
    }
}

import Combine
import Foundation

/// What the backup key needs from the family it belongs to.
@MainActor
protocol BackupHost: FeatureHost {
    var isOnScreen: Bool { get }
    var configuration: TinyWebClientConfiguration { get }
    var familyStore: FamilyStore { get }
    func currentEnrollmentManager() -> EnrollmentManager
    func newFamilyRecord(
        nodeURL: URL, tempStore: InMemoryEnrollmentStore, kind: FamilyKind?
    ) throws -> FamilyRecord
    func switchFamily(id: String) async
}

extension AppModel: BackupHost {}

/// The person's backup key in one family (brief BK2): making it, saving
/// its file, and coming back on a new phone with it.
@MainActor
public final class BackupModel: ObservableObject, FeatureModel {
    weak var host: (any BackupHost)?
    var featureHost: (any FeatureHost)? { host }

    /// The box's registered backup-key state; nil until loaded.
    @Published public private(set) var backupKeyStatus: BackupKeyStatus?
    /// Plain-words failure for the Backup key section; nil when
    /// the last backup action worked.
    @Published public private(set) var backupKeyError: String?
    /// True while a backup-key load/create/remove is in flight.
    @Published public private(set) var isBackupKeyBusy: Bool = false
    /// The newly made backup file that still has to be saved.
    /// Non-nil means registration happened but the save step is
    /// outstanding: success is only declared once the member
    /// confirms the file is saved.
    @Published public private(set) var pendingBackupFileData: Data?
    /// On-disk copy of the pending backup file for ShareLink.
    @Published public private(set) var pendingBackupFileURL: URL?
    /// Plain-words failure of the last recovery attempt.
    @Published public private(set) var backupRecoveryError: String?
    /// True while a recovery attempt is in flight.
    @Published public private(set) var isRecoveringWithBackup: Bool = false

    /// Shown once and never kept past the screen that made it.
    func forgetPendingFile() {
        pendingBackupFileData = nil; pendingBackupFileURL = nil
        FamilyStateManifest.deleteBackupTempFile()
    }

    /// True when a newly registered backup key's file still has
    /// to be saved: registration alone is not success.
    public var backupFileSavePending: Bool { pendingBackupFileData != nil }

    /// Loads the box's registered backup-key state for the
    /// Backup key section. Failures land in `backupKeyError` in
    /// plain words; the last good state is kept.
    public func loadBackupKeyStatus() async {
        guard signedClient != nil, myPubkeyHex != nil,
              let manager = host?.currentEnrollmentManager() else { return }
        isBackupKeyBusy = true
        defer { isBackupKeyBusy = false }
        do {
            let status = try await manager.registeredBackupKey()
            backupKeyStatus = status
            backupKeyError = nil
        } catch {
            backupKeyError = FriendlyError.message(for: error)
        }
    }

    /// Creates (or replaces) the backup key: generates a fresh
    /// keypair, registers it, then builds the encrypted backup
    /// file. This does NOT declare success: the file is held as
    /// pending until `confirmBackupFileSaved()`. Anyone with the
    /// file + passphrase can become this member, so the save step
    /// is required, never skippable in copy.
    public func createBackupKey(passphrase: String) async {
        guard !passphrase.isEmpty else {
            backupKeyError = "Choose a passphrase for your backup file."
            return
        }
        guard passphrase.trimmingCharacters(in: .whitespacesAndNewlines).count
                >= TinyWebBackupFile.minimumPassphrase else {
            backupKeyError = "Use at least twelve characters. A few words you will remember work well."
            return
        }
        guard let manager = host?.currentEnrollmentManager() else {
            backupKeyError = FriendlyError.notConnected
            return
        }
        isBackupKeyBusy = true
        defer { isBackupKeyBusy = false }
        await request(failing: { backupKeyError = Self.backupPlainMessage(for: $0) }) { _ in
            let identity = try activeIdentity()
            let backup = try await manager.registerNewBackupKey()
            let file = try TinyWebBackupFile.make(
                member: identity.member,
                backup: backup,
                passphrase: passphrase,
                createdAt: UInt64(Date().timeIntervalSince1970)
            )
            let data = try file.encoded()
            // One temp file for the phone: never written for a
            // family that has left the screen.
            guard host?.isOnScreen == true else { return }
            let url = FamilyStateManifest.backupTempFileURL()
            try data.write(to: url, options: .atomic)
            pendingBackupFileData = data
            pendingBackupFileURL = url
            backupKeyError = nil
        }
    }

    /// The member confirms the backup file is saved somewhere
    /// safe: only now is the new backup key treated as done.
    /// Reloads the registered state from the box.
    public func confirmBackupFileSaved() async {
        pendingBackupFileData = nil
        pendingBackupFileURL = nil
        await loadBackupKeyStatus()
    }

    /// Drops the pending-save prompt without claiming success.
    /// The registration (if any) stays whatever the box says, so
    /// the registered state is reloaded to show the truth.
    public func dismissPendingBackupFile() async {
        pendingBackupFileData = nil
        pendingBackupFileURL = nil
        await loadBackupKeyStatus()
    }

    /// Removes the registered backup key (DELETE). Saved backup
    /// files can no longer set up a phone. Failures are plain, never swallowed.
    public func removeBackupKey() async {
        guard let manager = host?.currentEnrollmentManager() else {
            backupKeyError = FriendlyError.notConnected
            return
        }
        isBackupKeyBusy = true
        defer { isBackupKeyBusy = false }
        await request(failing: { backupKeyError = Self.backupPlainMessage(for: $0) }) { _ in
            try await manager.removeBackupKey()
            pendingBackupFileData = nil
            pendingBackupFileURL = nil
            backupKeyError = nil
            await loadBackupKeyStatus()
        }
    }

    /// Plain words for backup-file failures; node/transport
    /// failures go through the shared FriendlyError mapping.
    public static func backupPlainMessage(for error: Error) -> String {
        switch error {
        case BackupFileError.emptyPassphrase:
            return "Enter the passphrase for your backup file."
        case BackupFileError.decryptionFailed:
            return "That passphrase doesn't open this backup file. Check it and try again."
        case BackupFileError.malformedFile, BackupFileError.unsupportedKind,
             BackupFileError.unsupportedVersion, BackupFileError.unsupportedKDF,
             BackupFileError.unsupportedCipher, BackupFileError.keyMismatch,
             BackupFileError.invalidSeed:
            return "That isn't a tinyweb backup file. Pick the backup file you saved and try again."
        case BackupKeyError.backupKeyEqualsMemberKey:
            return "That backup key is the same as your member key. Try again."
        default:
            return FriendlyError.message(for: error)
        }
    }

    // MARK: Recovery with a backup (brief BK2)

    /// Recovers this member on a new phone: decrypts the backup
    /// file, restores the member key, generates a NEW device
    /// keypair with this phone's usual label, and asks the box to
    /// bless it with the backup key. Nothing is kept locally
    /// unless the box accepts: the restored keys live in a
    /// throwaway store until the blessing succeeds, so a refusal
    /// leaves this phone exactly as unenrolled as it was.
    public func recoverWithBackup(
        fileData: Data, passphrase: String, displayName: String
    ) async {
        let name = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            backupRecoveryError = "Enter your name."
            return
        }
        guard !passphrase.isEmpty else {
            backupRecoveryError = "Enter the passphrase for your backup file."
            return
        }
        guard let host else {
            backupRecoveryError = FriendlyError.notConnected
            return
        }
        isRecoveringWithBackup = true
        defer { isRecoveringWithBackup = false }
        backupRecoveryError = nil
        let keys: (member: TWSignKeyPair, backup: TWSignKeyPair)
        do {
            let file = try TinyWebBackupFile.decoded(from: fileData)
            keys = try file.decrypt(passphrase: passphrase)
        } catch {
            backupRecoveryError = Self.backupPlainMessage(for: error)
            return
        }
        // Recovery blesses against the configured box only: with
        // no box named, refuse visibly (nothing is kept locally).
        guard let nodeURL = host.configuration.baseURL else {
            backupRecoveryError = TinyWebClientConfiguration.missingBaseURLMessage
            return
        }
        let label = JoiningModel.currentDeviceLabel()
        let tempStore = InMemoryEnrollmentStore()
        let tempManager = host.currentEnrollmentManager().managerForFamily(
            store: tempStore, nodeURL: nodeURL)
        do {
            let device = try SodiumKit.generateSignKeyPair()
            let now = UInt64(Date().timeIntervalSince1970)
            let blessing = try BackupBlessing.make(
                memberPubkey: keys.member.publicKey,
                devicePubkey: device.publicKey,
                deviceLabel: label,
                timestamp: now,
                backup: keys.backup
            )
            _ = try await tempManager.backupApprove(blessing)
            // The box trusts this phone now: persist the restored
            // identity as an enrolled family, exactly like a
            // completed join. Nothing before this point was kept.
            let meta = EnrollmentMeta(
                displayName: name,
                deviceLabel: label,
                memberPubkey: keys.member.publicKey.twHex,
                devicePubkey: device.publicKey.twHex,
                phase: .enrolled,
                enrolledAt: now
            )
            try tempStore.saveMemberSeed(keys.member.seed)
            try tempStore.saveDeviceSeed(device.seed)
            try tempStore.saveMeta(meta)
            let record = try host.newFamilyRecord(nodeURL: nodeURL, tempStore: tempStore, kind: nil)
            try host.familyStore.addFamily(record, makeActive: false)
            await host.switchFamily(id: record.id)
            if host.familyStore.activeFamilyId == record.id {
                backupRecoveryError = nil
            }
        } catch {
            backupRecoveryError = Self.backupPlainMessage(for: error)
        }
    }
}

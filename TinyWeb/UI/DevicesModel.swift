import Combine
import Foundation

/// What the device list needs from the family it belongs to.
@MainActor
protocol DevicesHost: FeatureHost {
    var errorMessage: String? { get set }
    func loadHouseholdMembers() async
}

extension AppModel: DevicesHost {}

/// The person's own devices in one family, and taking a device away
/// from someone.
@MainActor
public final class DevicesModel: ObservableObject, FeatureModel {
    weak var host: (any DevicesHost)?
    var featureHost: (any FeatureHost)? { host }

    /// My own devices from `GET /devices?member=`; last good list
    /// is kept on a failed reload so a failure never looks empty.
    /// There is no revoke action here: only the founder can
    /// revoke a device, from the person's sheet.
    @Published public private(set) var myDevices: [NodeDevice] = []
    /// Plain-words failure for the Your devices section (a failed
    /// load); nil when the last one worked.
    @Published public private(set) var myDevicesError: String?
    /// Plain-words failure for the last founder revoke attempt
    /// (local gating refusal or a box refusal); nil when the
    /// last one worked. Never silent.
    @Published public private(set) var deviceRevokeError: String?
    /// Whose phone was just revoked while a backup file of theirs can
    /// still bring them back; nil once answered.
    @Published public private(set) var backupLeftBehind: BackupLeftBehind?

    public struct BackupLeftBehind: Equatable {
        public let member: String
        public let madeAt: UInt64
    }

    /// True while `loadMyDevices()` is in flight.
    @Published public private(set) var isLoadingMyDevices: Bool = false

    /// Loads my own devices (`GET /devices?member=` for my own
    /// member pubkey). On failure the last good list stays and
    /// `myDevicesError` says what happened in plain words, so a
    /// failed load is never rendered as an empty list.
    public func loadMyDevices() async {
        guard let client = signedClient, let me = myPubkeyHex else { return }
        isLoadingMyDevices = true
        defer { isLoadingMyDevices = false }
        do {
            let fetched = try await client.listDevices(memberHex: me)
            guard client === signedClient else { return }
            myDevices = fetched
            myDevicesError = nil
        } catch {
            guard client === signedClient else { return }
            myDevicesError = FriendlyError.message(for: error)
        }
    }

    /// Revokes one device (`POST /devices/revoke`), then reloads so the
    /// screen shows the box's state. The box says whose may be
    /// revoked and by whom, and answers "revoked" or
    /// "already_revoked"; both are success here. A refusal is shown
    /// in its words. Returns true when the box accepted the revoke.
    @discardableResult
    public func revokeDevice(memberPubkey: String, device: NodeDevice) async -> Bool {
        deviceRevokeError = nil
        return await request(failing: { error in
            deviceRevokeError = FriendlyError.message(for: error)
            host?.errorMessage = deviceRevokeError
        }) { client in
            let result = try await client.revokeDevice(
                memberPubkey: memberPubkey, devicePubkey: device.device_pubkey)
            backupLeftBehind = result.backup_key_updated_at.map {
                BackupLeftBehind(member: memberPubkey, madeAt: $0)
            }
            await host?.loadHouseholdMembers()
            await loadMyDevices()
        }
    }

    /// The question about the backup is off the screen.
    public func dismissBackupLeftBehind() { backupLeftBehind = nil }

    /// Has the box forget the backup, so its file no longer brings
    /// anyone back.
    @discardableResult
    public func clearBackup(_ left: BackupLeftBehind) async -> Bool {
        deviceRevokeError = nil
        return await request(failing: { error in
            deviceRevokeError = FriendlyError.message(for: error)
            host?.errorMessage = deviceRevokeError
        }) { client in
            try await client.deleteBackupKey(memberHex: left.member)
        }
    }
}

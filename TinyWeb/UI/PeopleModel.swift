import Combine
import Foundation

/// What roles and monitoring need from the family they belong to.
@MainActor
protocol PeopleHost: FeatureHost {
    var myFamilyMemberRole: FamilyMemberRole? { get }
    var groupSessions: GroupSessionManager { get }
    func persistMyMembershipKind(_ kind: String?)
    func refreshPermissions()
}

extension AppModel: PeopleHost {}

/// The people of one family: their roles, what a parent may see of a
/// kid's messages, and taking someone out.
@MainActor
public final class PeopleModel: ObservableObject, FeatureModel {
    weak var host: (any PeopleHost)?
    var featureHost: (any FeatureHost)? { host }

    @Published public private(set) var familyRoles: [FamilyMemberRole] = []
    @Published public private(set) var familyVisibility: [FamilyVisibilitySetting] = []
    @Published public private(set) var familyMonitoring: FamilyMonitoring?
    /// `monitoring_enabled` as the visibility responses report
    /// it — the dormancy truth for the Monitored controls.
    @Published public private(set) var familyVisibilityMonitoringEnabled: Bool?
    /// Plain note (not an error) when the box refuses a
    /// visibility write because household monitoring is off.
    @Published public private(set) var familyVisibilityNotice: String?
    /// Plain-words failure for the People & permissions card or
    /// detail sheet; nil when the last load/change succeeded.
    @Published public private(set) var familyPermissionsError: String?
    @Published public private(set) var isLoadingFamilyPermissions: Bool = false
    /// True while a monitoring toggle write is in flight; toggle
    /// writes are serialized so quick flips cannot race.
    @Published public private(set) var isChangingFamilyMonitoring: Bool = false
    /// Flag counts per kid member for the member-row badge.
    @Published public private(set) var monitoringFlagCounts: [String: Int] = [:]

    // What the box just said, read again on the side.
    func take(roles: [FamilyMemberRole]) { familyRoles = roles }
    func take(monitoring: FamilyMonitoring) { familyMonitoring = monitoring }
    func take(visibility: FamilyVisibilityResponse) {
        familyVisibility = visibility.settings
        familyVisibilityMonitoringEnabled = visibility.monitoringEnabled
    }

    /// This phone's own monitoring level, when the box sent it.
    public var myVisibilityLevel: FamilyVisibilityLevel? {
        guard let me = myPubkeyHex else { return nil }
        return FamilyPermissions.visibilityLevel(for: me, in: familyVisibility)
    }

    /// Dormancy truth: the visibility responses' own
    /// `monitoring_enabled`, falling back to the monitoring row.
    public var visibilityMonitoringEnabled: Bool {
        familyVisibilityMonitoringEnabled ?? familyMonitoring?.enabled ?? false
    }

    public func visibilityPresentation(for member: String) -> FamilyVisibilityPresentation {
        FamilyPermissions.presentation(
            for: member, in: familyVisibility,
            monitoringEnabled: visibilityMonitoringEnabled)
    }

    /// Loads roles, visibility and household monitoring for the
    /// People & permissions section, atomically: either the whole
    /// fresh trio is published or the previous trio stays, flagged
    /// stale by `familyPermissionsError`.
    public func loadFamilyPermissions() async {
        guard let client = signedClient else { return }
        // Coalesce concurrent callers (Settings view + embedded
        // card): one fetch trio in flight at a time.
        guard !isLoadingFamilyPermissions else { return }
        isLoadingFamilyPermissions = true
        defer { isLoadingFamilyPermissions = false }
        // Atomic: fetch all three into locals and publish them
        // together only when every fetch succeeded, so the pickers
        // never pair roles from one time with visibility from
        // another. On any failure the previous trio stays, flagged
        // stale by `familyPermissionsError` (views disable actions
        // while it is set).
        var firstError: String?
        var firstErrorObject: Error?
        var fetchedRoles: [FamilyMemberRole]?
        var fetchedVisibility: [FamilyVisibilitySetting]?
        var fetchedVisibilityMonitoringEnabled: Bool?
        var fetchedMonitoring: FamilyMonitoring?
        do { fetchedRoles = try await client.getFamilyRoles() } catch {
            if firstError == nil { firstError = FriendlyError.message(for: error) }
            if firstErrorObject == nil { firstErrorObject = error }
        }
        if isClanFamily {
            // Clan: roster only. No visibility/monitoring fetch —
            // there are no monitoring concepts in the neighborhood,
            // and a home visibility level never leaks in here (the
            // Dec 9 carry rule lives in NeighborhoodPolicy).
            guard client === signedClient else { return }
            if let firstError {
                familyPermissionsError = firstError
                if let firstErrorObject {
                    RefreshStepContext.record(error: firstErrorObject, message: nil)
                }
                return
            }
            if let fetchedRoles {
                familyRoles = fetchedRoles
                familyVisibility = []
                familyMonitoring = nil
                familyVisibilityMonitoringEnabled = nil
                // The membership kind on the family record is the
                // FAMILY roster's answer; never written from here.
            }
            familyPermissionsError = nil
            return
        }
        // Monitoring first: that answer says whose settings may be read.
        do {
            let monitoring = try await client.getFamilyMonitoring()
            fetchedMonitoring = monitoring
            if let reply = try await visibilityReply(client, monitoring: monitoring) {
                fetchedVisibility = reply.settings
                fetchedVisibilityMonitoringEnabled = reply.monitoringEnabled
            }
        } catch {
            if firstError == nil { firstError = FriendlyError.message(for: error) }
            if firstErrorObject == nil { firstErrorObject = error }
        }
        guard client === signedClient else { return }
        if let firstError {
            familyPermissionsError = firstError
            if let firstErrorObject {
                RefreshStepContext.record(error: firstErrorObject, message: nil)
            }
            return
        }
        if let fetchedRoles, let fetchedVisibility, let fetchedMonitoring {
            let before = host?.myFamilyMemberRole
            familyRoles = fetchedRoles
            familyVisibility = fetchedVisibility
            familyMonitoring = fetchedMonitoring
            familyVisibilityMonitoringEnabled = fetchedVisibilityMonitoringEnabled
            let now = host?.myFamilyMemberRole
            host?.persistMyMembershipKind(now?.membershipKind)
            // A new role changes what they may do everywhere.
            if let before, before.role != now?.role || before.membershipKind != now?.membershipKind {
                host?.refreshPermissions()
            }
        }
        familyPermissionsError = nil
    }

    /// The whole family's settings for whoever may use monitoring;
    /// anyone else reads their own through the `?member=` form.
    func visibilityReply(
        _ client: TinyWebClient, monitoring: FamilyMonitoring
    ) async throws -> FamilyVisibilityResponse? {
        if monitoring.may(.use) { return try await client.getFamilyVisibilityResponse() }
        guard let me = myPubkeyHex else { return nil }
        return try await client.getMyFamilyVisibility(member: me)
    }

    /// A box refusal of a visibility write: the master-off 403
    /// becomes the plain dormant note; anything else is an error.
    private func surfaceVisibilityRefusal(_ error: Error) {
        let message = FriendlyError.message(for: error)
        if message == "Monitoring is disabled" {
            familyVisibilityNotice = FamilyVisibilityPresentation.dormantNote
            familyPermissionsError = nil
        } else {
            familyPermissionsError = message
        }
    }

    private func applyVisibilityWrite(_ result: FamilyVisibilityWriteResult) {
        guard let index = familyVisibility.firstIndex(where: {
            $0.member.caseInsensitiveCompare(result.memberPubkey) == .orderedSame
        }) else { return }
        familyVisibility[index].level = result.level
        familyVisibility[index].monitored = result.monitored
    }

    /// Sets a member's role, then re-fetches so the screen shows
    /// the box's state, not just the local pick.
    public func setFamilyRole(
        member: String, role: FamilyRole,
        fledglingSponsorMemberPubkey: String? = nil
    ) async {
        familyPermissionsError = nil
        let saved = await request(failing: { familyPermissionsError = FriendlyError.message(for: $0) }) { client in
            try await client.setFamilyRole(
                member: member, role: role,
                fledglingSponsorMemberPubkey: fledglingSponsorMemberPubkey)
        }
        guard saved else { return }
        await loadFamilyPermissions()
    }

    /// Sets a member's visibility level (omits `monitored`, so
    /// the box keeps the switch), then re-reads the stored state.
    public func setFamilyVisibility(member: String, level: FamilyVisibilityLevel) async {
        familyPermissionsError = nil
        familyVisibilityNotice = nil
        let saved = await request(failing: surfaceVisibilityRefusal) { client in
            let written = try await client.setFamilyVisibility(
                member: member, level: level, monitored: nil)
            applyVisibilityWrite(written)
        }
        guard saved else { return }
        await loadFamilyPermissions()
    }

    /// Flips a kid's Monitored switch: the PUT carries the kid's
    /// current stored level with the new switch value, then the
    /// confirmed stored state is re-read.
    public func setFamilyMonitored(member: String, monitored: Bool) async {
        guard let current = FamilyPermissions.storedVisibilityLevel(
            for: member, in: familyVisibility) else {
            familyPermissionsError = "That person's settings have not loaded yet."
            return
        }
        familyPermissionsError = nil
        familyVisibilityNotice = nil
        let saved = await request(failing: surfaceVisibilityRefusal) { client in
            let written = try await client.setFamilyVisibility(
                member: member, level: current, monitored: monitored)
            applyVisibilityWrite(written)
        }
        guard saved else { return }
        await loadFamilyPermissions()
    }

    /// Turns household monitoring on or off (founder only on the
    /// box), then re-fetches.
    public func setFamilyMonitoring(enabled: Bool) async {
        // Serialize toggle writes: a flip while one is in flight
        // is dropped rather than racing a second concurrent PUT.
        guard !isChangingFamilyMonitoring else { return }
        guard enabled != (familyMonitoring?.enabled ?? false) else { return }
        isChangingFamilyMonitoring = true
        defer { isChangingFamilyMonitoring = false }
        familyPermissionsError = nil
        let saved = await request(failing: { familyPermissionsError = FriendlyError.message(for: $0) }) { client in
            try await client.setFamilyMonitoring(enabled: enabled)
        }
        guard saved else { return }
        await loadFamilyPermissions()
    }

    /// Removes a member from the household, then re-fetches.
    /// Returns true when the box accepted the removal.
    @discardableResult
    public func removeFamilyMember(member: String) async -> Bool {
        familyPermissionsError = nil
        let saved = await request(failing: { familyPermissionsError = FriendlyError.message(for: $0) }) { client in
            try await client.removeFamilyMember(member: member)
        }
        guard saved else { return false }
        await loadFamilyPermissions()
        return true
    }

    // MARK: Reading a kid's messages

    /// Loads flag counts for everyone this person may monitor (best
    /// effort).
    public func loadMonitoringFlagCounts() async {
        guard !isClanFamily else { monitoringFlagCounts = [:]; return }
        guard let client = signedClient else { return }
        var counts: [String: Int] = [:]
        for entry in familyRoles where entry.may(.monitor) {
            if let reply = try? await client.getMonitoringFlags(member: entry.member) {
                counts[entry.member] = reply.flags.count
            }
        }
        guard client === signedClient else { return }
        monitoringFlagCounts = counts
    }

    public func monitoringConversations(member: String) async throws -> MonitoringConversationsResponse {
        guard let client = signedClient else { throw TinyWebClientError.missingIdentity }
        return try await client.getMonitoringConversations(member: member)
    }

    public func monitoringFlags(member: String) async throws -> MonitoringFlagsResponse {
        guard let client = signedClient else { throw TinyWebClientError.missingIdentity }
        return try await client.getMonitoringFlags(member: member)
    }

    public func monitoringMessages(member: String) async throws -> MonitoringMessagesResponse {
        guard let client = signedClient else { throw TinyWebClientError.missingIdentity }
        return try await client.getMonitoringMessages(member: member)
    }

    public func monitoringThread(member: String, chat: MonitoringChat, before: Int64? = nil) async throws -> MonitoringThreadResponse {
        guard let client = signedClient else { throw TinyWebClientError.missingIdentity }
        return try await client.getMonitoringThread(member: member, chat: chat, before: before)
    }

    /// Decrypts one monitoring record by reusing the existing
    /// chat path: the envelope is rebuilt as the existing
    /// `Message` wire type, then decrypted with
    /// `Messaging.decryptText` (one-on-one records, by the copy
    /// made for this parent) or
    /// `GroupSessionManager.decryptGroupMessage` (sender-session
    /// records). Returns nil when the record cannot be decrypted
    /// with held keys — callers render a placeholder, never drop.
    public func decryptMonitoringText(_ record: MonitoringRecord) -> String? {
        guard let message = try? record.envelope.makeMessage() else { return nil }
        if message.sessionId.isEmpty {
            guard let identity = try? activeIdentity() else { return nil }
            let raw: String?
            if let copy = record.readerCopy {
                guard let keyNonce = try? TinyWebHex.decode(copy.key_nonce),
                      let wrappedKey = try? TinyWebHex.decode(copy.wrapped_key) else { return nil }
                raw = Messaging.decryptText(
                    of: message,
                    copy: KeyWrap(recipientPubkey: identity.member.publicKey, keyNonce: keyNonce, wrappedKey: wrappedKey),
                    ourKeyPair: identity.member)
            } else {
                // The parent's own chat with the kid has their key already.
                raw = Messaging.decryptText(of: message, ourKeyPair: identity.member)
            }
            return raw.map { MessagePayload.decode($0).text }
        }
        guard let raw = host?.groupSessions.decryptGroupMessage(message).text else { return nil }
        return MessagePayload.decode(raw).text
    }
}

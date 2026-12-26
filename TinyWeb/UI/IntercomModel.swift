import Combine
import Foundation

/// House announcements: sending them, and the one on the home screen.
@MainActor
public final class IntercomModel: ObservableObject, FeatureModel {
    weak var featureHost: (any FeatureHost)?

    @Published public private(set) var announcementsCan = Capabilities.nothing
    @Published public private(set) var announcements: [NodeAnnouncement] = []
    /// Plain failure for the intercom composer (post refused, etc.).
    @Published public var intercomNotice: String?
    var now: () -> Date = { Date() }
    private var nextEnd: Task<Void, Never>?

    deinit { nextEnd?.cancel() }

    func boxSays(_ can: Capabilities) { announcementsCan = can }

    /// The announcement at the top of the house: the newest whose time
    /// is not up and that was not closed on this phone.
    public var houseAnnouncementBanner: NodeAnnouncement? {
        guard let familyId = houseFamilyId else { return nil }
        let dismissed = featureHost?.announcementDismissStore.dismissedIds(familyId: familyId) ?? []
        return HouseAnnouncements.bannerCandidate(
            announcements: announcements, dismissedIds: dismissed, now: now())
    }

    /// Redraws the house when the next announcement's time is up, so it
    /// goes away while the house stays open.
    private func waitForNextEnd() {
        nextEnd?.cancel()
        let time = now()
        guard let end = announcements.filter({ $0.isShowing(at: time) }).map(\.show_until).min() else { return }
        // At most a day at a time: the box may name any time at all.
        let wait = min(TimeInterval(end) - time.timeIntervalSince1970, 86_400)
        nextEnd = Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled, let self else { return }
            self.objectWillChange.send()
            self.waitForNextEnd()
        }
    }

    public func loadAnnouncements() async {
        guard let client = signedClient else { return }
        var firstError: Error?
        var fromEndpoint: [NodeAnnouncement] = []
        do {
            let listed = try await client.getAnnouncements()
            guard client === signedClient else { return }
            announcementsCan = listed.can
            fromEndpoint = listed.rows.sorted { $0.created_at > $1.created_at }
        } catch { firstError = error }
        var fromRecent: [NodeAnnouncement] = []
        if let deviceHex = featureHost?.meta?.devicePubkey {
            do {
                let envelopes = try await client.getContentRecent(
                    forHex: deviceHex,
                    contentType: TinyWebContentType.announcement,
                    limit: 20
                )
                for fetched in envelopes where fetched.content_type == TinyWebContentType.announcement {
                    guard let bytes = try? TinyWebHex.decode(fetched.envelope),
                          var node = Announcements.nodeAnnouncement(inEnvelopeBytes: bytes)
                    else { continue }
                    // The envelope names only the authoring device;
                    // the member comes from the household roster.
                    if node.member_pubkey.isEmpty,
                       let member = PhotoComments.memberHex(
                        forDeviceHex: node.device_pubkey, in: featureHost?.householdMembers ?? []) {
                        node.member_pubkey = member
                    }
                    fromRecent.append(node)
                }
            } catch { if firstError == nil { firstError = error } }
        }
        guard client === signedClient else { return }
        if let firstError {
            // Keep the last good list: a failed load must not
            // masquerade as "no announcements".
            let message = "Could not load announcements. \(FriendlyError.message(for: firstError))"
            featureHost?.warningMessage = message
            RefreshStepContext.record(error: firstError, message: message)
            return
        }
        announcements = Announcements.merge(fromEndpoint, with: fromRecent)
        waitForNextEnd()
    }

    /// Posts one house-wide announcement. The box says who may.
    public func postAnnouncement(
        text: String, showFor: AnnouncementLifetime = .standard
    ) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            intercomNotice = "Write something to announce."
            return
        }
        intercomNotice = nil
        await request(failing: { intercomNotice = FriendlyError.message(for: $0) }) { client in
            let identity = try activeIdentity()
            let bytes = try Announcements.buildEnvelope(
                text: trimmed, showFor: showFor,
                identity: identity, now: nextStamp()
            )
            try await client.submitContent(bytes)
            await loadAnnouncements()
        }
    }

    public func dismissHouseAnnouncement(_ announcement: NodeAnnouncement) {
        guard let familyId = houseFamilyId else { return }
        featureHost?.announcementDismissStore.dismiss(
            familyId: familyId, announcementId: announcement.id)
        objectWillChange.send()
    }
}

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

    func boxSays(_ can: Capabilities) { announcementsCan = can }

    /// Newest announcement to show on the house home screen, or nil
    /// when there is none or the user dismissed the current one.
    public var houseAnnouncementBanner: NodeAnnouncement? {
        guard let familyId = houseFamilyId else { return nil }
        let dismissed = featureHost?.announcementDismissStore.dismissedAnnouncementId(familyId: familyId)
        return HouseAnnouncements.bannerCandidate(
            announcements: announcements, dismissedId: dismissed)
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
    }

    /// Posts one house-wide announcement. The box says who may.
    public func postAnnouncement(text: String) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            intercomNotice = "Write something to announce."
            return
        }
        guard trimmed.count <= Announcements.maxTextLength else {
            intercomNotice = "That announcement is too long."
            return
        }
        intercomNotice = nil
        await request(failing: { intercomNotice = FriendlyError.message(for: $0) }) { client in
            let identity = try activeIdentity()
            let bytes = try Announcements.buildEnvelope(
                text: trimmed,
                identity: identity, now: nextStamp()
            )
            try await client.submitContent(bytes)
            if let familyId = houseFamilyId {
                featureHost?.announcementDismissStore.clearDismissed(familyId: familyId)
            }
            await loadAnnouncements()
        }
    }

    public func dismissHouseAnnouncement(_ announcement: NodeAnnouncement) {
        guard let familyId = houseFamilyId else { return }
        featureHost?.announcementDismissStore.dismiss(
            familyId: familyId, announcementId: announcement.id)
    }
}

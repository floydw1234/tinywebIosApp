import Combine
import Foundation
import os
import UIKit

/// What the photo wall needs from the family it belongs to.
@MainActor
protocol PhotoWallHost: FeatureHost {
    func loadHouseholdMembers() async
}

extension AppModel: PhotoWallHost {}

/// The photo wall of one family: its photos, their comments, and what
/// this phone has not seen yet.
@MainActor
public final class PhotoWallModel: ObservableObject, FeatureModel {
    private static let log = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "TinyWeb", category: "PhotoWall")

    weak var host: (any PhotoWallHost)?
    var featureHost: (any FeatureHost)? { host }

    private var householdMembers: [HouseholdMember] { host?.householdMembers ?? [] }

    @Published public private(set) var wallPosts: [NodePhotoPost] = []
    @Published public private(set) var unseenPhotoCount: Int = 0
    /// Per-photo comments, keyed by lowercased blob id hex.
    @Published public private(set) var feedComments: [String: [NodePhotoComment]] = [:]
    @Published public private(set) var feedCommentErrors: [String: String] = [:]
    public let photoWallSeenStore = PhotoWallSeenStore()
    /// Last photo-wall refresh failure, shown in place of an
    /// empty wall; known-good posts are kept on failure.
    @Published public private(set) var photoWallError: String?
    /// Blobs whose image fetch failed, so the view can show a
    /// failure (and retry) instead of a spinner forever.
    @Published public private(set) var wallPhotoFailedIds: Set<String> = []
    /// True while a picked photo is being prepared and
    /// uploaded; the Add photo button disables and reads
    /// "Posting…" meanwhile.
    @Published public private(set) var isPostingWallPhoto: Bool = false
    /// Plain-words failure of the last photo post, shown as
    /// an error line in the feed; nil when the last post
    /// went through (the photo appearing is the message).
    @Published public private(set) var wallPhotoPostError: String?
    private var wallPhotoImageCache: [String: Data] = [:]

    /// Loads the wall feed. A failure keeps the last-good
    /// posts and records `photoWallError` - a transient outage
    /// must never render as "wall is empty".
    public func refreshPhotoPosts() async {
        guard let client = signedClient else { return }
        do {
            let fetched = try await client.getPhotoPosts()
            guard client === signedClient else { return }
            wallPosts = fetched.sorted {
                if $0.created_at != $1.created_at { return $0.created_at > $1.created_at }
                return $0.blob_id > $1.blob_id
            }
            photoWallError = nil
            recomputeUnseenPhotoCount()
        } catch {
            guard client === signedClient else { return }
            Self.log.error("Photo wall fetch failed; keeping last known wall: \(error.localizedDescription, privacy: .public)")
            photoWallError = FriendlyError.message(for: error)
            RefreshStepContext.record(error: error, message: nil)
        }
    }

    public func recomputeUnseenPhotoCount() {
        guard let familyId = houseFamilyId else {
            unseenPhotoCount = 0
            return
        }
        unseenPhotoCount = PhotoWallSeenStore.unseenCount(
            posts: wallPosts, myMemberHex: myPubkeyHex,
            marker: photoWallSeenStore.marker(familyId: familyId))
    }

    public func markPhotoWallSeen() {
        guard let familyId = houseFamilyId, let newest = wallPosts.first else { return }
        photoWallSeenStore.markSeen(
            familyId: familyId, marker: PhotoWallSeenStore.markerString(for: newest))
        recomputeUnseenPhotoCount()
    }

    /// Prepares a picked photo and posts it to the wall:
    /// `PhotoWallImagePrep` JPEG bytes go through the existing
    /// `uploadBlob(_:kind:)` write path as-is with kind
    /// `"photo"`, then the signed photo-post record carries the
    /// caption, and the feed refreshes so the new photo appears
    /// at the front (newest first). Every failure lands in
    /// `wallPhotoPostError` in plain words — never silent.
    ///
    /// True once the box has the post; the composer keeps the
    /// caption (and stays open) until then. This flow is the
    /// single owner of a wall post, and it is two box writes:
    /// `uploadBlob` announces the picture (which alone puts it
    /// on the wall — `GET /photo-posts` lists live photo blobs,
    /// caption or not) before the type-184 record carries the
    /// caption, and the box offers no blob delete to roll the
    /// first write back. So the caption is checked here, before
    /// either write, against the one mirror of the box's rule
    /// in `PhotoPosts`; an over-limit caption sends nothing.
    @discardableResult
    public func postWallPhoto(imageData: Data, caption: String) async -> Bool {
        guard !isPostingWallPhoto else { return false }
        guard let client = signedClient else {
            wallPhotoPostError =
                "That photo couldn't be posted. \(FriendlyError.notPartOfFamily)"
            return false
        }
        let trimmedCaption = caption.trimmingCharacters(in: .whitespacesAndNewlines)
        guard PhotoPosts.captionFits(trimmedCaption) else {
            wallPhotoPostError = PhotoPosts.captionTooLongMessage
            return false
        }
        wallPhotoPostError = nil
        isPostingWallPhoto = true
        defer { isPostingWallPhoto = false }
        let blobIdHex: String
        do {
            let jpeg = try PhotoWallImagePrep.prepareJPEG(from: imageData)
            blobIdHex = try await client.uploadBlob(jpeg, kind: "photo")
        } catch let prepError as PhotoWallImagePrep.PrepError {
            wallPhotoPostError =
                "That photo couldn't be posted. \(prepError.plainMessage)"
            return false
        } catch {
            wallPhotoPostError =
                "That photo couldn't be posted. \(FriendlyError.message(for: error))"
            return false
        }
        let posted = await request(failing: {
            wallPhotoPostError = FriendlyError.message(for: $0)
        }) { client in
            let bytes = try PhotoPosts.buildEnvelope(
                photoBlobIdHex: blobIdHex, caption: trimmedCaption,
                identity: try activeIdentity())
            try await client.submitPhotoPost(bytes)
        }
        await refreshPhotoPosts()
        return posted
    }

    public func feedComments(for blobIdHex: String) -> [NodePhotoComment] {
        feedComments[blobIdHex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()] ?? []
    }

    public func loadFeedComments(blobIdHex: String) async {
        let id = blobIdHex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let client = signedClient, !id.isEmpty else { return }
        feedCommentErrors[id] = nil
        do {
            let fetched = try await client.getPhotoComments(photoBlobIdHex: id)
            feedComments[id] = fetched
            await mergeFeedCommentsFromRecent(blobIdHex: id)
        } catch {
            feedCommentErrors[id] = FriendlyError.message(for: error)
        }
    }

    /// Type-176 records also ride `/content/recent`; merge any
    /// comments for this photo that the dedicated read might not
    /// have indexed yet.
    private func mergeFeedCommentsFromRecent(blobIdHex: String) async {
        guard let client = signedClient,
              let identity = try? activeIdentity(),
              !blobIdHex.isEmpty else { return }
        let fetched: [FetchedEnvelope]
        do {
            fetched = try await client.getContentRecent(
                forHex: identity.device.publicKey.twHex,
                contentType: TinyWebContentType.photoComment,
                limit: 200)
        } catch {
            Self.log.error("Photo comment merge fetch failed: \(error.localizedDescription, privacy: .public)")
            return
        }
        // Attribution needs the household device list: the
        // envelope sender is a device key, the comment's member
        // field is a member key (H21).
        if householdMembers.isEmpty { await host?.loadHouseholdMembers() }
        var merged = feedComments[blobIdHex] ?? []
        for item in fetched {
            guard item.content_type == TinyWebContentType.photoComment,
                  let bytes = try? TinyWebHex.decode(item.envelope),
                  let envelope = try? Envelope(decoding: bytes),
                  // Signature first: never trust an unverified header.
                  PhotoComments.verifyEnvelope(envelope),
                  let payload = try? PhotoComments.decodePayload(envelope.payloadCiphertext),
                  payload.photo.caseInsensitiveCompare(blobIdHex) == .orderedSame
            else { continue }
            let senderDevice = envelope.header.senderPubkey.twHex
            let member: String
            if senderDevice.lowercased() == identity.device.publicKey.twHex.lowercased() {
                guard let mine = myPubkeyHex else { continue }
                member = mine
            } else if let resolved = PhotoComments.memberHex(
                forDeviceHex: senderDevice, in: householdMembers) {
                member = resolved
            } else {
                // Unmappable sender device: drop the comment
                // rather than show a raw device hex as a person.
                continue
            }
            let comment = NodePhotoComment(
                comment_id: "\(item.timestamp)-\(payload.text.hashValue)",
                member_pubkey: member,
                text: payload.text,
                created_at: item.timestamp)
            if !merged.contains(where: {
                $0.created_at == comment.created_at && $0.text == comment.text
                    && $0.member_pubkey.caseInsensitiveCompare(comment.member_pubkey) == .orderedSame
            }) {
                merged.append(comment)
            }
        }
        merged.sort { $0.created_at < $1.created_at }
        feedComments[blobIdHex] = merged
    }

    /// True once the box has it; the composer clears only then.
    @discardableResult
    public func sendFeedComment(blobIdHex: String, text: String) async -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let id = blobIdHex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty, !id.isEmpty else { return false }
        feedCommentErrors[id] = nil
        return await request(failing: { feedCommentErrors[id] = FriendlyError.message(for: $0) }) { client in
            let identity = try activeIdentity()
            let bytes = try PhotoComments.buildEnvelope(
                photoBlobIdHex: id, text: trimmed, identity: identity)
            try await client.submitPhotoComment(bytes)
            await loadFeedComments(blobIdHex: id)
        }
    }

    public func fetchWallPhotoImage(blobIdHex: String) async -> Data? {
        guard let client = signedClient,
              let familyId = activeFamilyId else { return nil }
        let id = blobIdHex.lowercased()
        let key = FamilyStateManifest.blobCacheKey(familyId: familyId, blobId: id)
        if let cached = wallPhotoImageCache[key] { return cached }
        do {
            let data = try await client.fetchBlob(blobId: id)
            // Landed after a switch: belongs to the old family.
            // Drop it (and never touch the new family's failed set).
            guard client === signedClient else { return nil }
            wallPhotoImageCache[key] = data
            wallPhotoFailedIds.remove(id)
            return data
        } catch {
            guard client === signedClient else { return nil }
            Self.log.error("Wall photo fetch failed for blob \(String(id.prefix(8)), privacy: .public): \(error.localizedDescription, privacy: .public)")
            wallPhotoFailedIds.insert(id)
            return nil
        }
    }

    /// True when this blob's image fetch has failed (the view
    /// shows a failure + retry instead of a spinner forever).
    public func wallPhotoFailed(_ blobIdHex: String) -> Bool {
        wallPhotoFailedIds.contains(blobIdHex.lowercased())
    }

    public func wallPhotoImage(for blobIdHex: String) -> UIImage? {
        let id = blobIdHex.lowercased()
        guard let familyId = activeFamilyId,
              let data = wallPhotoImageCache[FamilyStateManifest.blobCacheKey(
                familyId: familyId, blobId: id)] else { return nil }
        return UIImage(data: data)
    }
}

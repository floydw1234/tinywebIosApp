import Combine
import Foundation
import os

/// Calls nobody picked up: the mark in the chat with that person, and the voice
/// note a caller can leave there.
@MainActor
public final class MissedCallsModel: ObservableObject, FeatureModel {
    weak var host: (any FeatureHost)?
    var featureHost: (any FeatureHost)? { host }

    public let missedCallStore = MissedCallStore()
    @Published public var missedNotes: [NodeMissedNote] = []
    @Published public var voiceNoteOffer: VoiceNoteOffer?
    public let voiceNotePlayer = VoiceNotePlayer()

    public func hasMissedCall(from memberHex: String) -> Bool {
        guard let familyId = houseFamilyId else { return false }
        return missedCallStore.hasMissed(familyId: familyId, memberHex: memberHex)
    }

    public func dismissMissedCall(from memberHex: String) {
        guard let familyId = houseFamilyId else { return }
        missedCallStore.clear(familyId: familyId, memberHex: memberHex)
        objectWillChange.send()
    }

    func markMissedCall(from memberHex: String) {
        guard let familyId = houseFamilyId else { return }
        missedCallStore.markMissed(familyId: familyId, memberHex: memberHex)
        objectWillChange.send()
    }

    /// Fetches the missed-call notes addressed to me (newest
    /// first). Failures are silent: the banner in the chat simply
    /// shows the plain local missed-call note, with no voice
    /// attachment.
    public func refreshMissedNotes() async {
        guard let client = signedClient else { return }
        do {
            missedNotes = try await client.getMissedNotes()
        } catch {
            Logger.calls.error("Missed-note fetch failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// The voice note attached to the missed call showing in
    /// the chat with this person, if the caller left one around the
    /// time of the miss. Matched by caller and time: the
    /// caller posts the note seconds after the call ends,
    /// while my missed mark lands when the ring times out or
    /// I decline, so the window runs either side of the mark.
    public func voiceNote(forPartnerHex partnerHex: String) -> NodeMissedNote? {
        guard let familyId = houseFamilyId,
              let missedAt = missedCallStore.missedAt(familyId: familyId, memberHex: partnerHex)
        else { return nil }
        let mark = UInt64(missedAt.timeIntervalSince1970)
        return missedNotes.first {
            $0.caller_member_pubkey == partnerHex && $0.hasVoice
                && $0.created_at + 300 >= mark && $0.created_at <= mark + 3600
        }
    }

    /// Plays or stops the voice note on a missed-call banner.
    public func toggleVoiceNotePlayback(_ note: NodeMissedNote) {
        if voiceNotePlayer.playingCallId == note.call_id {
            voiceNotePlayer.stop()
            return
        }
        Task {
            await request { client in
                let data = try await client.fetchBlob(blobId: note.voice_blob_id)
                voiceNotePlayer.play(data: data, callId: note.call_id)
            }
        }
    }

    /// Uploads the recording as a blob and posts the signed
    /// missed-call note that carries it. The offer clears
    /// either way; a failure surfaces in plain words.
    public func sendVoiceNote(offer: VoiceNoteOffer, audio: Data, durationSeconds: UInt64) async {
        defer { voiceNoteOffer = nil }
        await request { client in
            let identity = try activeIdentity()
            let blobIdHex = try await client.uploadBlob(audio)
            let bytes = try MissedNotes.buildEnvelope(
                callId: try TinyWebHex.decode(offer.callIdHex),
                calleeMemberPubkey: try TinyWebHex.decode(offer.partnerHex),
                voiceBlobId: try TinyWebHex.decode(blobIdHex),
                voiceDurationSeconds: durationSeconds,
                voiceFormat: "m4a",
                identity: identity
            )
            try await client.submitContent(bytes)
            Logger.calls.info("Voice note left (call \(String(offer.callIdHex.prefix(8)), privacy: .public))")
        }
    }

    public func dismissVoiceNoteOffer() { voiceNoteOffer = nil }
}

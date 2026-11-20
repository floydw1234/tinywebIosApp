import Foundation

/// Plain-language strings for the box sync card in the Utility Room.
enum BoxSyncFormatting {

    static func ownBoxLine(records: Int, blobs: Int) -> String {
        "This box holds \(records) records and \(blobs) photos and files"
    }

    static func trustedLabel(_ trusted: Bool) -> String {
        trusted ? "Trusted" : "Not trusted"
    }

    static func peerStateLine(_ peer: SyncPeerStatus) -> String {
        if peer.in_sync == true {
            return "In sync"
        }
        if let error = peer.error, !error.isEmpty {
            return error
        }
        var parts: [String] = []
        parts.append("Pulled \(peer.pulled ?? 0)")
        parts.append("Refused \(peer.refused ?? 0)")
        if let blobs = peer.blobs, blobs != 0 {
            parts.append("\(blobs) photos/files")
        }
        if let refused = peer.blobs_refused, refused != 0 {
            parts.append("\(refused) photos/files refused")
        }
        return parts.joined(separator: " · ")
    }

    static func lastSyncLine(unix: Int, formatTime: (UInt64) -> String) -> String {
        "Last sync \(formatTime(UInt64(unix)))"
    }
}
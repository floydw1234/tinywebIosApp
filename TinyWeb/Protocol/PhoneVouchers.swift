import Foundation

/// What a box returns to show whose phone a device key is: signatures
/// this phone checks itself (rust devices/voucher.rs).
public struct PhoneVoucher: Codable, Equatable {
    /// Hex of the phone's `DeviceCertificate`, signed by its member.
    public var cert: String
    /// For a phone brought back from a backup file: the backup key that
    /// signed `cert` in the member's place.
    public var blessed_by: String?
    /// The member's own signature over that backup key, while kept.
    public var backup: Backup?

    public struct Backup: Codable, Equatable {
        public var updated_at: UInt64
        public var signature: String

        public init(updated_at: UInt64, signature: String) {
            self.updated_at = updated_at; self.signature = signature
        }
    }

    public init(cert: String, blessed_by: String? = nil, backup: Backup? = nil) {
        self.cert = cert; self.blessed_by = blessed_by; self.backup = backup
    }

    public enum Standing: Equatable {
        /// The member signed for this phone.
        case signed
        /// Brought back from a backup that the member no longer keeps:
        /// nothing here says it is false, or true.
        case unproven
        /// Not this member's phone, whatever the box says.
        case refused
    }

    public func standing(member: Data, device: Data, now: UInt64) -> Standing {
        guard let bytes = try? TinyWebHex.decode(cert),
              let certificate = try? DeviceCertificate(decoding: bytes),
              certificate.memberPubkey == member, certificate.devicePubkey == device,
              certificate.expiresAt == 0 || now < certificate.expiresAt
        else { return .refused }
        guard let blessed_by else {
            let digest = try? Digests.deviceCertificateDigest(cert: certificate)
            return Self.signed(certificate.signature, digest, by: member) ? .signed : .refused
        }
        guard let backupKey = try? TinyWebHex.decode(blessed_by),
              Self.signed(certificate.signature, try? Digests.backupBlessingDigest(
                memberPubkey: member, devicePubkey: device,
                deviceLabel: certificate.label, timestamp: certificate.issuedAt), by: backupKey)
        else { return .refused }
        guard let backup else { return .unproven }
        guard let signature = try? TinyWebHex.decode(backup.signature),
              Self.signed(signature, try? Digests.backupRegistrationDigest(
                memberPubkey: member, backupPubkey: backupKey, timestamp: backup.updated_at), by: member)
        else { return .refused }
        return .signed
    }

    private static func signed(_ signature: Data, _ digest: Data?, by key: Data) -> Bool {
        guard let digest, signature.count == 64, key.count == 32 else { return false }
        return SodiumKit.verifyDetached(signature: signature, message: digest, publicKey: key)
    }
}

/// The people and phones this phone has given each group chat's keys to.
/// The box says who gets them; this is how someone notices when that list
/// grows.
public struct KnownReaders: Codable, Equatable {
    /// Group to its members to their phones, hex, lowercase.
    public var groups: [String: [String: Set<String>]] = [:]
    /// The box has shown vouchers before, so one that is missing now is
    /// missing on purpose. A box from before Dec 28 2026 has none.
    public var boxVouches = false

    public init() {}

    /// What the person should hear about the keys just given out.
    public struct News: Equatable {
        /// People in the chat for the first time, once any were known.
        public var people: [String] = []
        /// People already known who have a phone not seen before.
        public var phonesOf: [String] = []
        /// People for whom the box named a phone that is not theirs.
        public var refused: [String] = []

        public init(people: [String] = [], phonesOf: [String] = [], refused: [String] = []) {
            self.people = people; self.phonesOf = phonesOf; self.refused = refused
        }

        public var isEmpty: Bool { self == News() }

        public mutating func add(_ other: News) {
            people += other.people.filter { !people.contains($0) }
            phonesOf += other.phonesOf.filter { !phonesOf.contains($0) }
            refused += other.refused.filter { !refused.contains($0) }
        }

        /// In words, `me` being this phone's member. Nil for no news.
        public func words(me: String?, name: (String) -> String) -> String? {
            func list(_ members: [String]) -> String {
                let names = members.map { $0 == me?.lowercased() ? "you" : name($0) }
                return names.count < 2 ? names.joined()
                    : names.dropLast().joined(separator: ", ") + " and " + names[names.count - 1]
            }
            var lines: [String] = []
            if !refused.isEmpty {
                lines.append("The server listed a phone for \(list(refused)) that they never approved. It did not get this chat's key. Tell whoever runs the server.")
            }
            let others = phonesOf.filter { $0 != me?.lowercased() }
            if others.count < phonesOf.count {
                lines.append("A new phone of yours can read this chat. If you didn't add one, have the founder revoke it.")
            }
            if !others.isEmpty {
                lines.append("\(list(others)) \(others.count == 1 ? "has a new phone" : "have new phones") in this chat. If you didn't expect that, ask them.")
            }
            if !people.isEmpty {
                lines.append("\(list(people)) can now read this chat. If you don't know them, ask the founder.")
            }
            return lines.isEmpty ? nil : lines.joined(separator: " ")
        }
    }

    /// Sorts out who gets a chat's key: a phone its member never signed
    /// for gets none. What is left is remembered, and what is new in it
    /// is told, except the very first time.
    public mutating func meet(
        _ listed: [ShareRecipientDevice], inGroup groupId: String, me: String, now: UInt64
    ) -> (devices: [ShareRecipientDevice], news: News) {
        if listed.contains(where: { $0.voucher != nil }) { boxVouches = true }
        // This phone is one of mine, though the box lists only the others.
        var phones = groups[groupId.lowercased()] ?? [:]
        let wereKnown = !phones.isEmpty
        if wereKnown, phones[me.lowercased()] == nil { phones[me.lowercased()] = [] }
        var news = News()
        var devices: [ShareRecipientDevice] = []
        for entry in listed {
            let member = entry.member_pubkey.lowercased(), device = entry.device_pubkey.lowercased()
            guard isTheirs(entry, now: now) else {
                news.add(News(refused: [member]))
                continue
            }
            devices.append(entry)
            if phones[member] == nil {
                if wereKnown { news.add(News(people: [member])) }
            } else if wereKnown, phones[member]?.contains(device) == false, !news.people.contains(member) {
                news.add(News(phonesOf: [member]))
            }
            phones[member, default: []].insert(device)
        }
        groups[groupId.lowercased()] = phones
        return (devices, news)
    }

    private func isTheirs(_ entry: ShareRecipientDevice, now: UInt64) -> Bool {
        guard let voucher = entry.voucher else { return !boxVouches }
        guard let member = try? TinyWebHex.decode(entry.member_pubkey),
              let device = try? TinyWebHex.decode(entry.device_pubkey) else { return false }
        return voucher.standing(member: member, device: device, now: now) != .refused
    }
}

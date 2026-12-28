import Foundation

/// Where a family's box says it is, signed by the box
/// (`GET /box/address`).
///
/// A family is its box's key, not its address: a phone keeps the newest of
/// these and uses a place only once the box has proved itself there. The
/// box's own certificate comes from here and nowhere else; the one saved
/// while joining is often that of a tunnel in front of the box.
public struct BoxPlaces: Codable, Equatable, Sendable {
    public var boxKeyHex: String
    /// The address the founder set, or nil until one does.
    public var address: String?
    /// The box's name on the home network, or nil on a box without one.
    public var local: String?
    /// The box's own certificate.
    public var tlsCertSha256: String
    public var updatedAt: UInt64

    public init(boxKeyHex: String, address: String?, local: String?, tlsCertSha256: String, updatedAt: UInt64) {
        self.boxKeyHex = boxKeyHex
        self.address = address
        self.local = local
        self.tlsCertSha256 = tlsCertSha256
        self.updatedAt = updatedAt
    }

    /// On every answer of a box that can say where it is: its key. A hint,
    /// never proof.
    public static let header = "X-Tinyweb-Box"
    static let path = "/box/address"

    /// `said` if it should replace this: the same box, speaking later. A
    /// different key is never taken, whatever it says.
    public func after(_ said: BoxPlaces) -> BoxPlaces? {
        said.boxKeyHex == boxKeyHex && said.updatedAt > updatedAt ? said : nil
    }

    /// What the box signs (box: boxaddress.rs `Places::digest`), or nil when
    /// the key or certificate is not 32 bytes.
    func digest() -> Data? {
        guard let key = Self.bytes(boxKeyHex, count: 32), let cert = Self.bytes(tlsCertSha256, count: 32) else { return nil }
        return Digests.sha256(Digests.concat([
            Data("TWBOXPLACE\0".utf8),
            key,
            Digests.u64le(updatedAt),
            Digests.sha256(Data((address ?? "").utf8)),
            Digests.sha256(Data((local ?? "").utf8)),
            cert,
        ]))
    }

    private struct Statement: Decodable {
        let box_key: String
        let address: String?
        let local: String?
        let tls_cert_sha256: String
        let updated_at: UInt64
        let signature: String
    }

    /// What a box said, or nil unless the key it names signed exactly this.
    static func verified(_ json: Data) -> BoxPlaces? {
        guard let said = try? JSONDecoder().decode(Statement.self, from: json) else { return nil }
        let places = BoxPlaces(
            boxKeyHex: said.box_key, address: said.address, local: said.local,
            tlsCertSha256: said.tls_cert_sha256, updatedAt: said.updated_at)
        guard [said.address, said.local].allSatisfy({ $0.map(BoxBase.isUsable) ?? true }),
              let digest = places.digest(),
              let key = bytes(said.box_key, count: 32),
              let signature = bytes(said.signature, count: 64),
              SodiumKit.verifyDetached(signature: signature, message: digest, publicKey: key)
        else { return nil }
        return places
    }

    private static func bytes(_ hex: String, count: Int) -> Data? {
        guard hex.utf8.count == count * 2,
              hex.allSatisfy({ ("0"..."9").contains($0) || ("a"..."f").contains($0) }) else { return nil }
        return try? TinyWebHex.decode(hex)
    }
}

/// A family's stored address taken apart: the box, and the family or
/// neighborhood on it.
enum BoxBase {
    /// The box: without the `/d/<name>` of a family or neighborhood on it,
    /// and without `/api`, which a box takes off itself.
    static func box(_ base: String) -> String {
        var box = trimmed(base)
        box.removeLast(dataset(box).count)
        if box.hasSuffix("/api") { box.removeLast("/api".count) }
        return box
    }

    /// `/d/<name>`, or empty for the box's own family.
    static func dataset(_ base: String) -> String {
        let base = trimmed(base)
        guard let name = base.lastIndex(of: "/"), base.index(after: name) < base.endIndex,
              base[..<name].hasSuffix("/d") else { return "" }
        return "/d" + String(base[name...])
    }

    /// An https address a phone can call, short and without anything that
    /// could be read two ways.
    static func isUsable(_ address: String) -> Bool {
        guard address.utf8.count <= 255,
              address.utf8.allSatisfy({ $0 > 0x20 && $0 < 0x7f }),
              !address.contains(where: { "|\"\\<>".contains($0) }),
              let parts = URLComponents(string: address) else { return false }
        return parts.scheme?.lowercased() == "https" && parts.host?.isEmpty == false
            && parts.user == nil && parts.query == nil && parts.fragment == nil
            && dataset(address).isEmpty
    }

    static func isLocalName(_ address: String) -> Bool {
        URLComponents(string: address)?.host?.lowercased().hasSuffix(".local") == true
    }

    private static func trimmed(_ base: String) -> String {
        var base = base.trimmingCharacters(in: .whitespacesAndNewlines)
        while base.hasSuffix("/") { base.removeLast() }
        return base
    }
}

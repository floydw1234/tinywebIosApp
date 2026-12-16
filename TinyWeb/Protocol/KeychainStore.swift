import Foundation
import Security

/// Enrollment phases, mirroring `EnrollmentPhase` in
/// `webui/src/utils/enrollment.ts`: keys created, pairing pending,
/// enrolled.
public enum EnrollmentPhase: String, Codable, Equatable {
    case keys
    case pending
    case enrolled
}

/// Non-secret enrollment bookkeeping, mirroring `EnrollmentMeta`
/// in enrollment.ts (display name, label, pubkeys, phase, code,
/// expiry). Stored as one JSON Keychain item; the seeds are
/// separate items (see `EnrollmentStoring`).
public struct EnrollmentMeta: Codable, Equatable {
    public var displayName: String
    public var deviceLabel: String
    public var memberPubkey: String // hex
    public var devicePubkey: String // hex
    public var phase: EnrollmentPhase
    public var code: String?
    public var expiresAt: UInt64? // unix seconds, from the node's begin reply
    public var enrolledAt: UInt64? // unix seconds
    /// Hex of the exact serialized device certificate submitted
    /// by the most recent `begin()` call. Optional so metas
    /// stored before it existed still decode.
    public var deviceCertHex: String?
    /// Invite id (32 lowercase hex) scanned from a parent's
    /// invite, sent with the most recent `begin()` call so the
    /// parent can key its pending list on it. Identification
    /// only. Optional so older metas still decode.
    public var inviteId: String?
    /// SHA-256 (hex) of the family box TLS leaf certificate,
    /// learned from `GET /node/info` or enrollment/pairing
    /// replies. When set, it is a fallback anchor only: publicly
    /// trusted routes to the box host are accepted without it.
    public var tlsCertSha256: String?

    public init(
        displayName: String,
        deviceLabel: String,
        memberPubkey: String,
        devicePubkey: String,
        phase: EnrollmentPhase,
        code: String? = nil,
        expiresAt: UInt64? = nil,
        enrolledAt: UInt64? = nil,
        deviceCertHex: String? = nil,
        inviteId: String? = nil,
        tlsCertSha256: String? = nil
    ) {
        self.displayName = displayName
        self.deviceLabel = deviceLabel
        self.memberPubkey = memberPubkey
        self.devicePubkey = devicePubkey
        self.phase = phase
        self.code = code
        self.expiresAt = expiresAt
        self.enrolledAt = enrolledAt
        self.deviceCertHex = deviceCertHex
        self.inviteId = inviteId
        self.tlsCertSha256 = tlsCertSha256
    }

    private enum CodingKeys: String, CodingKey {
        case displayName, deviceLabel, memberPubkey, devicePubkey
        case phase, code, expiresAt, enrolledAt, deviceCertHex, inviteId
        case tlsCertSha256
    }
}

/// Storage for enrollment seeds + meta. The production
/// implementation is the iOS Keychain (`KeychainEnrollmentStore`);
/// tests inject `InMemoryEnrollmentStore`. Seeds never leave this
/// layer as anything but `Data` handed to `SodiumKit`.
public protocol EnrollmentStoring {
    func saveMemberSeed(_ seed: Data) throws
    func loadMemberSeed() throws -> Data?
    func saveDeviceSeed(_ seed: Data) throws
    func loadDeviceSeed() throws -> Data?
    func saveMeta(_ meta: EnrollmentMeta) throws
    func loadMeta() throws -> EnrollmentMeta?
    /// Clears local enrollment keys + meta only (the node-side
    /// enrollment and any other identity are untouched), mirroring
    /// `resetEnrollment` in enrollment.ts.
    func resetEnrollment() throws
}

public enum KeychainStoreError: Error, Equatable {
    case osStatus(OSStatus)
    case malformedMeta
}

/// Small Security-framework wrapper for generic-password items.
/// Service `win.tinyweb.tinyweb.enrollment`, one item per account:
/// the member seed, the device seed, and the enrollment meta JSON.
public enum KeychainStore {
    /// Readable while the phone is locked (after its first
    /// unlock), so a VoIP wake can work with its own identity;
    /// a when-unlocked class would fail every locked wake.
    public static let accessibleClass: CFString =
        kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
    public static let service = "win.tinyweb.tinyweb.enrollment"
    public static let memberSeedAccount = "member-seed"
    public static let deviceSeedAccount = "device-seed"
    public static let metaAccount = "enrollment-meta"

    private static func baseQuery(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    public static func save(data: Data, account: String) throws {
        var query = baseQuery(account: account)
        let update: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: accessibleClass,
        ]
        let updateStatus = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if updateStatus == errSecSuccess { return }
        if updateStatus != errSecItemNotFound {
            throw KeychainStoreError.osStatus(updateStatus)
        }
        query.merge(update) { _, new in new }
        let addStatus = SecItemAdd(query as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw KeychainStoreError.osStatus(addStatus)
        }
    }

    public static func load(account: String) throws -> Data? {
        var query = baseQuery(account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data else {
            throw KeychainStoreError.osStatus(status)
        }
        return data
    }

    public static func delete(account: String) throws {
        let status = SecItemDelete(baseQuery(account: account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainStoreError.osStatus(status)
        }
    }
}

/// Keychain-backed `EnrollmentStoring` (the production store).
public struct KeychainEnrollmentStore: EnrollmentStoring {
    public init() {}

    public func saveMemberSeed(_ seed: Data) throws {
        try KeychainStore.save(data: seed, account: KeychainStore.memberSeedAccount)
    }

    public func loadMemberSeed() throws -> Data? {
        try KeychainStore.load(account: KeychainStore.memberSeedAccount)
    }

    public func saveDeviceSeed(_ seed: Data) throws {
        try KeychainStore.save(data: seed, account: KeychainStore.deviceSeedAccount)
    }

    public func loadDeviceSeed() throws -> Data? {
        try KeychainStore.load(account: KeychainStore.deviceSeedAccount)
    }

    public func saveMeta(_ meta: EnrollmentMeta) throws {
        let data = try JSONEncoder().encode(meta)
        try KeychainStore.save(data: data, account: KeychainStore.metaAccount)
    }

    public func loadMeta() throws -> EnrollmentMeta? {
        guard let data = try KeychainStore.load(account: KeychainStore.metaAccount) else {
            return nil
        }
        return try JSONDecoder().decode(EnrollmentMeta.self, from: data)
    }

    public func resetEnrollment() throws {
        try KeychainStore.delete(account: KeychainStore.memberSeedAccount)
        try KeychainStore.delete(account: KeychainStore.deviceSeedAccount)
        try KeychainStore.delete(account: KeychainStore.metaAccount)
    }
}

/// In-memory `EnrollmentStoring` for unit tests (no Keychain).
public final class InMemoryEnrollmentStore: EnrollmentStoring {
    private var memberSeed: Data?
    private var deviceSeed: Data?
    private var meta: EnrollmentMeta?
    private let lock = NSLock()

    public init() {}

    public func saveMemberSeed(_ seed: Data) throws {
        lock.lock(); defer { lock.unlock() }
        memberSeed = seed
    }

    public func loadMemberSeed() throws -> Data? {
        lock.lock(); defer { lock.unlock() }
        return memberSeed
    }

    public func saveDeviceSeed(_ seed: Data) throws {
        lock.lock(); defer { lock.unlock() }
        deviceSeed = seed
    }

    public func loadDeviceSeed() throws -> Data? {
        lock.lock(); defer { lock.unlock() }
        return deviceSeed
    }

    public func saveMeta(_ meta: EnrollmentMeta) throws {
        lock.lock(); defer { lock.unlock() }
        self.meta = meta
    }

    public func loadMeta() throws -> EnrollmentMeta? {
        lock.lock(); defer { lock.unlock() }
        return meta
    }

    public func resetEnrollment() throws {
        lock.lock(); defer { lock.unlock() }
        memberSeed = nil
        deviceSeed = nil
        meta = nil
    }
}

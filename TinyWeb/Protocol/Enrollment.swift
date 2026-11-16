import Foundation

/// One `checkEnrollment` answer, mirroring `EnrollmentCheck` in
/// enrollment.ts.
public enum EnrollmentCheck: Equatable {
    case pending(expiresAt: UInt64)
    case approved
    case expired
    case unknown
}

public enum EnrollmentError: Error, Equatable {
    case noIdentity
    case keysNotLoaded
    case noPendingPairing
}

/// Result of a successful founder setup. `recoverySecretHex` is
/// the recovery keypair's seed as hex — the text of the family's
/// recovery card. It is shown to the founder once and never
/// stored; the member/device seeds are in the store as usual.
public struct FounderSetupOutcome: Equatable {
    public var meta: EnrollmentMeta
    public var recoveryPubkeyHex: String
    public var recoverySecretHex: String

    public init(meta: EnrollmentMeta, recoveryPubkeyHex: String, recoverySecretHex: String) {
        self.meta = meta
        self.recoveryPubkeyHex = recoveryPubkeyHex
        self.recoverySecretHex = recoverySecretHex
    }
}

/// The enrollment state machine, mirroring
/// `webui/src/utils/enrollment.ts`: no keys -> keys created ->
/// pending (code, expiry) -> enrolled. The member + device seeds
/// and the meta live in the injected `EnrollmentStoring` (Keychain
/// in the app); the unsigned enroll endpoints go through the
/// injected client. Every failure throws — nothing is swallowed.
public final class EnrollmentManager {
    private let store: EnrollmentStoring
    private let client: TinyWebClient
    private let nowProvider: () -> UInt64

    /// - Parameters:
    ///   - store: seed/meta storage (Keychain in production).
    ///   - client: node client; only its unsigned endpoints are
    ///     used until enrollment completes.
    public init(
        store: EnrollmentStoring = KeychainEnrollmentStore(),
        client: TinyWebClient,
        now: @escaping () -> UInt64 = { UInt64(Date().timeIntervalSince1970) }
    ) {
        self.store = store
        self.client = client
        self.nowProvider = now
    }

    // MARK: Stored state

    public func meta() throws -> EnrollmentMeta? {
        try store.loadMeta()
    }

    public func memberKeyPair() throws -> TWSignKeyPair? {
        guard let seed = try store.loadMemberSeed() else { return nil }
        return try SodiumKit.signKeyPair(seed: seed)
    }

    public func deviceKeyPair() throws -> TWSignKeyPair? {
        guard let seed = try store.loadDeviceSeed() else { return nil }
        return try SodiumKit.signKeyPair(seed: seed)
    }

    /// Both keypairs, or throws `keysNotLoaded` (the page's
    /// "storage was cleared?" failure, kept visible).
    public func identity() throws -> TinyWebIdentity {
        guard let member = try memberKeyPair(), let device = try deviceKeyPair() else {
            throw EnrollmentError.keysNotLoaded
        }
        return TinyWebIdentity(member: member, device: device)
    }

    public func keysLoaded() throws -> Bool {
        try memberKeyPair() != nil && deviceKeyPair() != nil
    }

    // MARK: State machine

    /// Generates a fresh member + device keypair and remembers the
    /// display name / device label (`createEnrollmentIdentity`).
    /// Replaces any previous enrollment keys; no node call is made.
    @discardableResult
    public func createIdentity(displayName: String, deviceLabel: String) throws -> EnrollmentMeta {
        let member = try SodiumKit.generateSignKeyPair()
        let device = try SodiumKit.generateSignKeyPair()
        try store.saveMemberSeed(member.seed)
        try store.saveDeviceSeed(device.seed)
        let meta = EnrollmentMeta(
            displayName: displayName,
            deviceLabel: deviceLabel,
            memberPubkey: member.publicKey.twHex,
            devicePubkey: device.publicKey.twHex,
            phase: .keys
        )
        try store.saveMeta(meta)
        return meta
    }

    /// Builds the device certificate (`buildDeviceCertificate` in
    /// deviceCert.ts): TWDEVCERT digest signed by the MEMBER key,
    /// label from the meta, expiresAt 0 (never expires).
    public func buildDeviceCertificate(issuedAt: UInt64? = nil) throws -> DeviceCertificate {
        guard let meta = try store.loadMeta() else { throw EnrollmentError.noIdentity }
        let identity = try identity()
        return try makeDeviceCertificate(
            identity: identity, label: meta.deviceLabel, issuedAt: issuedAt ?? nowProvider()
        )
    }

    /// The one device-certificate construction, shared by the
    /// enrollment and founder flows so both send identical bytes.
    private func makeDeviceCertificate(
        identity: TinyWebIdentity, label: String, issuedAt: UInt64
    ) throws -> DeviceCertificate {
        var cert = DeviceCertificate(
            memberPubkey: identity.member.publicKey,
            devicePubkey: identity.device.publicKey,
            label: label,
            issuedAt: issuedAt,
            expiresAt: 0,
            signature: Data()
        )
        let digest = try Digests.deviceCertificateDigest(cert: cert)
        cert.signature = try SodiumKit.signDetached(message: digest, secretKey: identity.member.secretKey)
        return cert
    }

    // MARK: First-run founder setup

    /// GET /setup/status: is this node still without a household?
    public func setupStatus() async throws -> SetupStatus {
        try await client.setupStatus()
    }

    /// Creates the household as founder/parent (`POST
    /// /setup/founder`): generates member, device AND recovery
    /// keypairs, builds the device certificate exactly as
    /// enrollment does, and posts all six contract fields.
    ///
    /// Nothing is stored until the node accepts: on any failure
    /// (including the 409 for an already-set-up household) the
    /// store is left untouched. On success the identity is
    /// persisted exactly as a completed enrollment persists it —
    /// member + device seeds and a meta in phase `enrolled` — so
    /// `identity()`, `signedClient(configuration:)` and the
    /// feature-visibility rules work with no special-casing. The
    /// recovery seed is returned (never stored) for the one-time
    /// recovery-card step.
    public func setupFounder(displayName: String, deviceLabel: String) async throws -> FounderSetupOutcome {
        let member = try SodiumKit.generateSignKeyPair()
        let device = try SodiumKit.generateSignKeyPair()
        let recovery = try SodiumKit.generateSignKeyPair()
        let identity = TinyWebIdentity(member: member, device: device)
        let cert = try makeDeviceCertificate(
            identity: identity, label: deviceLabel, issuedAt: nowProvider()
        )
        _ = try await client.setupFounder(
            displayName: displayName,
            deviceLabel: deviceLabel,
            memberPubkeyHex: member.publicKey.twHex,
            devicePubkeyHex: device.publicKey.twHex,
            deviceCertHex: cert.encoded().twHex,
            recoveryPubkeyHex: recovery.publicKey.twHex
        )
        try store.saveMemberSeed(member.seed)
        try store.saveDeviceSeed(device.seed)
        let meta = EnrollmentMeta(
            displayName: displayName,
            deviceLabel: deviceLabel,
            memberPubkey: member.publicKey.twHex,
            devicePubkey: device.publicKey.twHex,
            phase: .enrolled,
            enrolledAt: nowProvider()
        )
        try store.saveMeta(meta)
        return FounderSetupOutcome(
            meta: meta,
            recoveryPubkeyHex: recovery.publicKey.twHex,
            recoverySecretHex: recovery.seed.twHex
        )
    }

    /// POST /enroll/begin with the member-signed device cert
    /// (`beginEnrollment`). On success the meta moves to `pending`
    /// with the pairing code to show an approver. Re-beginning is
    /// also the retry path after an expiry.
    @discardableResult
    public func begin() async throws -> EnrollBeginResult {
        guard let meta = try store.loadMeta() else { throw EnrollmentError.noIdentity }
        _ = try identity() // fail loudly if the seeds are gone
        let cert = try buildDeviceCertificate()
        let result = try await client.enrollBegin(
            memberPubkeyHex: meta.memberPubkey,
            devicePubkeyHex: meta.devicePubkey,
            displayName: meta.displayName,
            deviceCertHex: cert.encoded().twHex
        )
        var updated = meta
        updated.phase = .pending
        updated.code = result.code
        updated.expiresAt = result.expires_at
        try store.saveMeta(updated)
        return result
    }

    /// The live pairing code to display, while pending.
    public func pendingCode() throws -> String? {
        try store.loadMeta()?.code
    }

    /// One GET /enroll/status poll (`checkEnrollment`). On
    /// `approved` the meta becomes `enrolled` — from then on the
    /// member seed in the store IS the signing identity (the
    /// page's `activateEnrolledIdentity` step; here `signedClient`
    /// reads it directly). On `expired`/`unknown` the meta drops
    /// back to `keys` so the UI can offer a fresh begin.
    public func check() async throws -> EnrollmentCheck {
        guard let meta = try store.loadMeta(), let code = meta.code else {
            throw EnrollmentError.noPendingPairing
        }
        let result = try await client.enrollStatus(code: code)
        switch result.status {
        case "approved":
            var updated = meta
            updated.phase = .enrolled
            updated.code = nil
            updated.expiresAt = nil
            updated.enrolledAt = nowProvider()
            try store.saveMeta(updated)
            return .approved
        case "expired":
            try dropBackToKeys(meta)
            return .expired
        case "unknown":
            try dropBackToKeys(meta)
            return .unknown
        default:
            return .pending(expiresAt: result.expires_at ?? meta.expiresAt ?? 0)
        }
    }

    private func dropBackToKeys(_ meta: EnrollmentMeta) throws {
        var updated = meta
        updated.phase = .keys
        updated.code = nil
        updated.expiresAt = nil
        try store.saveMeta(updated)
    }

    /// Polls `check()` until approved, expired or unknown. The
    /// page polls every ~2s; the live proof allows up to ~10 min.
    public func pollUntilApproved(
        intervalSeconds: UInt64 = 2,
        timeoutSeconds: UInt64 = 600
    ) async throws -> EnrollmentCheck {
        let deadline = nowProvider() + timeoutSeconds
        while true {
            let result = try await check()
            switch result {
            case .pending:
                if nowProvider() >= deadline { return result }
                try await Task.sleep(nanoseconds: intervalSeconds * 1_000_000_000)
            default:
                return result
            }
        }
    }

    /// A signed client bound to the enrolled identity, for the
    /// app's normal (post-enrollment) calls.
    public func signedClient(configuration: TinyWebClientConfiguration) throws -> TinyWebClient {
        TinyWebClient(configuration: configuration, identity: try identity())
    }

    /// Forgets the enrollment identity (`resetEnrollment`):
    /// member + device seeds and the meta only. The node-side
    /// enrollment is deliberately NOT changed.
    public func reset() throws {
        try store.resetEnrollment()
    }
}

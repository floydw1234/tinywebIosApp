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
    case missingDeviceCert
    case invalidInviteId
}

// MARK: - Join payload (joiner -> parent, out of band)

/// The joining phone's pending-enrollment record, built from
/// its meta. It only identifies the request: approving always
/// needs the in-person Bluetooth presence proof (see
/// `EnrollmentManager.approvePendingJoin`). It is no longer
/// shown as a QR code — the parent's invite identifies the
/// expected joiner instead.
public struct JoinPayload: Codable, Equatable {
    public var code: String
    public var displayName: String
    public var deviceLabel: String
    public var memberPubkey: String // hex, 32 bytes
    public var devicePubkey: String // hex, 32 bytes
    public var deviceCertHex: String // hex of serialized device cert

    public init(
        code: String,
        displayName: String,
        deviceLabel: String,
        memberPubkey: String,
        devicePubkey: String,
        deviceCertHex: String
    ) {
        self.code = code
        self.displayName = displayName
        self.deviceLabel = deviceLabel
        self.memberPubkey = memberPubkey
        self.devicePubkey = devicePubkey
        self.deviceCertHex = deviceCertHex
    }

    private enum CodingKeys: String, CodingKey {
        case code, displayName, deviceLabel, memberPubkey, devicePubkey, deviceCertHex
    }

    /// The payload as one JSON string.
    public func encodedString() throws -> String {
        let data = try JSONEncoder().encode(self)
        guard let text = String(data: data, encoding: .utf8) else {
            throw JoinPayloadError.encodingFailed
        }
        return text
    }

    /// Parses and validates a payload string. Every field must be
    /// present and the hex values well-formed; the certificate
    /// bytes must decode so their SHA-256 can be computed.
    public static func decoded(from text: String) throws -> JoinPayload {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8) else {
            throw JoinPayloadError.empty
        }
        let payload: JoinPayload
        do {
            payload = try JSONDecoder().decode(JoinPayload.self, from: data)
        } catch {
            throw JoinPayloadError.invalidJSON
        }
        try payload.validate()
        return payload
    }

    private func validate() throws {
        if code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw JoinPayloadError.emptyField("code")
        }
        if displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw JoinPayloadError.emptyField("displayName")
        }
        if deviceLabel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw JoinPayloadError.emptyField("deviceLabel")
        }
        try Self.requireKey(memberPubkey, field: "memberPubkey")
        try Self.requireKey(devicePubkey, field: "devicePubkey")
        _ = try certData()
    }

    private static func requireKey(_ hex: String, field: String) throws {
        let data: Data
        do {
            data = try TinyWebHex.decode(hex)
        } catch {
            throw JoinPayloadError.invalidHex(field)
        }
        guard data.count == 32 else { throw JoinPayloadError.invalidHex(field) }
    }

    /// The exact certificate bytes carried by this payload.
    public func certData() throws -> Data {
        let data: Data
        do {
            data = try TinyWebHex.decode(deviceCertHex)
        } catch {
            throw JoinPayloadError.invalidHex("deviceCertHex")
        }
        guard !data.isEmpty else { throw JoinPayloadError.invalidHex("deviceCertHex") }
        return data
    }

    /// SHA-256 of the certificate bytes — the value signed over
    /// when a parent approves (computable from the payload).
    public func certHash() throws -> Data {
        Digests.sha256(try certData())
    }
}

public enum JoinPayloadError: Error, Equatable {
    case empty
    case invalidJSON
    case encodingFailed
    case emptyField(String)
    case invalidHex(String)
}

// MARK: - Join approval (parent side)

/// Plain failures of the parent-side join flow, in the order
/// they can occur: who we are, then what the node says about
/// the code, then asking the node.
public enum ApproveJoinError: Error, Equatable {
    case notEnrolled
    case codeUnknownOrExpired(String)
    case codeAlreadyUsed
}

/// Who is asking to join, as the signed `GET /enroll/pending`
/// lookup returns them for a still-pending enrollment. Everything
/// a parent needs to check the person and sign the approval.
/// `inviteId` is present when they began with this parent's
/// invite; it only identifies the request. A pending carries
/// whichever identification its lookup entry had: `code` (raw
/// pairing code) from the by-code lookup, or `codeHash` (64
/// lowercase hex of the pairing-code hash) from the invite list,
/// whose entries never carry a raw code. For a hash-identified
/// pending `code` is empty and `codeHash` names it.
public struct PendingJoiner: Equatable {
    public var code: String
    public var codeHash: String?
    public var displayName: String
    public var deviceLabel: String
    public var memberPubkey: String // hex, 32 bytes
    public var devicePubkey: String // hex, 32 bytes
    public var certHash: String // hex, 32 bytes
    public var expiresAt: UInt64?
    public var inviteId: String?
    public var isFledgling: Bool
    public var fledglingSponsorMemberPubkey: String?

    public init(
        code: String,
        displayName: String,
        deviceLabel: String,
        memberPubkey: String,
        devicePubkey: String,
        certHash: String,
        expiresAt: UInt64? = nil,
        inviteId: String? = nil,
        codeHash: String? = nil,
        isFledgling: Bool = false,
        fledglingSponsorMemberPubkey: String? = nil
    ) {
        self.code = code
        self.codeHash = codeHash
        self.displayName = displayName
        self.deviceLabel = deviceLabel
        self.memberPubkey = memberPubkey
        self.devicePubkey = devicePubkey
        self.certHash = certHash
        self.expiresAt = expiresAt
        self.inviteId = inviteId
        self.isFledgling = isFledgling
        self.fledglingSponsorMemberPubkey = fledglingSponsorMemberPubkey
    }

    /// True when this pending is named by its code hash (the
    /// invite-list shape): it has a hash and no raw code.
    public var isHashIdentified: Bool {
        code.isEmpty && codeHash?.isEmpty == false
    }

    /// Stable key for one pending in watched sets and per-row
    /// state: the raw code when present, else the code hash.
    public var approvalKey: String {
        code.isEmpty ? (codeHash ?? code) : code
    }
}

/// Result of a successful founder setup: the enrolled meta.
/// There is no recovery card and no recovery secret to save —
/// recovery is only via the other parent, in person. The
/// member/device seeds are in the store as usual.
public struct FounderSetupOutcome: Equatable {
    public var meta: EnrollmentMeta

    public init(meta: EnrollmentMeta) {
        self.meta = meta
    }
}

/// The enrollment state machine, mirroring
/// `webui/src/utils/enrollment.ts`: no keys -> keys created ->
/// pending (code, expiry) -> enrolled. The member + device seeds
/// and the meta live in the injected `EnrollmentStoring` (Keychain
/// in the app); the unsigned enroll endpoints go through the
/// injected client. Every failure throws — nothing is swallowed.
public final class EnrollmentManager {
    /// The scoped store this manager reads/writes (one family's
    /// slice of the `FamilyStore` in the multi-family app).
    let store: EnrollmentStoring
    var client: TinyWebClient
    let nowProvider: () -> UInt64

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

    /// Points every call from now on at another family box,
    /// keeping the API key. A scanned code carries its box, so
    /// joining or setting up always talks to that box.
    public func useNode(_ baseURL: URL) {
        client = clientForNode(baseURL)
    }

    /// Stores the box TLS fingerprint in enrollment meta when
    /// the node publishes one (from `/node/info` or pairing).
    @discardableResult
    public func rememberTlsCertSha256(_ raw: String?) throws -> Bool {
        guard let normalized = TlsPinning.normalizeFingerprint(raw) else { return false }
        guard var meta = try store.loadMeta() else { return false }
        guard meta.tlsCertSha256 != normalized else { return false }
        meta.tlsCertSha256 = normalized
        try store.saveMeta(meta)
        try refreshClientTlsPin()
        return true
    }

    /// The stored pin, or nil when there is no meta/pin. A
    /// Keychain load FAILURE is not "no pin": it throws, so
    /// callers fail closed instead of silently rebuilding an
    /// unpinned client for a previously pinned family.
    private func storedTlsPin() throws -> String? {
        try store.loadMeta()?.tlsCertSha256
    }

    private func refreshClientTlsPin() throws {
        var config = client.configuration
        config.tlsCertSha256 = try storedTlsPin()
        client = client.withConfiguration(config)
    }

    /// Test seam for the presented-cert probe: when set, it
    /// supplies the presented leaf fingerprint for a base URL
    /// instead of a real TLS probe (stub transports perform no
    /// handshake to capture from).
    var presentedFingerprintProbeForTesting: (@Sendable (URL) async -> String?)?

    /// The established pin: the stored meta pin when present,
    /// else the pin the client already carries.
    private func establishedTlsPin() -> String? {
        do {
            if let stored = TlsPinning.normalizeFingerprint(try storedTlsPin()) {
                return stored
            }
        } catch {
            // Fall through to the client's pin.
        }
        return TlsPinning.normalizeFingerprint(client.configuration.tlsCertSha256)
    }

    /// One `GET /node/info` through the capturing probe session:
    /// the presented leaf fingerprint plus the node's published
    /// hash from the same fetch. Nil when the probe fetch fails
    /// (including a trust that fails system evaluation).
    private func probeNodeInfo() async -> (presented: String?, published: String?)? {
        guard let baseURL = client.configuration.baseURL,
              let baseString = client.baseURLString else {
            return nil
        }
        let probe = PresentedCertificateProbe(baseURL: baseURL)
        guard let url = URL(string: baseString + "/node/info") else {
            return nil
        }
        var request = URLRequest(url: url)
        if !client.configuration.apiKey.isEmpty {
            request.setValue(client.configuration.apiKey, forHTTPHeaderField: "X-Api-Key")
        }
        guard let (data, response) = try? await probe.data(for: request),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode) else {
            return nil
        }
        let info = try? JSONDecoder().decode(NodeInfo.self, from: data)
        return (probe.presentedFingerprint, info?.tls_cert_sha256)
    }

    /// The presented leaf fingerprint from the existing probe
    /// machinery, ignoring the node's published hash. Nil when
    /// nothing was captured (including stub transports with no
    /// handshake and no test seam).
    public func reprobePresentedPin() async -> String? {
        guard let baseURL = client.configuration.baseURL else { return nil }
        if let probeForTesting = presentedFingerprintProbeForTesting {
            return TlsPinning.normalizeFingerprint(
                await probeForTesting(baseURL))
        }
        if client.usesInjectedTransport { return nil }
        guard let probed = await probeNodeInfo() else { return nil }
        return TlsPinning.normalizeFingerprint(probed.presented)
    }

    /// Bounded self-heal for a wrong stored pin: only when a pin
    /// rejection was recorded for this client's base URL within
    /// the last 5 minutes, a stored pin exists, and a fresh probe
    /// presents a DIFFERENT leaf. Then the presented leaf replaces
    /// the stored pin via `rememberTlsCertSha256` (which also
    /// refreshes the client pin) and true is returned. Otherwise
    /// nothing changes and false is returned.
    public func healTlsPinIfRejected() async -> Bool {
        guard let baseURL = client.configuration.baseURL else { return false }
        guard TlsPinRejectionLog.shared.recentRejection(
            for: baseURL, within: 5 * 60) != nil else {
            return false
        }
        let storedRaw: String?
        do { storedRaw = try storedTlsPin() } catch { return false }
        guard let stored = TlsPinning.normalizeFingerprint(storedRaw) else {
            return false
        }
        guard let presented = await reprobePresentedPin(),
              presented != stored else { return false }
        return (try? rememberTlsCertSha256(presented)) == true
    }

    /// Before the first pinned call, learn the fingerprint when
    /// it is not already in the meta. The pin learned here is
    /// the leaf the route actually PRESENTS (captured by
    /// `PresentedCertificateProbe` on first connection): behind
    /// a tunnel that is the edge certificate, on a direct route
    /// it is the node's own. The node's self-published
    /// `tls_cert_sha256` from `GET /node/info` is a cross-check
    /// only — equal means a direct route, different means a
    /// tunnel route, and the difference never fails setup; the
    /// presented leaf is pinned either way. It is only a
    /// fallback pin when no presented fingerprint was captured.
    /// Best-effort: older boxes and test stubs may omit
    /// `/node/info`; enrollment replies can still supply the pin.
    public func ensureBoxTlsFingerprint() async {
        // A Keychain failure here must not read as "no pin" and
        // trigger a fresh unauthenticated learn: fail closed and
        // keep whatever pin the client already carries.
        let existingPin: String?
        do {
            existingPin = try storedTlsPin()
        } catch {
            return
        }
        if let existingPin {
            // A stored pin that was never pushed into this
            // client (e.g. a manager rebuilt from an unpinned
            // template via `managerForFamily`) must be applied,
            // not just left in the meta. On a refresh failure
            // keep the client's current pin (fail closed).
            if TlsPinning.normalizeFingerprint(existingPin)
                != TlsPinning.normalizeFingerprint(
                    client.configuration.tlsCertSha256) {
                _ = try? refreshClientTlsPin()
            }
            return
        }
        if TlsPinning.normalizeFingerprint(client.configuration.tlsCertSha256) != nil {
            return
        }
        let presented: String?
        let published: String?
        // No box named: nothing to probe (the pin-refresh above
        // already handled any stored pin without needing a URL).
        guard let probeBaseURL = client.configuration.baseURL else { return }
        if let probeForTesting = presentedFingerprintProbeForTesting {
            presented = await probeForTesting(probeBaseURL)
            published = (try? await client.nodeInfo())?.tls_cert_sha256
        } else if client.usesInjectedTransport {
            // Stub transport: no handshake to capture from.
            presented = nil
            published = (try? await client.nodeInfo())?.tls_cert_sha256
        } else if let probed = await probeNodeInfo() {
            presented = probed.presented
            published = probed.published
        } else {
            // Probe failed (e.g. untrusted cert): fall back to
            // the plain fetch for the published hash, as before.
            presented = nil
            published = (try? await client.nodeInfo())?.tls_cert_sha256
        }
        guard let learned = TlsPinning.learnedSetupPin(
            presented: presented, published: published) else { return }
        if (try? rememberTlsCertSha256(learned)) == true { return }
        var config = client.configuration
        config.tlsCertSha256 = learned
        client = client.withConfiguration(config)
    }

    /// This manager's client re-pointed at another family box,
    /// keeping transport, API key and clock — the template from
    /// which per-family managers (and their signed clients) are
    /// built when the phone switches families.
    public func clientForNode(_ baseURL: URL) -> TinyWebClient {
        // The stored pin (when the store loads) is this family's
        // own trust state, including no pin at all; only a load
        // failure keeps the client's current pin rather than
        // silently downgrading to unpinned.
        let pin: String?
        do {
            pin = TlsPinning.normalizeFingerprint(try storedTlsPin())
        } catch {
            pin = client.configuration.tlsCertSha256
        }
        return client.withConfiguration(TinyWebClientConfiguration(
            baseURL: baseURL, apiKey: client.configuration.apiKey,
            tlsCertSha256: pin))
    }

    /// A manager for one family: the given scoped store, this
    /// manager's transport/API key/clock, pointed at `nodeURL`
    /// (`nil` when the family's stored URL is blank — the manager
    /// then refuses before transport until a scan names a box).
    /// Switching families is simply constructing this.
    public func managerForFamily(
        store: EnrollmentStoring, nodeURL: URL?
    ) -> EnrollmentManager {
        let manager = EnrollmentManager(
            store: store, client: client.withBaseURL(nodeURL), now: nowProvider
        )
        manager.presentedFingerprintProbeForTesting = presentedFingerprintProbeForTesting
        // `withBaseURL` copies the TEMPLATE client's pin, not
        // this family's. The target family's own stored trust is
        // authoritative: when its store loads (with or without a
        // meta/pin), the new manager carries exactly that family's
        // pin — a fresh family with no pin inherits nothing from
        // the template and learns its own trust from its own
        // route (on a public-name route that means no pin at
        // all). Only a load FAILURE keeps the template's pin, so
        // a Keychain error never silently downgrades a client.
        do {
            let targetMeta = try store.loadMeta()
            var config = manager.client.configuration
            config.tlsCertSha256 = TlsPinning.normalizeFingerprint(
                targetMeta?.tlsCertSha256)
            manager.client = manager.client.withConfiguration(config)
        } catch {
            // Fail closed: keep the template client's pin.
        }
        return manager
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
        await ensureBoxTlsFingerprint()
        return try await client.setupStatus()
    }

    /// Creates the household as founder/parent (`POST
    /// /setup/founder`): generates member and device keypairs,
    /// builds the device certificate exactly as enrollment does,
    /// and posts the five required contract fields.
    /// `recovery_pubkey` is optional since the box fix, and the
    /// app sends none: recovery is only via the other parent, in
    /// person, so no recovery keypair is generated and no
    /// recovery approver is created.
    ///
    /// Nothing is stored until the node accepts: on any failure
    /// (including the 409 for an already-set-up household) the
    /// store is left untouched. On success the identity is
    /// persisted exactly as a completed enrollment persists it —
    /// member + device seeds and a meta in phase `enrolled` — so
    /// `identity()`, `signedClient(configuration:)` and the
    /// feature-visibility rules work with no special-casing.
    public func setupFounder(displayName: String, deviceLabel: String) async throws -> FounderSetupOutcome {
        await ensureBoxTlsFingerprint()
        let member = try SodiumKit.generateSignKeyPair()
        let device = try SodiumKit.generateSignKeyPair()
        let identity = TinyWebIdentity(member: member, device: device)
        let cert = try makeDeviceCertificate(
            identity: identity, label: deviceLabel, issuedAt: nowProvider()
        )
        let founderResult = try await client.setupFounder(
            displayName: displayName,
            deviceLabel: deviceLabel,
            memberPubkeyHex: member.publicKey.twHex,
            devicePubkeyHex: device.publicKey.twHex,
            deviceCertHex: cert.encoded().twHex
        )
        try store.saveMemberSeed(member.seed)
        try store.saveDeviceSeed(device.seed)
        // A reply hash is a cross-check only: it never creates
        // or replaces a pin. The founding pin is exactly
        // `establishedTlsPin()` (presented, or published only
        // when a pinned handshake already succeeded under it).
        let tlsPin = TlsPinning.pinAfterReply(
            existing: establishedTlsPin(), reply: founderResult.tls_cert_sha256)
        let meta = EnrollmentMeta(
            displayName: displayName,
            deviceLabel: deviceLabel,
            memberPubkey: member.publicKey.twHex,
            devicePubkey: device.publicKey.twHex,
            phase: .enrolled,
            enrolledAt: nowProvider(),
            tlsCertSha256: tlsPin
        )
        try store.saveMeta(meta)
        return FounderSetupOutcome(meta: meta)
    }

    /// POST /enroll/begin with the member-signed device cert
    /// (`beginEnrollment`). On success the meta moves to `pending`
    /// with the pairing code the polling already uses. When the
    /// joiner scanned a parent's invite, `inviteId` rides along
    /// so the parent can key its pending list on it; the plain
    /// path omits it. Re-beginning is also the retry path after
    /// an expiry.
    @discardableResult
    public func begin(
        inviteId: String? = nil,
        role: FamilyRole? = nil,
        fledglingSponsorMemberPubkey: String? = nil
    ) async throws -> EnrollBeginResult {
        await ensureBoxTlsFingerprint()
        guard let meta = try store.loadMeta() else { throw EnrollmentError.noIdentity }
        _ = try identity() // fail loudly if the seeds are gone
        let normalizedInvite: String?
        if let inviteId {
            let trimmed = inviteId.trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            guard EntryCode.isWellFormedInviteId(trimmed) else {
                throw EnrollmentError.invalidInviteId
            }
            normalizedInvite = trimmed
        } else {
            normalizedInvite = nil
        }
        let cert = try buildDeviceCertificate()
        let certHex = cert.encoded().twHex
        let result = try await client.enrollBegin(
            memberPubkeyHex: meta.memberPubkey,
            devicePubkeyHex: meta.devicePubkey,
            displayName: meta.displayName,
            deviceCertHex: certHex,
            inviteId: normalizedInvite,
            role: role,
            fledglingSponsorMemberPubkey: fledglingSponsorMemberPubkey
        )
        var updated = meta
        updated.phase = .pending
        updated.code = result.code
        updated.expiresAt = result.expires_at
        updated.deviceCertHex = certHex
        updated.inviteId = normalizedInvite
        // A reply hash is a cross-check only: it never creates
        // or replaces a pin.
        updated.tlsCertSha256 = TlsPinning.pinAfterReply(
            existing: TlsPinning.normalizeFingerprint(updated.tlsCertSha256)
                ?? establishedTlsPin(),
            reply: result.tls_cert_sha256)
        try store.saveMeta(updated)
        try refreshClientTlsPin()
        return result
    }

    /// The live pairing code the enrollment polling uses, while
    /// pending. Internal identification only — it is not shown.
    public func pendingCode() throws -> String? {
        try store.loadMeta()?.code
    }

    /// The join payload built from the pending meta. Throws
    /// `missingDeviceCert` when the pending pairing predates
    /// certificate retention — a rebuilt certificate would not
    /// match what the node holds.
    public func joinPayload() throws -> JoinPayload {
        guard let meta = try store.loadMeta(), let code = meta.code else {
            throw EnrollmentError.noPendingPairing
        }
        guard let certHex = meta.deviceCertHex, !certHex.isEmpty else {
            throw EnrollmentError.missingDeviceCert
        }
        return JoinPayload(
            code: code,
            displayName: meta.displayName,
            deviceLabel: meta.deviceLabel,
            memberPubkey: meta.memberPubkey,
            devicePubkey: meta.devicePubkey,
            deviceCertHex: certHex
        )
    }

    private func approverIdentity() throws -> TinyWebIdentity {
        do {
            return try identity()
        } catch is EnrollmentError {
            throw ApproveJoinError.notEnrolled
        }
    }

    private func pendingJoiner(
        from result: EnrollPendingResult, fallbackCode: String
    ) throws -> PendingJoiner {
        guard let name = result.display_name, !name.isEmpty,
              let label = result.device_label, !label.isEmpty,
              let member = result.member_pubkey,
              let device = result.device_pubkey,
              let certHash = result.cert_hash,
              (try? TinyWebHex.decode(member))?.count == 32,
              (try? TinyWebHex.decode(device))?.count == 32,
              (try? TinyWebHex.decode(certHash))?.count == 32 else {
            throw TinyWebClientError.decoding(
                "The family box sent an incomplete join request. Ask them to try again.")
        }
        let code = (result.code?.isEmpty == false ? result.code! : fallbackCode)
        let hash = result.code_hash?.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        return PendingJoiner(
            code: code,
            displayName: name,
            deviceLabel: label,
            memberPubkey: member,
            devicePubkey: device,
            certHash: certHash,
            expiresAt: result.expires_at,
            inviteId: result.invite_id,
            codeHash: (hash?.isEmpty == false ? hash : nil),
            isFledgling: result.is_fledgling ?? false,
            fledglingSponsorMemberPubkey: result.fledgling_sponsor_member_pubkey
        )
    }

    /// Looks up who is asking to join by pairing code, WITHOUT
    /// approving: a signed `GET /enroll/pending` as this enrolled
    /// parent. Wrong, expired and already-used codes throw plain
    /// `ApproveJoinError`s; node refusals (401/403) surface as
    /// `TinyWebClientError.node`, unchanged.
    public func lookupPendingJoin(code rawCode: String) async throws -> PendingJoiner {
        let code = rawCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !code.isEmpty else {
            throw ApproveJoinError.codeUnknownOrExpired(
                "Enter the code shown on their phone, then look them up.")
        }
        let approver = try approverIdentity()
        let result = try await client.withIdentity(approver).enrollPending(code: code)
        switch result.status {
        case "pending":
            return try pendingJoiner(from: result, fallbackCode: code)
        case "approved":
            throw ApproveJoinError.codeAlreadyUsed
        case "expired":
            throw ApproveJoinError.codeUnknownOrExpired(
                "This join request has expired. Ask them to try again for a fresh code.")
        case "unknown":
            throw ApproveJoinError.codeUnknownOrExpired(
                "We could not find that join request. Check the code and try again — it may have expired.")
        default:
            throw ApproveJoinError.codeUnknownOrExpired(
                "We could not find that join request. Ask them to try again.")
        }
    }

    /// Every still-pending enrollment whose `invite_id` equals
    /// `inviteId`, as this enrolled parent. This is how the
    /// parent finds the person who scanned its invite — no code
    /// is scanned back. An entry is usable when it carries a raw
    /// code or a `code_hash`: the node stores only the code's
    /// hash, so list entries identify the pending by hash alone.
    /// Entries with neither cannot be matched to a Bluetooth
    /// sighting and are skipped. `can` is what this person may do
    /// about someone joining.
    public func lookupPendingJoins(
        inviteId rawInviteId: String
    ) async throws -> (joiners: [PendingJoiner], can: Capabilities) {
        let inviteId = rawInviteId.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard EntryCode.isWellFormedInviteId(inviteId) else {
            throw EnrollmentError.invalidInviteId
        }
        let approver = try approverIdentity()
        let signed = client.withIdentity(approver)
        let listed: EnrollPendingListResult
        do {
            listed = try await signed.enrollPending(inviteId: inviteId)
        } catch let error as TinyWebClientError {
            // A box that only serves the list shape answers the
            // invite query with a refusal; fall back to listing
            // and filtering here. Other refusals surface.
            guard error.status != nil else { throw error }
            listed = try await signed.enrollPendingList()
        }
        // No second list call when empty: the fallback above has
        // already listed everything (and its failure surfaces),
        // and filtering below keys strictly on the shown invite,
        // so an empty result here is a genuine "nobody waiting".
        var joiners: [PendingJoiner] = []
        for result in listed.entries where result.status == "pending"
            && result.invite_id?.lowercased() == inviteId {
            let rawCode = result.code ?? ""
            let hash = result.code_hash?.trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased() ?? ""
            let hasHash = (try? TinyWebHex.decode(hash))?.count == 32
            guard !rawCode.isEmpty || hasHash else { continue }
            joiners.append(try pendingJoiner(
                from: result, fallbackCode: rawCode.isEmpty ? "" : rawCode))
        }
        return (joiners, listed.can)
    }

    /// Mints the Bluetooth presence challenge for a pending
    /// enrollment, signed as this enrolled parent. The nonce
    /// comes back exactly once and lives 2 minutes; minting
    /// again replaces it.
    public func presenceChallenge(code: String) async throws -> EnrollPresenceChallengeResult {
        let approver: TinyWebIdentity
        do {
            approver = try identity()
        } catch is EnrollmentError {
            throw ApproveJoinError.notEnrolled
        }
        return try await client.withIdentity(approver).enrollPresenceChallenge(code: code)
    }

    /// Mints the Bluetooth presence challenge for one pending,
    /// naming it the way the pending is identified: `code_hash`
    /// for a hash-identified pending, `code` when it carries the
    /// raw code.
    public func presenceChallenge(for pending: PendingJoiner) async throws -> EnrollPresenceChallengeResult {
        let approver: TinyWebIdentity
        do {
            approver = try identity()
        } catch is EnrollmentError {
            throw ApproveJoinError.notEnrolled
        }
        let signed = client.withIdentity(approver)
        if !pending.code.isEmpty {
            return try await signed.enrollPresenceChallenge(code: pending.code)
        }
        guard let codeHash = pending.codeHash, !codeHash.isEmpty else {
            throw ApproveJoinError.codeUnknownOrExpired(
                "We could not find that join request. Ask them to try again.")
        }
        return try await signed.enrollPresenceChallenge(codeHash: codeHash)
    }

    // MARK: Joiner-side presence proof

    /// Enrollment token this joining phone serves as the first
    /// 8 bytes of its identity characteristic value while it waits.
    public func presenceIdentityToken() throws -> Data {
        guard let meta = try store.loadMeta(), let code = meta.code else {
            throw EnrollmentError.noPendingPairing
        }
        return Presence.token(forPairingCode: code)
    }

    /// Full identity characteristic value for this joining phone:
    /// token bytes followed by the UTF-8 display name.
    public func presenceIdentityValue() throws -> Data {
        Presence.identityValue(token: try presenceIdentityToken(), displayName: try presenceDisplayName()) ?? Data()
    }

    /// The display name this joining phone serves over Bluetooth.
    public func presenceDisplayName() throws -> String {
        guard let meta = try store.loadMeta() else { throw EnrollmentError.noIdentity }
        return meta.displayName
    }

    /// Signs the presence transcript with OUR device key: the
    /// answer to a parent's CHALLENGE write. The transcript is
    /// SHA256("TWPRESENCE\0" || nonce || enrollment_id ||
    /// parent_device_pubkey), where enrollment_id is this
    /// pairing's code_hash (see `Presence.enrollmentId`).
    public func signPresenceProof(nonce: Data, parentDevicePubkey: Data) throws -> Data {
        guard let meta = try store.loadMeta(), let code = meta.code else {
            throw EnrollmentError.noPendingPairing
        }
        let joiner = try identity()
        let digest = try Digests.presenceDigest(
            nonce: nonce,
            enrollmentId: Presence.enrollmentId(forPairingCode: code),
            parentDevicePubkey: parentDevicePubkey
        )
        return try SodiumKit.signDetached(message: digest, secretKey: joiner.device.secretKey)
    }

    /// Approves a looked-up join in person: signs the approval
    /// digest over the joiner's keys and certificate hash with
    /// OUR device key and posts it together with the Bluetooth
    /// presence proof (the challenge nonce + the joiner's
    /// signature over it), so the node can check the two phones
    /// were together. The proof is required — there is no
    /// approval without it. Node errors surface unchanged.
    @discardableResult
    public func approvePendingJoin(
        _ pending: PendingJoiner,
        presenceNonceHex: String,
        presenceSignatureHex: String,
        role: FamilyRole? = nil,
        fledglingSponsorMemberPubkey: String? = nil
    ) async throws -> EnrollApproveResult {
        let approver: TinyWebIdentity
        do {
            approver = try identity()
        } catch is EnrollmentError {
            throw ApproveJoinError.notEnrolled
        }
        let certHash = try TinyWebHex.decode(pending.certHash)
        let joinerMember = try TinyWebHex.decode(pending.memberPubkey)
        let joinerDevice = try TinyWebHex.decode(pending.devicePubkey)
        let timestamp = nowProvider()
        let effectiveRole = role ?? .user
        if effectiveRole == .fledgling,
           fledglingSponsorMemberPubkey == nil
            || fledglingSponsorMemberPubkey?.isEmpty == true {
            throw TinyWebClientError.decoding(
                "A fledgling needs a sponsor: pick a sponsor first.")
        }
        var sponsorOrZero = Data(repeating: 0, count: 32)
        if effectiveRole == .fledgling,
           let fledglingSponsorMemberPubkey {
            sponsorOrZero = try TinyWebHex.decode(fledglingSponsorMemberPubkey)
        }
        let digest = try Digests.enrollmentApprovalDigestV2(
            memberPubkey: joinerMember, devicePubkey: joinerDevice,
            certHash: certHash, timestamp: timestamp,
            roleByte: effectiveRole.enrollmentApprovalRoleByte,
            sponsorOrZero: sponsorOrZero
        )
        let signature = try SodiumKit.signDetached(
            message: digest, secretKey: approver.device.secretKey
        )
        // Name the pending the way it is identified: raw code
        // when present, else its code hash (the invite-list
        // shape). The node accepts either.
        if !pending.code.isEmpty {
            return try await client.enrollApprove(
                code: pending.code,
                timestamp: timestamp,
                signatureHex: signature.twHex,
                approverMemberPubkeyHex: approver.memberPubkeyHex,
                approverDevicePubkeyHex: approver.devicePubkeyHex,
                presenceNonceHex: presenceNonceHex,
                presenceSignatureHex: presenceSignatureHex,
                role: role,
                fledglingSponsorMemberPubkey: fledglingSponsorMemberPubkey
            )
        }
        guard let codeHash = pending.codeHash, !codeHash.isEmpty else {
            throw ApproveJoinError.codeUnknownOrExpired(
                "We could not find that join request. Ask them to try again.")
        }
        return try await client.enrollApprove(
            codeHash: codeHash,
            timestamp: timestamp,
            signatureHex: signature.twHex,
            approverMemberPubkeyHex: approver.memberPubkeyHex,
            approverDevicePubkeyHex: approver.devicePubkeyHex,
            presenceNonceHex: presenceNonceHex,
            presenceSignatureHex: presenceSignatureHex,
            role: role,
            fledglingSponsorMemberPubkey: fledglingSponsorMemberPubkey
        )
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
            updated.inviteId = nil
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
        updated.inviteId = nil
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
        // Derive from this manager own client so the copy keeps
        // its transport and clock. A fresh client here silently
        // falls back to the live network - every signed call then
        // fails, and the app loads nobody (the multi-family
        // switch bug: people lists came back empty).
        var config = configuration
        // This family's own stored pin is authoritative (a load
        // failure still throws and fails closed): a caller-built
        // configuration carrying another family's pin must never
        // leak into this family's signed client, and a family
        // with no stored pin gets no pin.
        config.tlsCertSha256 = TlsPinning.normalizeFingerprint(
            try storedTlsPin())
        return client.withConfiguration(config).withIdentity(try identity())
    }

    /// Marks a keys-phase identity as enrolled after a successful
    /// remote redeem (the box has already enrolled this member).
    public func markEnrolledAfterRemoteRedeem() throws {
        guard var meta = try store.loadMeta() else { throw EnrollmentError.noIdentity }
        meta.phase = .enrolled
        meta.code = nil
        meta.expiresAt = nil
        meta.enrolledAt = nowProvider()
        try store.saveMeta(meta)
    }

    /// Forgets the enrollment identity (`resetEnrollment`):
    /// member + device seeds and the meta only. The node-side
    /// enrollment is deliberately NOT changed.
    public func reset() throws {
        try store.resetEnrollment()
    }
}

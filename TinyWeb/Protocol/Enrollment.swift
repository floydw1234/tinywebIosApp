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
}

// MARK: - Join payload (joiner -> parent, out of band)

/// What the joining phone hands to a parent phone so the parent
/// can approve it. The node never returns these details, so the
/// joiner carries them: the node is still checked before signing
/// (see `EnrollmentManager.approveJoin`).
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

    /// The payload as one JSON string, as shown as a QR code and
    /// copied by the "Copy join info" button.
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

/// Plain failures of `EnrollmentManager.approveJoin`, in the
/// order they can occur: the pasted text, then who we are,
/// then what the node says about the code, then asking the node.
public enum ApproveJoinError: Error, Equatable {
    case malformedPayload(String)
    case notEnrolled
    case codeUnknownOrExpired(String)
    case codeAlreadyUsed
    case pubkeyMismatch
}

/// Who is asking to join, as the signed `GET /enroll/pending`
/// lookup returns them for a still-pending code. Everything a
/// parent needs to check the person and sign the approval.
public struct PendingJoiner: Equatable {
    public var code: String
    public var displayName: String
    public var deviceLabel: String
    public var memberPubkey: String // hex, 32 bytes
    public var devicePubkey: String // hex, 32 bytes
    public var certHash: String // hex, 32 bytes
    public var expiresAt: UInt64?

    public init(
        code: String,
        displayName: String,
        deviceLabel: String,
        memberPubkey: String,
        devicePubkey: String,
        certHash: String,
        expiresAt: UInt64? = nil
    ) {
        self.code = code
        self.displayName = displayName
        self.deviceLabel = deviceLabel
        self.memberPubkey = memberPubkey
        self.devicePubkey = devicePubkey
        self.certHash = certHash
        self.expiresAt = expiresAt
    }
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
    /// The scoped store this manager reads/writes (one family's
    /// slice of the `FamilyStore` in the multi-family app).
    let store: EnrollmentStoring
    private var client: TinyWebClient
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

    /// Points every call from now on at another family box,
    /// keeping the API key. A scanned code carries its box, so
    /// joining or setting up always talks to that box.
    public func useNode(_ baseURL: URL) {
        client = client.withBaseURL(baseURL)
    }

    /// This manager's client re-pointed at another family box,
    /// keeping transport, API key and clock — the template from
    /// which per-family managers (and their signed clients) are
    /// built when the phone switches families.
    public func clientForNode(_ baseURL: URL) -> TinyWebClient {
        client.withBaseURL(baseURL)
    }

    /// A manager for one family: the given scoped store, this
    /// manager's transport/API key/clock, pointed at `nodeURL`.
    /// Switching families is simply constructing this.
    public func managerForFamily(
        store: EnrollmentStoring, nodeURL: URL
    ) -> EnrollmentManager {
        EnrollmentManager(
            store: store, client: client.withBaseURL(nodeURL), now: nowProvider
        )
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
    public func begin(inviteCode: String? = nil) async throws -> EnrollBeginResult {
        guard let meta = try store.loadMeta() else { throw EnrollmentError.noIdentity }
        _ = try identity() // fail loudly if the seeds are gone
        let cert = try buildDeviceCertificate()
        let certHex = cert.encoded().twHex
        let result = try await client.enrollBegin(
            memberPubkeyHex: meta.memberPubkey,
            devicePubkeyHex: meta.devicePubkey,
            displayName: meta.displayName,
            deviceCertHex: certHex,
            inviteCode: inviteCode
        )
        var updated = meta
        updated.phase = .pending
        updated.code = result.code
        updated.expiresAt = result.expires_at
        updated.deviceCertHex = certHex
        try store.saveMeta(updated)
        return result
    }

    /// The live pairing code to display, while pending.
    public func pendingCode() throws -> String? {
        try store.loadMeta()?.code
    }

    /// The join payload this (joining) phone shows a parent, built
    /// from the pending meta. Throws `missingDeviceCert` when the
    /// pending pairing predates certificate retention — a rebuilt
    /// certificate would not match what the node holds.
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

    /// Checks a pasted payload against the node WITHOUT signing
    /// or approving: the code must be pending and the node's keys
    /// must match the payload's. Used by the "Look up" step.
    @discardableResult
    public func checkJoinPayload(_ payload: JoinPayload) async throws -> EnrollStatusResult {
        let status = try await client.enrollStatus(code: payload.code)
        switch status.status {
        case "pending":
            guard let member = status.member_pubkey, let device = status.device_pubkey,
                  member.lowercased() == payload.memberPubkey.lowercased(),
                  device.lowercased() == payload.devicePubkey.lowercased() else {
                throw ApproveJoinError.pubkeyMismatch
            }
            return status
        case "approved":
            throw ApproveJoinError.codeAlreadyUsed
        case "expired":
            throw ApproveJoinError.codeUnknownOrExpired("This join request has expired. Ask them to try again.")
        case "unknown":
            throw ApproveJoinError.codeUnknownOrExpired("This join request is no longer open. Check you pasted the whole thing, and ask them to try again if it looks right.")
        default:
            throw ApproveJoinError.codeUnknownOrExpired("This join request is no longer open. Ask them to try again.")
        }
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
        let approver: TinyWebIdentity
        do {
            approver = try identity()
        } catch is EnrollmentError {
            throw ApproveJoinError.notEnrolled
        }
        let result = try await client.withIdentity(approver).enrollPending(code: code)
        switch result.status {
        case "pending":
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
            return PendingJoiner(
                code: code,
                displayName: name,
                deviceLabel: label,
                memberPubkey: member,
                devicePubkey: device,
                certHash: certHash,
                expiresAt: result.expires_at
            )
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

    /// Mints a single-use join code for someone else, signed as
    /// this enrolled parent. The code comes back exactly once.
    public func createInvite() async throws -> EnrollInviteResult {
        let approver: TinyWebIdentity
        do {
            approver = try identity()
        } catch is EnrollmentError {
            throw ApproveJoinError.notEnrolled
        }
        return try await client.withIdentity(approver).enrollInvite()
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

    // MARK: Joiner-side presence proof

    /// What this joining phone advertises while it waits: the
    /// service-data a parent matches against this enrollment.
    public func presenceServiceData() throws -> Data {
        guard let meta = try store.loadMeta(), let code = meta.code else {
            throw EnrollmentError.noPendingPairing
        }
        return Presence.serviceData(forPairingCode: code)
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

    /// Approves a looked-up join: signs the approval digest over
    /// the joiner's keys and certificate hash with OUR device key
    /// and posts it. With a presence nonce + the joiner's
    /// Bluetooth signature the node also checks the two phones
    /// were together. Node errors surface unchanged.
    @discardableResult
    public func approvePendingJoin(
        _ pending: PendingJoiner,
        presenceNonceHex: String? = nil,
        presenceSignatureHex: String? = nil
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
        let digest = try Digests.enrollmentApprovalDigest(
            memberPubkey: joinerMember, devicePubkey: joinerDevice,
            certHash: certHash, timestamp: timestamp
        )
        let signature = try SodiumKit.signDetached(
            message: digest, secretKey: approver.device.secretKey
        )
        return try await client.enrollApprove(
            code: pending.code,
            timestamp: timestamp,
            signatureHex: signature.twHex,
            approverMemberPubkeyHex: approver.memberPubkeyHex,
            approverDevicePubkeyHex: approver.devicePubkeyHex,
            presenceNonceHex: presenceNonceHex,
            presenceSignatureHex: presenceSignatureHex
        )
    }

    /// Approves by code in one step: look the code up, then sign.
    @discardableResult
    public func approveJoin(code: String) async throws -> EnrollApproveResult {
        let pending = try await lookupPendingJoin(code: code)
        return try await approvePendingJoin(pending)
    }

    /// Approves someone else's join (parent path): parses the
    /// payload, cross-checks its keys against the node so a
    /// tampered payload is never signed, signs the approval with
    /// OUR device key, and posts it. Node errors (for example a
    /// 403 for a parent the node does not recognise) surface as
    /// `TinyWebClientError.node`, unchanged.
    @discardableResult
    public func approveJoin(payload: String) async throws -> EnrollApproveResult {
        let parsed: JoinPayload
        do {
            parsed = try JoinPayload.decoded(from: payload)
        } catch let error as JoinPayloadError {
            throw ApproveJoinError.malformedPayload(Self.joinPayloadMessage(error))
        } catch {
            throw ApproveJoinError.malformedPayload("That join info could not be read. Check you pasted the whole thing and try again.")
        }
        // We must be a joined parent ourselves before signing.
        let approver: TinyWebIdentity
        do {
            approver = try identity()
        } catch is EnrollmentError {
            throw ApproveJoinError.notEnrolled
        }
        _ = try await checkJoinPayload(parsed)
        let certHash = Digests.sha256(try parsed.certData())
        let joinerMember = try TinyWebHex.decode(parsed.memberPubkey)
        let joinerDevice = try TinyWebHex.decode(parsed.devicePubkey)
        let timestamp = nowProvider()
        let digest = try Digests.enrollmentApprovalDigest(
            memberPubkey: joinerMember, devicePubkey: joinerDevice,
            certHash: certHash, timestamp: timestamp
        )
        let signature = try SodiumKit.signDetached(
            message: digest, secretKey: approver.device.secretKey
        )
        return try await client.enrollApprove(
            code: parsed.code,
            timestamp: timestamp,
            signatureHex: signature.twHex,
            approverMemberPubkeyHex: approver.memberPubkeyHex,
            approverDevicePubkeyHex: approver.devicePubkeyHex
        )
    }

    private static func joinPayloadMessage(_ error: JoinPayloadError) -> String {
        switch error {
        case .empty, .invalidJSON, .encodingFailed:
            return "That join info could not be read. Check you pasted the whole thing and try again."
        case .emptyField, .invalidHex:
            return "That join info is incomplete. Check you pasted the whole thing and try again."
        }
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
        // Derive from this manager own client so the copy keeps
        // its transport and clock. A fresh client here silently
        // falls back to the live network - every signed call then
        // fails, and the app loads nobody (the multi-family
        // switch bug: people lists came back empty).
        client.withBaseURL(configuration.baseURL)
            .withIdentity(try identity())
    }

    /// Forgets the enrollment identity (`resetEnrollment`):
    /// member + device seeds and the meta only. The node-side
    /// enrollment is deliberately NOT changed.
    public func reset() throws {
        try store.resetEnrollment()
    }
}

import Foundation

/// Stored ratchet state for one (session, sender) pair, mirroring
/// `StoredSession` in groupSession.ts. Chain keys are hex; seeds
/// never appear here (they stay in the Keychain).
public struct StoredGroupSession: Codable, Equatable {
    public var sessionId: String // hex
    public var groupId: String // hex
    public var senderMember: String // hex
    public var senderDevice: String // hex
    public var direction: String // "own" | "received"
    /// Chain key for nextIndex (hex). Advances one-way as this phone
    /// sends; for a received session it stays where it was.
    public var chainKey: String
    public var nextIndex: UInt64
    /// Received: message keys for skipped indices, by index. Only in a
    /// session from before `firstKey`.
    public var skipped: [String: String]
    /// Own: message key per sent index. Only from before `firstKey`.
    public var sentKeys: [String: String]
    public var createdAt: UInt64
    /// The earliest chain key this phone has, and its message: it opens
    /// that one and all later ones. Nil in a session from before chats
    /// were kept for good, until there is an earlier one than `chainKey`.
    public var firstKey: String?
    public var firstIndex: UInt64?
    /// From which message on the key is saved on the box for this
    /// person's next phone.
    public var savedFrom: UInt64?

    public init(
        sessionId: String, groupId: String, senderMember: String, senderDevice: String,
        direction: String, chainKey: String, nextIndex: UInt64,
        skipped: [String: String] = [:], sentKeys: [String: String] = [:], createdAt: UInt64
    ) {
        self.sessionId = sessionId
        self.groupId = groupId
        self.senderMember = senderMember
        self.senderDevice = senderDevice
        self.direction = direction
        self.chainKey = chainKey
        self.nextIndex = nextIndex
        self.skipped = skipped
        self.sentKeys = sentKeys
        self.createdAt = createdAt
    }

    /// The first message whose key can be worked out, with its chain key.
    var opensFrom: (index: UInt64, chainKey: String) {
        if let firstKey, let firstIndex, firstIndex <= nextIndex { return (firstIndex, firstKey) }
        return (nextIndex, chainKey)
    }

    /// The key of a message before `opensFrom`, if it was kept by itself.
    func keptKey(_ index: UInt64) -> Data? {
        (sentKeys[String(index)] ?? skipped[String(index)]).flatMap { try? TinyWebHex.decode($0) }
    }
}

/// Per-group bookkeeping, mirroring `GroupState` in groupSession.ts.
public struct GroupMembershipState: Codable, Equatable {
    public var membersKey: String
    public var metadataParents: [String]
    public var ownSessionId: String?

    public init(membersKey: String = "", metadataParents: [String] = [], ownSessionId: String? = nil) {
        self.membersKey = membersKey
        self.metadataParents = metadataParents
        self.ownSessionId = ownSessionId
    }
}

/// The JSON state file: sessions + group state. `plaintextCache` holds
/// texts opened before sessions kept their first key; nothing is added,
/// and a session's texts go once it has that key and can open them again.
public struct GroupSessionStoreFile: Codable, Equatable {
    public var sessions: [String: StoredGroupSession] = [:]
    public var groupState: [String: GroupMembershipState] = [:]
    public var plaintextCache: [String: String] = [:]
    /// Nil until this phone first gave out a key.
    public var readers: KnownReaders?

    public init() {}
}

public enum GroupSessionError: Error, Equatable {
    case identityUnavailable(String)
    case malformed(String)
    case shareRejected(String)
    case sessionMissing(String)
    /// The node retired this session after a membership change
    /// (HTTP 403). The session has been marked stale; the caller
    /// keeps its draft and sends again to rotate + resend.
    case sessionRetired(groupIdHex: String, nodeMessage: String)
}

/// Result of `GroupSessionManager.encryptGroupMessage`.
public struct EncryptedGroupSend {
    public var message: Message
    public var sessionId: String
    public var index: UInt64
    public var shareWarnings: [String]
    public var metadataWarnings: [String]
}

/// Result of `GroupSessionManager.decryptGroupMessage`: exactly
/// one of `text` / `error` is set, mirroring `GroupDecryptResult`.
public struct GroupDecryptResult: Equatable {
    public var text: String?
    public var error: String?
    /// Set when this phone has no key for it, which it may still get.
    public var lacksKey = false

    public init(text: String? = nil, error: String? = nil, lacksKey: Bool = false) {
        self.text = text
        self.error = error
        self.lacksKey = lacksKey
    }
}

/// The stateful group session machine, mirroring
/// `webui/src/utils/groupSession.ts` (and Rust `sessions.rs`):
/// hash ratchet + XChaCha20-Poly1305 AEAD, GroupKeyShare envelopes
/// (content type 25), sender state persisted BEFORE sealing.
/// Unlike the page, it keeps the first key of each session, so that a
/// message can be opened in any order and as long as the box has it.
///
/// Storage: seeds stay in the Keychain (via the identity
/// provider); this machine's state (chain keys, skipped keys, sent
/// keys, group state, plaintext display cache) lives in the app
/// documents directory, sealed (`GroupSessionFile`).
public final class GroupSessionManager {
    public static let stateFileName = "tinyweb-group-sessions-v1.json"

    private let identityProvider: () throws -> TinyWebIdentity
    /// The file this manager persists to (in the app, the one
    /// file bound to its family by id).
    let stateFileURL: URL
    private let lock = NSLock()
    /// What the state file holds, once `lockStore` has read it.
    private var storeFile = GroupSessionStoreFile()
    private var isLoaded = false
    private var readerNews = KnownReaders.News()
    /// Worked out from the sessions' keys, by session.
    private var chains: [String: GroupKeyChain] = [:]
    /// Messages opened since the app started. The signature says nothing
    /// about the session and the number, so they have to match as well.
    private var opened: [OpenedMessage: String] = [:]
    private struct OpenedMessage: Hashable {
        let signature: Data
        let session: Data
        let index: UInt64
    }
    /// When the box was last asked for a session's keys, and which it
    /// won't keep.
    private var askedFor: [String: Date] = [:]
    private var notSaved: Set<String> = []
    private var boxKeepsKeys = true
    private var hasReadShares = false

    /// - Parameters:
    ///   - identityProvider: supplies the enrolled member+device
    ///     keypairs (from `EnrollmentManager.identity()` in the app).
    ///   - stateFileURL: injectable for tests; defaults to the
    ///     documents directory.
    public init(
        identityProvider: @escaping () throws -> TinyWebIdentity,
        stateFileURL: URL? = nil
    ) {
        self.identityProvider = identityProvider
        self.stateFileURL = stateFileURL ?? GroupSessionManager.defaultStateFileURL()
    }

    public static func defaultStateFileURL() -> URL {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return documents.appendingPathComponent(stateFileName)
    }

    /// Takes the lock, with the state read from its file. A file
    /// that cannot be read yet (the phone has not been unlocked
    /// since it started) is tried again next time, and nothing is
    /// written over it until then.
    private func lockStore() {
        lock.lock()
        if !isLoaded { isLoaded = (try? loadLocked()) != nil }
    }

    private func loadLocked() throws {
        let key = try? fileKey()
        do {
            let found = try GroupSessionFile.read(stateFileURL, keys: key.map { [$0] } ?? [])
            storeFile = found?.state ?? GroupSessionStoreFile()
            if let found, !found.sealed, let key {
                try? GroupSessionFile.write(found.state, to: stateFileURL, key: key)
            }
        } catch GroupSessionFile.Failure.unreadable where key != nil {
            // Never written by this phone's key, or damaged: chats
            // start over, and the file is kept beside the new one.
            let aside = stateFileURL.appendingPathExtension("unreadable")
            try? FileManager.default.removeItem(at: aside)
            try FileManager.default.moveItem(at: stateFileURL, to: aside)
            storeFile = GroupSessionStoreFile()
        }
    }

    private func fileKey() throws -> Data {
        try GroupSessionFile.key(deviceSeed: identity().device.seed)
    }

    private func persistLocked() throws {
        guard isLoaded else {
            throw GroupSessionError.malformed("group chat state could not be read yet")
        }
        try GroupSessionFile.write(storeFile, to: stateFileURL, key: fileKey())
    }

    private func identity() throws -> TinyWebIdentity {
        do {
            return try identityProvider()
        } catch {
            throw GroupSessionError.identityUnavailable(error.localizedDescription)
        }
    }

    // MARK: Share construction + verification

    /// Builds one signed share envelope (`buildShareEnvelope`):
    /// the GroupKeyShare rides in the clear as the payload, signed
    /// by the sender DEVICE key over TWGROUPSHARE; the root key is
    /// the envelope's single keywrap (box to the recipient device).
    public func buildShareEnvelope(
        recipientMember: Data,
        recipientDevice: Data,
        groupId: Data,
        sessionId: Data,
        rootKey: Data,
        createdAt: UInt64,
        identity: TinyWebIdentity
    ) throws -> Envelope {
        let wrap = try SodiumKit.wrapKey(rootKey, recipientEd25519PublicKey: recipientDevice)
        let wrappedKeyHash = Digests.sha256(wrap.wrappedKey)
        var share = GroupKeyShare(
            groupId: groupId,
            sessionId: sessionId,
            senderMemberPubkey: identity.member.publicKey,
            senderDevicePubkey: identity.device.publicKey,
            recipientMemberPubkey: recipientMember,
            recipientDevicePubkey: recipientDevice,
            createdAt: createdAt,
            wrappedKeyHash: wrappedKeyHash,
            signature: Data()
        )
        share.signature = try SodiumKit.signDetached(
            message: try Digests.groupShareDigest(share: share),
            secretKey: identity.device.secretKey
        )
        let shareBytes = share.encoded()
        let header = EnvelopeHeader(
            version: 1,
            contentType: TinyWebContentType.groupKeyShare,
            schemaVersion: 1,
            timestamp: createdAt,
            senderPubkey: identity.device.publicKey,
            recipientsPubkey: [recipientDevice],
            groupId: groupId
        )
        let envelopeDigest = try Digests.envelopeDigest(header: header, ciphertext: shareBytes)
        let envelopeSignature = try SodiumKit.signDetached(
            message: envelopeDigest,
            secretKey: identity.device.secretKey
        )
        return Envelope(
            header: header,
            payloadNonce: Data(repeating: 0, count: 24),
            ephemeralPubkey: wrap.ephemeralPubkey,
            payloadCiphertext: shareBytes,
            keywraps: [KeyWrap(
                recipientPubkey: recipientDevice,
                keyNonce: wrap.keyNonce,
                wrappedKey: wrap.wrappedKey
            )],
            signature: envelopeSignature
        )
    }

    /// Client-side share verification, mirroring the page's
    /// `verifyShareSignature` exactly: structure, header/payload
    /// agreement, the wrap binding, then both signatures (envelope
    /// + share) under the sender DEVICE key. Returns an error
    /// string, or nil when the share is well-formed. Enrollment /
    /// cert trust is enforced by the node at submit + ingest
    /// (sessions.rs `verify_share_envelope`), as on the page.
    public static func verifyShare(envelope: Envelope, share: GroupKeyShare) -> String? {
        if envelope.header.contentType != TinyWebContentType.groupKeyShare {
            return "envelope is not a group key share"
        }
        if envelope.header.senderPubkey != share.senderDevicePubkey {
            return "header sender is not the share sender device"
        }
        if envelope.header.recipientsPubkey.count != 1
            || envelope.header.recipientsPubkey[0] != share.recipientDevicePubkey {
            return "header recipients are not the share recipient device"
        }
        if envelope.header.groupId != share.groupId {
            return "header group is not the share group"
        }
        if envelope.keywraps.count != 1 { return "share envelope must carry exactly one key wrap" }
        let wrap = envelope.keywraps[0]
        if wrap.recipientPubkey != share.recipientDevicePubkey {
            return "key wrap does not name the share recipient device"
        }
        if Digests.sha256(wrap.wrappedKey) != share.wrappedKeyHash {
            return "key wrap does not match the share wrapped_key_hash"
        }
        guard let envelopeDigest = try? Digests.envelopeDigest(
            header: envelope.header, ciphertext: envelope.payloadCiphertext
        ), SodiumKit.verifyDetached(
            signature: envelope.signature, message: envelopeDigest, publicKey: share.senderDevicePubkey
        ) else { return "envelope signature does not verify" }
        guard let digest = try? Digests.groupShareDigest(share: share) else {
            return "share digest cannot be computed"
        }
        if !SodiumKit.verifyDetached(
            signature: share.signature, message: digest, publicKey: share.senderDevicePubkey
        ) {
            return "share signature does not verify"
        }
        return nil
    }

    // MARK: Session lifecycle

    /// Starts a fresh sender session (`startGroupSession` minus
    /// the network): random root + session id, our `own` ratchet
    /// state persisted, one share envelope built per recipient
    /// device. Returns the envelopes for the caller to submit.
    /// Per-device build failures are warnings; if every share
    /// fails, the whole start throws.
    @discardableResult
    public func startSession(
        groupIdHex: String,
        devices: [ShareRecipientDevice],
        metadataParents: [String] = [],
        boxReaderPubkeys: [String] = [],
        now: UInt64 = UInt64(Date().timeIntervalSince1970)
    ) throws -> (sessionId: String, envelopes: [Data], warnings: [String]) {
        let identity = try identity()
        guard let groupId = try? TinyWebHex.decode(groupIdHex), groupId.count == 16 else {
            throw GroupSessionError.malformed("group id is not 16 bytes hex")
        }
        let rootKey = try SodiumKit.randomBytes(count: 32)
        let sessionId = try SodiumKit.randomBytes(count: 16)
        let sessionIdHex = sessionId.twHex

        lockStore()
        defer { lock.unlock() }
        var session = StoredGroupSession(
            sessionId: sessionIdHex,
            groupId: groupIdHex,
            senderMember: identity.member.publicKey.twHex,
            senderDevice: identity.device.publicKey.twHex,
            direction: "own",
            chainKey: rootKey.twHex,
            nextIndex: 0,
            createdAt: now
        )
        session.firstKey = session.chainKey
        session.firstIndex = 0
        storeFile.sessions[sessionIdHex] = session
        var groupState = storeFile.groupState[groupIdHex] ?? GroupMembershipState()
        groupState.metadataParents = metadataParents
        groupState.ownSessionId = sessionIdHex
        storeFile.groupState[groupIdHex] = groupState
        try persistLocked()

        var envelopes: [Data] = []
        var warnings: [String] = []
        for device in devices {
            do {
                let envelope = try buildShareEnvelope(
                    recipientMember: TinyWebHex.decode(device.member_pubkey),
                    recipientDevice: TinyWebHex.decode(device.device_pubkey),
                    groupId: groupId,
                    sessionId: sessionId,
                    rootKey: rootKey,
                    createdAt: now,
                    identity: identity
                )
                envelopes.append(envelope.encoded())
            } catch {
                warnings.append("share to device \(TinyWebHex.short(device.device_pubkey)) failed: \(error.localizedDescription)")
            }
        }
        for readerPubkey in boxReaderPubkeys {
            do {
                let reader = try TinyWebHex.decode(readerPubkey)
                let envelope = try buildShareEnvelope(
                    recipientMember: reader,
                    recipientDevice: reader,
                    groupId: groupId,
                    sessionId: sessionId,
                    rootKey: rootKey,
                    createdAt: now,
                    identity: identity
                )
                envelopes.append(envelope.encoded())
            } catch {
                warnings.append("share to box reader \(TinyWebHex.short(readerPubkey)) failed: \(error.localizedDescription)")
            }
        }
        let attempted = devices.count + boxReaderPubkeys.count
        if attempted > 0 && warnings.count == attempted {
            throw GroupSessionError.malformed("Could not hand out the group key to any device: \(warnings.joined(separator: "; "))")
        }
        return (sessionIdHex, envelopes, warnings)
    }

    /// The current own session for a group, starting one (via
    /// `start`, which fetches the node's distribution) if none.
    public func currentOwnSessionId(groupIdHex: String) -> String? {
        lockStore(); defer { lock.unlock() }
        guard let sessionId = storeFile.groupState[groupIdHex]?.ownSessionId,
              storeFile.sessions[sessionId]?.direction == "own" else { return nil }
        return sessionId
    }

    /// Clears all local group-session state (enrollment reset):
    /// sessions, group state and the plaintext cache, in memory
    /// and the state file. Needs no keys: they may be gone already.
    public func resetAllState() throws {
        lock.lock(); defer { lock.unlock() }
        if FileManager.default.fileExists(atPath: stateFileURL.path) {
            try FileManager.default.removeItem(at: stateFileURL)
        }
        storeFile = GroupSessionStoreFile()
        chains = [:]
        opened = [:]
        askedFor = [:]
        notSaved = []
        boxKeepsKeys = true
        hasReadShares = false
        isLoaded = true
    }

    /// Leaves our own session for a group so the next send rotates
    /// (`markGroupSessionStale`). What was sent under it can still be read.
    public func markGroupSessionStale(groupIdHex: String) {
        lockStore(); defer { lock.unlock() }
        if storeFile.groupState[groupIdHex]?.ownSessionId != nil {
            storeFile.groupState[groupIdHex]?.ownSessionId = nil
            try? persistLocked()
        }
    }

    /// Records a group's member list (`noteGroupMembers`): returns
    /// true when it changed since last seen, in which case our own
    /// session is marked stale so the next send starts fresh.
    @discardableResult
    public func noteGroupMembers(_ group: NodeGroup) -> Bool {
        noteGroupMembers(groupIdHex: group.group_id, membersHex: group.members)
    }

    @discardableResult
    public func noteGroupMembers(groupIdHex: String, membersHex: [String]) -> Bool {
        let membersKey = membersHex.sorted().joined(separator: ",")
        lockStore()
        let previous = storeFile.groupState[groupIdHex]?.membersKey
        var groupState = storeFile.groupState[groupIdHex] ?? GroupMembershipState()
        groupState.membersKey = membersKey
        storeFile.groupState[groupIdHex] = groupState
        try? persistLocked()
        lock.unlock()
        if let previous, !previous.isEmpty, previous != membersKey {
            markGroupSessionStale(groupIdHex: groupIdHex)
            return true
        }
        return false
    }

    private func noteReadShares() {
        lock.lock(); defer { lock.unlock() }
        hasReadShares = true
    }

    /// Accepts one share envelope as this device (`accept_share`
    /// client half): verifies, unwraps the root with our device
    /// key, persists `received` state. Returns false when the
    /// share is not for us or the session is already held; throws
    /// `shareRejected` with the page's reason on a bad share.
    @discardableResult
    public func acceptShare(envelope: Envelope) throws -> Bool {
        let identity = try identity()
        let share = try GroupKeyShare(decoding: envelope.payloadCiphertext)
        guard share.recipientDevicePubkey == identity.device.publicKey else { return false }
        let sessionIdHex = share.sessionId.twHex
        lockStore()
        let held = storeFile.sessions[sessionIdHex]
        lock.unlock()
        if let held, held.opensFrom.index == 0 { return false }
        if let problem = GroupSessionManager.verifyShare(envelope: envelope, share: share) {
            throw GroupSessionError.shareRejected(problem)
        }
        guard envelope.keywraps.count == 1 else {
            throw GroupSessionError.shareRejected("no key wrap")
        }
        let rootKey = try SodiumKit.unwrapKey(
            wrappedKey: envelope.keywraps[0].wrappedKey,
            keyNonce: envelope.keywraps[0].keyNonce,
            ephemeralPubkey: envelope.ephemeralPubkey,
            ourKeyPair: identity.device
        )
        return try take(
            key: rootKey, from: 0, of: StoredGroupSession(
                sessionId: sessionIdHex,
                groupId: share.groupId.twHex,
                senderMember: share.senderMemberPubkey.twHex,
                senderDevice: share.senderDevicePubkey.twHex,
                direction: "received",
                chainKey: rootKey.twHex,
                nextIndex: 0,
                createdAt: share.createdAt
            ))
    }

    /// Takes the key of a session this phone lacks, or an earlier one of
    /// a session it has. One it has says whose it is and must follow from
    /// the earlier key, so no wrong key ever takes the place of a right one.
    private func take(
        key: Data, from index: UInt64, earlier: [UInt64: Data] = [:], of found: StoredGroupSession
    ) throws -> Bool {
        lockStore(); defer { lock.unlock() }
        let id = found.sessionId
        guard var session = storeFile.sessions[id] else {
            var new = found
            new.firstKey = key.twHex
            new.firstIndex = index
            for (index, key) in earlier { new.skipped[String(index)] = key.twHex }
            storeFile.sessions[id] = new
            try persistLocked()
            return true
        }
        let has = session.opensFrom
        guard index < has.index, session.senderMember.lowercased() == found.senderMember.lowercased(),
              var chain = GroupKeyChain(chainKey: key, first: index),
              chain.chainKey(at: has.index)?.twHex == has.chainKey.lowercased() else { return false }
        session.firstKey = key.twHex
        session.firstIndex = index
        for (index, key) in earlier where session.keptKey(index) == nil {
            session.skipped[String(index)] = key.twHex
        }
        if index == 0 {
            // It opens everything now: what was kept to do without it goes.
            session.skipped = [:]
            session.sentKeys = [:]
            storeFile.plaintextCache = storeFile.plaintextCache.filter { !$0.key.hasPrefix("\(id):") }
        }
        storeFile.sessions[id] = session
        chains[id] = chain
        try persistLocked()
        return true
    }

    /// Fetches shares addressed to this device and accepts the new
    /// ones (`acceptPendingShares`). Bad shares are warnings,
    /// never silently dropped.
    public func acceptPendingShares(using client: TinyWebClient) async throws -> (accepted: [String], warnings: [String]) {
        let identity = try identity()
        let fetched = try await client.getContentRecent(
            forHex: identity.device.publicKey.twHex,
            contentType: TinyWebContentType.groupKeyShare,
            // All at first, then what came since. Keys of older messages are
            // asked for by session (`fetchKeys`).
            limit: hasReadShares ? 20 : 200
        )
        noteReadShares()
        var accepted: [String] = []
        var warnings: [String] = []
        for item in fetched {
            do {
                let envelope = try Envelope(decoding: TinyWebHex.decode(item.envelope))
                let share = try GroupKeyShare(decoding: envelope.payloadCiphertext)
                if try acceptShare(envelope: envelope) {
                    accepted.append(share.sessionId.twHex)
                }
            } catch let error as GroupSessionError {
                if case .shareRejected(let reason) = error {
                    warnings.append("rejected a share: \(reason)")
                } else {
                    warnings.append("could not process a fetched share: \(error.localizedDescription)")
                }
            } catch {
                warnings.append("could not process a fetched share: \(error.localizedDescription)")
            }
        }
        return (accepted, warnings)
    }

    // MARK: Group messages

    /// Encrypts one group text under our sender session
    /// (`encryptGroupMessage` minus the network): the session must
    /// already exist (see `startSession` / `ensureSession(using:)`).
    /// Sender state advances and persists BEFORE sealing, so an
    /// index is never reused even on failure. The returned message
    /// also carries the metadata records to submit (content type
    /// 35) for "recipients and times" parents, if any.
    public func encryptGroupMessage(
        groupIdHex: String,
        membersHex: [String],
        text: String,
        now: UInt64 = UInt64(Date().timeIntervalSince1970),
        replyTo: String? = nil
    ) throws -> (send: EncryptedGroupSend, metadataEnvelopes: [Data]) {
        let identity = try identity()
        guard let sessionIdHex = currentOwnSessionId(groupIdHex: groupIdHex) else {
            throw GroupSessionError.sessionMissing("Sender session state is missing; start a session first.")
        }
        lockStore()
        guard var session = storeFile.sessions[sessionIdHex], session.direction == "own" else {
            lock.unlock()
            throw GroupSessionError.sessionMissing("Sender session state is missing; cannot encrypt the group message.")
        }
        let index = session.nextIndex
        guard let chainKey = try? TinyWebHex.decode(session.chainKey), chainKey.count == 32 else {
            lock.unlock()
            throw GroupSessionError.malformed("stored chain key is not 32 bytes")
        }
        let messageKey = Ratchet.messageKey(chainKey: chainKey)
        if session.firstKey == nil {
            session.firstKey = session.chainKey
            session.firstIndex = index
        }
        session.chainKey = Ratchet.nextChainKey(chainKey: chainKey).twHex
        session.nextIndex = index + 1
        storeFile.sessions[sessionIdHex] = session
        do {
            try persistLocked()
        } catch {
            lock.unlock()
            throw error
        }
        lock.unlock()

        guard let groupId = try? TinyWebHex.decode(groupIdHex),
              let sessionId = try? TinyWebHex.decode(sessionIdHex) else {
            throw GroupSessionError.malformed("group/session id is not hex")
        }
        let plaintext = GroupMessage(text: MessagePayload.encode(text: text, replyTo: replyTo), groupId: groupId, mediaRef: Data(), replyToTimestamp: 0).encoded()
        let nonce = Ratchet.messageNonce(messageKey: messageKey)
        let aad = Ratchet.groupMessageAAD(
            groupId: groupId, sessionId: sessionId, index: index,
            senderMemberPubkey: identity.member.publicKey
        )
        let ciphertext = try SodiumKit.aeadSeal(
            message: plaintext, key: messageKey, nonce: Data(nonce), additionalData: aad
        )
        let header = MessageHeader(
            version: 1,
            timestamp: now,
            senderPubkey: identity.member.publicKey,
            recipientsPubkey: membersHex.map { (try? TinyWebHex.decode($0)) ?? Data() },
            groupId: groupId
        )
        let digest = try Digests.messageDigest(header: header, ciphertext: ciphertext)
        let signature = try SodiumKit.signDetached(message: digest, secretKey: identity.member.secretKey)
        let message = Message(
            header: header,
            payloadNonce: Data(nonce),
            ephemeralPubkey: identity.device.publicKey,
            payloadCiphertext: ciphertext,
            keywraps: [],
            signature: signature,
            sessionId: sessionId,
            messageIndex: index
        )

        // Metadata records for non-member parents (page: emitted
        // alongside the send; failures are warnings, see caller).
        var metadataEnvelopes: [Data] = []
        lockStore()
        let parents = storeFile.groupState[groupIdHex]?.metadataParents ?? []
        lock.unlock()
        for parentHex in parents {
            if let envelope = try? buildMetadataEnvelope(
                groupId: groupId, sessionId: sessionId, messageIndex: index,
                timestamp: now, membersHex: membersHex, parentHex: parentHex, identity: identity
            ) {
                metadataEnvelopes.append(envelope)
            }
        }
        let send = EncryptedGroupSend(
            message: message, sessionId: sessionIdHex, index: index,
            shareWarnings: [], metadataWarnings: []
        )
        return (send, metadataEnvelopes)
    }

    private func buildMetadataEnvelope(
        groupId: Data, sessionId: Data, messageIndex: UInt64, timestamp: UInt64,
        membersHex: [String], parentHex: String, identity: TinyWebIdentity
    ) throws -> Data {
        guard let parent = try? TinyWebHex.decode(parentHex) else {
            throw GroupSessionError.malformed("metadata parent is not hex")
        }
        let metadata = ConversationMetadata(
            groupId: groupId,
            senderMemberPubkey: identity.member.publicKey,
            recipientMemberPubkeys: membersHex.map { (try? TinyWebHex.decode($0)) ?? Data() },
            messageTimestamp: timestamp,
            sessionId: sessionId,
            messageIndex: messageIndex
        )
        let payload = try SodiumKit.encryptPayload(
            plaintext: metadata.encoded(),
            recipientEd25519Pubkeys: [parent]
        )
        let header = EnvelopeHeader(
            version: 1,
            contentType: TinyWebContentType.conversationMetadata,
            schemaVersion: 1,
            timestamp: timestamp,
            senderPubkey: identity.member.publicKey,
            recipientsPubkey: [parent],
            groupId: groupId
        )
        let digest = try Digests.envelopeDigest(header: header, ciphertext: payload.ciphertext)
        let signature = try SodiumKit.signDetached(message: digest, secretKey: identity.member.secretKey)
        return Envelope(header: header, encryptedPayload: payload, signature: signature).encoded()
    }

    /// Decrypts one session message (`decryptGroupMessage`). The key is
    /// worked out from the session's first one, so the same message can be
    /// opened again and again, and an old one after a new one.
    public func decryptGroupMessage(_ message: Message) -> GroupDecryptResult {
        guard !message.sessionId.isEmpty else {
            return GroupDecryptResult(error: "not a session message")
        }
        let sessionIdHex = message.sessionId.twHex
        let senderHex = message.header.senderPubkey.twHex
        let index = message.messageIndex
        guard Messaging.isSignedBySender(message) else {
            return GroupDecryptResult(error: "not signed by the member it names as its sender")
        }

        lockStore(); defer { lock.unlock() }
        let this = OpenedMessage(signature: message.signature, session: message.sessionId, index: index)
        if let text = opened[this]
            ?? storeFile.plaintextCache["\(sessionIdHex):\(senderHex):\(index)"] {
            return GroupDecryptResult(text: text)
        }
        guard let session = storeFile.sessions[sessionIdHex] else {
            return GroupDecryptResult(
                error: "no session key held for session \(TinyWebHex.short(sessionIdHex)) — the share has not been received yet",
                lacksKey: true)
        }
        // The key says whose session it is; the message must be theirs.
        guard session.senderMember.lowercased() == senderHex else {
            return GroupDecryptResult(error: "sent under another member's session")
        }
        guard let messageKey = messageKeyLocked(session, index) else {
            guard index < session.opensFrom.index else {
                return GroupDecryptResult(error: "message index \(index) is too far ahead")
            }
            return GroupDecryptResult(
                error: "no key held for message \(index), only from \(session.opensFrom.index) on", lacksKey: true)
        }
        do {
            let aad = Ratchet.groupMessageAAD(
                groupId: message.header.groupId ?? (try? TinyWebHex.decode(session.groupId)) ?? Data(),
                sessionId: message.sessionId, index: index, senderMemberPubkey: message.header.senderPubkey
            )
            let plaintext = try SodiumKit.aeadOpen(
                ciphertext: message.payloadCiphertext, key: messageKey,
                nonce: message.payloadNonce, additionalData: aad
            )
            let text = try GroupMessage(decoding: plaintext).text
            opened[this] = text
            return GroupDecryptResult(text: text)
        } catch {
            return GroupDecryptResult(error: "decryption failed (bad ciphertext or wrong session key)")
        }
    }

    /// The key of one message, for the tests.
    func messageKey(session: String, index: UInt64) -> Data? {
        lockStore(); defer { lock.unlock() }
        return storeFile.sessions[session].flatMap { messageKeyLocked($0, index) }
    }

    private func messageKeyLocked(_ session: StoredGroupSession, _ index: UInt64) -> Data? {
        let from = session.opensFrom
        guard index >= from.index else { return session.keptKey(index) }
        if chains[session.sessionId]?.first != from.index {
            chains[session.sessionId] = (try? TinyWebHex.decode(from.chainKey))
                .flatMap { GroupKeyChain(chainKey: $0, first: from.index) }
        }
        return chains[session.sessionId]?.messageKey(at: index)
    }

    // MARK: Keys of older messages, and for this person's next phone

    /// Asks the box for the keys of these sessions from their first
    /// message on: those given to this phone, then those another phone of
    /// this person saved. Not again for a while: a box without them won't
    /// have them five seconds later.
    public func fetchKeys(of sessions: [String], using client: TinyWebClient) async {
        guard let identity = try? identity() else { return }
        let wanted = toAskFor(sessions)
        for start in stride(from: 0, to: wanted.count, by: 50) {
            let some = Array(wanted[start..<min(start + 50, wanted.count)])
            do {
                let shares = try await client.getContentRecent(
                    forHex: identity.device.publicKey.twHex, limit: 200, sessions: some)
                for item in shares {
                    guard let envelope = try? Envelope(decoding: TinyWebHex.decode(item.envelope)) else { continue }
                    _ = try? acceptShare(envelope: envelope)
                }
                let missing = lacking(some)
                guard !missing.isEmpty else { continue }
                for saved in try await client.getSavedGroupKeys(sessions: missing) {
                    guard let envelope = try? Envelope(decoding: TinyWebHex.decode(saved)) else { continue }
                    _ = try? acceptSaved(envelope: envelope, wanted: Set(missing))
                }
            } catch let refusal as TinyWebClientError where refusal.status != nil && !refusal.boxIsAway {
                // An older box: it keeps none.
                continue
            } catch {
                // Not reached: the next look asks again.
                forgetAsking(wanted)
                return
            }
        }
    }

    private func toAskFor(_ sessions: [String], now: Date = Date()) -> [String] {
        let missing = lacking(Array(Set(sessions)))
        lock.lock(); defer { lock.unlock() }
        let wanted = missing.filter { id in askedFor[id].map { now.timeIntervalSince($0) > 300 } ?? true }
        for id in wanted { askedFor[id] = now }
        return wanted.sorted()
    }

    private func forgetAsking(_ sessions: [String]) {
        lock.lock(); defer { lock.unlock() }
        for id in sessions { askedFor[id] = nil }
    }

    /// Those of these sessions this phone can't open from the start.
    private func lacking(_ sessions: [String]) -> [String] {
        lockStore(); defer { lock.unlock() }
        return sessions.filter { storeFile.sessions[$0].map { $0.opensFrom.index > 0 } ?? true }
    }

    /// Takes a key this person saved. Only their own signature counts, so
    /// the box can't hand over one of its making.
    func acceptSaved(envelope: Envelope, wanted: Set<String>) throws -> Bool {
        let identity = try identity()
        let me = identity.member.publicKey
        let saved = try SavedGroupKey(decoding: envelope.payloadCiphertext)
        guard envelope.header.contentType == TinyWebContentType.savedGroupKey,
              envelope.header.senderPubkey == me, envelope.header.recipientsPubkey == [me],
              envelope.header.groupId == saved.groupId, saved.groupId.count == 16,
              wanted.contains(saved.sessionId.twHex),
              saved.senderMemberPubkey.count == 32, saved.senderDevicePubkey.count == 32,
              let wrap = envelope.keywraps.first, envelope.keywraps.count == 1,
              Digests.sha256(wrap.wrappedKey) == saved.wrappedKeyHash,
              SodiumKit.verifyDetached(
                signature: envelope.signature,
                message: try Digests.envelopeDigest(
                    header: envelope.header, ciphertext: envelope.payloadCiphertext),
                publicKey: me)
        else { throw GroupSessionError.malformed("not a group key this person saved") }
        let key = try SodiumKit.unwrapKey(
            wrappedKey: wrap.wrappedKey, keyNonce: wrap.keyNonce,
            ephemeralPubkey: envelope.ephemeralPubkey, ourKeyPair: identity.member)
        let earlier = try EarlierGroupKeys.open(saved.earlier, under: key)
        var session = StoredGroupSession(
            sessionId: saved.sessionId.twHex, groupId: saved.groupId.twHex,
            senderMember: saved.senderMemberPubkey.twHex, senderDevice: saved.senderDevicePubkey.twHex,
            // Even one of this phone's own, whose place was lost with its
            // file, is never sent under again.
            direction: "received", chainKey: key.twHex, nextIndex: saved.startIndex,
            createdAt: envelope.header.timestamp)
        session.savedFrom = saved.startIndex
        return try take(key: key, from: saved.startIndex, earlier: earlier, of: session)
    }

    /// Saves this phone's group keys on the box, sealed to the person's
    /// own key, for their next phone. A few at a time, each once; costs
    /// nothing when there are none left to save.
    public func saveKeys(using client: TinyWebClient) async {
        // One that opens only later messages may have an earlier key
        // waiting: that one is worth saving.
        await fetchKeys(of: unsaved().filter { $0.opensFrom.index > 0 }.map(\.sessionId), using: client)
        for session in unsaved().prefix(20) {
            let from = session.opensFrom.index
            guard let envelope = try? savedKeyEnvelope(session) else {
                refuseToSave(session.sessionId)
                continue
            }
            do {
                try await client.submitContent(envelope)
                markSaved(session.sessionId, from: from)
            } catch let refusal as TinyWebClientError where refusal.status == 409 {
                markSaved(session.sessionId, from: from)
            } catch let refusal as TinyWebClientError where refusal.status == 400 {
                // An older box. It may know better after an update.
                stopSaving()
                return
            } catch let refusal as TinyWebClientError where refusal.status != nil && !refusal.boxIsAway {
                refuseToSave(session.sessionId)
            } catch {
                return
            }
        }
    }

    private func unsaved() -> [StoredGroupSession] {
        lockStore(); defer { lock.unlock() }
        guard isLoaded, boxKeepsKeys else { return [] }
        return storeFile.sessions.values
            .filter { !notSaved.contains($0.sessionId) && ($0.savedFrom ?? .max) > $0.opensFrom.index }
            .sorted { $0.createdAt > $1.createdAt }
    }

    private func markSaved(_ id: String, from index: UInt64) {
        lockStore(); defer { lock.unlock() }
        storeFile.sessions[id]?.savedFrom = index
        try? persistLocked()
    }

    private func stopSaving() {
        lock.lock(); defer { lock.unlock() }
        boxKeepsKeys = false
    }

    private func refuseToSave(_ id: String) {
        lock.lock(); defer { lock.unlock() }
        notSaved.insert(id)
    }

    func savedKeyEnvelope(
        _ session: StoredGroupSession, now: UInt64 = UInt64(Date().timeIntervalSince1970)
    ) throws -> Data {
        let identity = try identity()
        let from = session.opensFrom
        // What the box takes at most.
        guard from.index <= 30_000 else { throw GroupSessionError.malformed("too many earlier messages") }
        let key = try TinyWebHex.decode(from.chainKey)
        let wrap = try SodiumKit.wrapKey(key, recipientEd25519PublicKey: identity.member.publicKey)
        var saved = SavedGroupKey()
        saved.groupId = try TinyWebHex.decode(session.groupId)
        saved.sessionId = try TinyWebHex.decode(session.sessionId)
        saved.senderMemberPubkey = try TinyWebHex.decode(session.senderMember)
        saved.senderDevicePubkey = try TinyWebHex.decode(session.senderDevice)
        saved.startIndex = from.index
        saved.earlier = try EarlierGroupKeys.seal(
            (0..<from.index).map { session.keptKey($0) ?? Data(repeating: 0, count: 32) }, under: key)
        saved.wrappedKeyHash = Digests.sha256(wrap.wrappedKey)
        let payload = saved.encoded()
        let header = EnvelopeHeader(
            version: 1, contentType: TinyWebContentType.savedGroupKey, schemaVersion: 1, timestamp: now,
            senderPubkey: identity.member.publicKey, recipientsPubkey: [identity.member.publicKey],
            groupId: saved.groupId)
        return Envelope(
            header: header, payloadNonce: Data(repeating: 0, count: 24),
            ephemeralPubkey: wrap.ephemeralPubkey, payloadCiphertext: payload,
            keywraps: [KeyWrap(
                recipientPubkey: identity.member.publicKey, keyNonce: wrap.keyNonce, wrappedKey: wrap.wrappedKey)],
            signature: try SodiumKit.signDetached(
                message: Digests.envelopeDigest(header: header, ciphertext: payload),
                secretKey: identity.member.secretKey)
        ).encoded()
    }

    // MARK: Network flows (page encryptGroupMessage + Messages.tsx send)

    /// Ensures an own session exists, starting (and submitting
    /// shares for) a fresh one via the node's B4 distribution
    /// when needed (`ensureGroupSession` / `startGroupSession`).
    @discardableResult
    public func ensureSession(using client: TinyWebClient, groupIdHex: String) async throws -> (sessionId: String, warnings: [String]) {
        if let existing = currentOwnSessionId(groupIdHex: groupIdHex) {
            return (existing, [])
        }
        let identity = try identity()
        let recipients = try await client.getGroupShareRecipients(
            groupId: groupIdHex, senderDeviceHex: identity.device.publicKey.twHex
        )
        let devices = try meet(
            recipients.devices, inGroup: groupIdHex, me: identity.member.publicKey.twHex)
        let started = try startSession(
            groupIdHex: groupIdHex,
            devices: devices,
            metadataParents: recipients.metadata_parents,
            boxReaderPubkeys: recipients.box_reader_pubkeys
        )
        var warnings = started.warnings
        for envelopeBytes in started.envelopes {
            do {
                try await client.submitContent(envelopeBytes)
            } catch {
                warnings.append("share submit failed: \(error.localizedDescription)")
            }
        }
        // As on the page: if every attempted share failed, fail loudly.
        let attempted = devices.count + recipients.box_reader_pubkeys.count
        if attempted > 0 && warnings.count == attempted {
            throw GroupSessionError.malformed("Could not hand out the group key to any device: \(warnings.joined(separator: "; "))")
        }
        return (started.sessionId, warnings)
    }

    /// The phones of the box's list that get the key (`KnownReaders`).
    private func meet(
        _ listed: [ShareRecipientDevice], inGroup groupId: String, me: String
    ) throws -> [ShareRecipientDevice] {
        lockStore(); defer { lock.unlock() }
        var readers = storeFile.readers ?? KnownReaders()
        let met = readers.meet(
            listed, inGroup: groupId, me: me, now: UInt64(Date().timeIntervalSince1970))
        storeFile.readers = readers
        try persistLocked()
        readerNews.add(met.news)
        return met.devices
    }

    /// Who new got a chat's key since this was last asked.
    public func takeReaderNews() -> KnownReaders.News {
        lock.lock(); defer { lock.unlock() }
        defer { readerNews = KnownReaders.News() }
        return readerNews
    }

    /// The call signals this phone may act on (`Calls.isGenuine`).
    func genuine(_ signals: [NodeCallSignal]) -> [NodeCallSignal] {
        guard let me = try? identity(), !signals.isEmpty else { return [] }
        lockStore()
        var readers = storeFile.readers ?? KnownReaders()
        if !readers.boxVouches, signals.contains(where: { $0.record != nil }) {
            readers.boxVouches = true
            storeFile.readers = readers
            try? persistLocked()
        }
        lock.unlock()
        let now = UInt64(Date().timeIntervalSince1970)
        return signals.filter {
            Calls.isGenuine($0, to: me, boxVouches: readers.boxVouches, now: now)
        }
    }

    /// Full group send, in one go.
    @discardableResult
    public func sendGroupText(
        using client: TinyWebClient,
        group: NodeGroup,
        text: String,
        now: UInt64 = UInt64(Date().timeIntervalSince1970),
        replyTo: String? = nil
    ) async throws -> EncryptedGroupSend {
        let sealed = try await sealGroupText(using: client, group: group, text: text, now: now, replyTo: replyTo)
        return try await submitGroupText(using: client, group: group, sealed: sealed)
    }

    /// First half of a group send: ensure the session and encrypt.
    /// What comes back can be submitted more than once: the box
    /// keeps the same bytes only the first time.
    public func sealGroupText(
        using client: TinyWebClient,
        group: NodeGroup,
        text: String,
        now: UInt64 = UInt64(Date().timeIntervalSince1970),
        replyTo: String? = nil
    ) async throws -> (send: EncryptedGroupSend, metadataEnvelopes: [Data]) {
        let ensured = try await ensureSession(using: client, groupIdHex: group.group_id)
        var encrypted = try encryptGroupMessage(
            groupIdHex: group.group_id, membersHex: group.members, text: text, now: now, replyTo: replyTo
        )
        encrypted.send.shareWarnings = ensured.warnings
        return encrypted
    }

    /// Second half: submit metadata records, then the message. A
    /// node 403 "retired" answer marks the session stale and throws
    /// `GroupSessionError.sessionRetired`: sealing the text again
    /// starts a fresh session.
    public func submitGroupText(
        using client: TinyWebClient,
        group: NodeGroup,
        sealed: (send: EncryptedGroupSend, metadataEnvelopes: [Data])
    ) async throws -> EncryptedGroupSend {
        var send = sealed.send
        for envelopeBytes in sealed.metadataEnvelopes {
            do {
                try await client.submitContent(envelopeBytes)
            } catch {
                send.metadataWarnings.append("metadata record failed: \(error.localizedDescription)")
            }
        }
        do {
            try await client.submitMessage(send.message.encoded())
        } catch let error as TinyWebClientError {
            if error.status == 403 && error.message.lowercased().contains("retired") {
                markGroupSessionStale(groupIdHex: group.group_id)
                throw GroupSessionError.sessionRetired(groupIdHex: group.group_id, nodeMessage: error.message)
            }
            throw error
        }
        return send
    }
}

import XCTest
@testable import TinyWeb

/// SWP2 unit tests for the client-independent logic: group session
/// simulation, share verification, enrollment cert + flow, event
/// envelope signing, 1:1 round trip, TWREQUEST signing, retired
/// session handling. Helpers twHex/twData/twFill live in KATTests.
final class SWP2Tests: XCTestCase {

    override func setUp() {
        super.setUp()
        SodiumKit.initialize()
    }

    // MARK: Fixtures

    private func identity(memberSeed: UInt8, deviceSeed: UInt8) throws -> TinyWebIdentity {
        TinyWebIdentity(
            member: try SodiumKit.signKeyPair(seed: twFill(memberSeed, 32)),
            device: try SodiumKit.signKeyPair(seed: twFill(deviceSeed, 32))
        )
    }

    private func tempStateURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("tw-swp2-\(UUID().uuidString).json")
    }

    private func groupHex() -> String { twHex(twFill(0x22, 16)) }

    private func members(of identities: [TinyWebIdentity]) -> [String] {
        identities.map { $0.member.publicKey.twHex }
    }

    /// A TinyWebClient wired to a stub transport (no network).
    private func stubClient(
        identity: TinyWebIdentity? = nil,
        handler: @escaping (URLRequest) -> (status: Int, body: Data)
    ) -> TinyWebClient {
        TinyWebClient(
            configuration: TinyWebClientConfiguration(
                baseURL: URL(string: "https://node.test/api")!,
                apiKey: "unit-test-key"
            ),
            identity: identity,
            transport: { request in
                let reply = stubTurn.withLock { handler(request) }
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: reply.status,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"]
                )!
                return (reply.body, response)
            },
            now: { Date(timeIntervalSince1970: 1_700_000_000) }
        )
    }

    // MARK: Two-party group session simulation

    func testTwoPartyGroupSessionSimulation() throws {
        let alice = try identity(memberSeed: 0xA1, deviceSeed: 0xA2)
        let bob = try identity(memberSeed: 0xB1, deviceSeed: 0xB2)
        let groupIdHex = groupHex()
        let memberHexes = members(of: [alice, bob])

        let managerA = GroupSessionManager(identityProvider: { alice }, stateFileURL: tempStateURL())
        let managerB = GroupSessionManager(identityProvider: { bob }, stateFileURL: tempStateURL())

        // A starts a session and shares the root to B's device.
        let started = try managerA.startSession(
            groupIdHex: groupIdHex,
            devices: [ShareRecipientDevice(
                member_pubkey: bob.member.publicKey.twHex,
                device_pubkey: bob.device.publicKey.twHex
            )],
            now: 1_700_000_000
        )
        XCTAssertEqual(started.envelopes.count, 1)
        XCTAssertTrue(started.warnings.isEmpty)

        // B accepts the share (signature + wrap verified inside).
        let shareEnvelope = try Envelope(decoding: started.envelopes[0])
        XCTAssertTrue(try managerB.acceptShare(envelope: shareEnvelope))
        // A second accept of the same session is a no-op.
        XCTAssertFalse(try managerB.acceptShare(envelope: shareEnvelope))

        // A sends; B decrypts the exact plaintext.
        let sent1 = try managerA.encryptGroupMessage(
            groupIdHex: groupIdHex, membersHex: memberHexes, text: "hello B, exact plaintext", now: 1_700_000_001
        )
        let wire1 = try Message(decoding: sent1.send.message.encoded())
        let opened1 = managerB.decryptGroupMessage(wire1)
        XCTAssertEqual(opened1.text, "hello B, exact plaintext")
        XCTAssertNil(opened1.error)

        // A can re-read its own message from the cached sent key.
        XCTAssertEqual(managerA.decryptGroupMessage(wire1).text, "hello B, exact plaintext")

        // B starts its own session, shares back; B replies; A reads.
        let startedB = try managerB.startSession(
            groupIdHex: groupIdHex,
            devices: [ShareRecipientDevice(
                member_pubkey: alice.member.publicKey.twHex,
                device_pubkey: alice.device.publicKey.twHex
            )],
            now: 1_700_000_002
        )
        XCTAssertTrue(try managerA.acceptShare(envelope: Envelope(decoding: startedB.envelopes[0])))
        let sent2 = try managerB.encryptGroupMessage(
            groupIdHex: groupIdHex, membersHex: memberHexes, text: "reply from B", now: 1_700_000_003
        )
        let opened2 = managerA.decryptGroupMessage(try Message(decoding: sent2.send.message.encoded()))
        XCTAssertEqual(opened2.text, "reply from B")
        XCTAssertNil(opened2.error)
    }

    func testGroupOutOfOrderWithinSkippedWindow() throws {
        let alice = try identity(memberSeed: 0xA1, deviceSeed: 0xA2)
        let bob = try identity(memberSeed: 0xB1, deviceSeed: 0xB2)
        let groupIdHex = groupHex()
        let memberHexes = members(of: [alice, bob])

        let managerA = GroupSessionManager(identityProvider: { alice }, stateFileURL: tempStateURL())
        let managerB = GroupSessionManager(identityProvider: { bob }, stateFileURL: tempStateURL())
        let started = try managerA.startSession(
            groupIdHex: groupIdHex,
            devices: [ShareRecipientDevice(
                member_pubkey: bob.member.publicKey.twHex,
                device_pubkey: bob.device.publicKey.twHex
            )],
            now: 1_700_000_000
        )
        XCTAssertTrue(try managerB.acceptShare(envelope: Envelope(decoding: started.envelopes[0])))

        var wire: [Message] = []
        for text in ["zero", "one", "two"] {
            let sent = try managerA.encryptGroupMessage(
                groupIdHex: groupIdHex, membersHex: memberHexes, text: text, now: 1_700_000_010
            )
            wire.append(try Message(decoding: sent.send.message.encoded()))
        }

        // Out-of-order delivery within the skipped window (1000).
        XCTAssertEqual(managerB.decryptGroupMessage(wire[2]).text, "two")
        XCTAssertEqual(managerB.decryptGroupMessage(wire[0]).text, "zero")
        XCTAssertEqual(managerB.decryptGroupMessage(wire[1]).text, "one")

        // Re-delivery is served from the plaintext display cache,
        // exactly as on the page (the cache is consulted before the
        // ratchet, so a consumed index re-displays, never re-opens).
        let managerB2 = GroupSessionManager(identityProvider: { bob }, stateFileURL: tempStateURL())
        XCTAssertTrue(try managerB2.acceptShare(envelope: Envelope(decoding: started.envelopes[0])))
        XCTAssertEqual(managerB2.decryptGroupMessage(wire[2]).text, "two")
        XCTAssertEqual(managerB2.decryptGroupMessage(wire[0]).text, "zero")
        XCTAssertEqual(managerB2.decryptGroupMessage(wire[0]).text, "zero")

        // Too far ahead of the next expected index is rejected.
        var future = wire[2]
        future.messageIndex = 5000
        let tooFar = managerB2.decryptGroupMessage(future)
        XCTAssertNil(tooFar.text)
        XCTAssertTrue(tooFar.error?.contains("too far ahead") == true, tooFar.error ?? "")
    }

    // MARK: Share signature verification

    func testTamperedShareRejected() throws {
        let alice = try identity(memberSeed: 0xA1, deviceSeed: 0xA2)
        let bob = try identity(memberSeed: 0xB1, deviceSeed: 0xB2)
        let groupIdHex = groupHex()
        let managerA = GroupSessionManager(identityProvider: { alice }, stateFileURL: tempStateURL())
        let managerB = GroupSessionManager(identityProvider: { bob }, stateFileURL: tempStateURL())
        let started = try managerA.startSession(
            groupIdHex: groupIdHex,
            devices: [ShareRecipientDevice(
                member_pubkey: bob.member.publicKey.twHex,
                device_pubkey: bob.device.publicKey.twHex
            )],
            now: 1_700_000_000
        )
        let envelope = try Envelope(decoding: started.envelopes[0])
        let share = try GroupKeyShare(decoding: envelope.payloadCiphertext)
        XCTAssertNil(GroupSessionManager.verifyShare(envelope: envelope, share: share))

        // Tampered envelope signature.
        var badEnvelope = envelope
        badEnvelope.signature = Data([badEnvelope.signature[0] ^ 0xFF]) + badEnvelope.signature.dropFirst()
        XCTAssertEqual(
            GroupSessionManager.verifyShare(envelope: badEnvelope, share: share),
            "envelope signature does not verify"
        )
        XCTAssertThrowsError(try managerB.acceptShare(envelope: badEnvelope)) { error in
            XCTAssertEqual(error as? GroupSessionError, .shareRejected("envelope signature does not verify"))
        }

        // Tampered wrapped key no longer matches wrapped_key_hash.
        var badWrap = envelope
        badWrap.keywraps[0].wrappedKey = Data([badWrap.keywraps[0].wrappedKey[0] ^ 0xFF])
            + badWrap.keywraps[0].wrappedKey.dropFirst()
        XCTAssertEqual(
            GroupSessionManager.verifyShare(envelope: badWrap, share: share),
            "key wrap does not match the share wrapped_key_hash"
        )

        // Tampered share signature.
        var badShare = share
        badShare.signature = Data([badShare.signature[0] ^ 0xFF]) + badShare.signature.dropFirst()
        XCTAssertEqual(
            GroupSessionManager.verifyShare(envelope: envelope, share: badShare),
            "share signature does not verify"
        )
    }

    // MARK: Membership-change retirement

    func testMembershipChangeRetiresOwnSession() throws {
        let alice = try identity(memberSeed: 0xA1, deviceSeed: 0xA2)
        let bob = try identity(memberSeed: 0xB1, deviceSeed: 0xB2)
        let groupIdHex = groupHex()
        let managerA = GroupSessionManager(identityProvider: { alice }, stateFileURL: tempStateURL())
        _ = try managerA.startSession(groupIdHex: groupIdHex, devices: [], now: 1_700_000_000)
        XCTAssertNotNil(managerA.currentOwnSessionId(groupIdHex: groupIdHex))

        let before = NodeGroup(
            group_id: groupIdHex, name: "g", creator: alice.member.publicKey.twHex,
            created_at: 1, members: members(of: [alice, bob])
        )
        XCTAssertFalse(managerA.noteGroupMembers(before)) // first sighting
        let after = NodeGroup(
            group_id: groupIdHex, name: "g", creator: alice.member.publicKey.twHex,
            created_at: 1, members: members(of: [alice])
        )
        XCTAssertTrue(managerA.noteGroupMembers(after)) // changed
        XCTAssertNil(managerA.currentOwnSessionId(groupIdHex: groupIdHex))
    }

    func testRetiredSessionSendSurfacesRotateError() async throws {
        let alice = try identity(memberSeed: 0xA1, deviceSeed: 0xA2)
        let bob = try identity(memberSeed: 0xB1, deviceSeed: 0xB2)
        let groupIdHex = groupHex()
        let managerA = GroupSessionManager(identityProvider: { alice }, stateFileURL: tempStateURL())
        _ = try managerA.startSession(groupIdHex: groupIdHex, devices: [], now: 1_700_000_000)

        let client = stubClient(identity: alice) { request in
            if request.url?.path.hasSuffix("/messages/submit") == true {
                return (403, Data(#"{"error":"Session retired by a membership change; rotate the session"}"#.utf8))
            }
            return (200, Data(#"{}"#.utf8))
        }
        let group = NodeGroup(
            group_id: groupIdHex, name: "g", creator: alice.member.publicKey.twHex,
            created_at: 1, members: members(of: [alice, bob])
        )
        do {
            _ = try await managerA.sendGroupText(using: client, group: group, text: "after change")
            XCTFail("expected sessionRetired")
        } catch let error as GroupSessionError {
            XCTAssertEqual(error, .sessionRetired(
                groupIdHex: groupIdHex,
                nodeMessage: "Session retired by a membership change; rotate the session"
            ))
        }
        XCTAssertNil(managerA.currentOwnSessionId(groupIdHex: groupIdHex))
    }

    // MARK: Enrollment

    func testEnrollmentCertConstruction() throws {
        let store = InMemoryEnrollmentStore()
        let client = stubClient { _ in (200, Data(#"{}"#.utf8)) }
        let manager = EnrollmentManager(store: store, client: client, now: { 1_700_000_000 })
        let meta = try manager.createIdentity(displayName: "Swift Test", deviceLabel: "Test iPhone")
        XCTAssertEqual(meta.phase, .keys)

        let identity = try manager.identity()
        XCTAssertEqual(meta.memberPubkey, identity.member.publicKey.twHex)
        XCTAssertEqual(meta.devicePubkey, identity.device.publicKey.twHex)

        let cert = try manager.buildDeviceCertificate(issuedAt: 1_700_000_000)
        XCTAssertEqual(cert.label, "Test iPhone")
        XCTAssertEqual(cert.expiresAt, 0)
        XCTAssertEqual(cert.memberPubkey, identity.member.publicKey)
        XCTAssertEqual(cert.devicePubkey, identity.device.publicKey)

        // TWDEVCERT digest signed by the MEMBER key (not the device).
        let digest = try Digests.deviceCertificateDigest(cert: cert)
        XCTAssertTrue(SodiumKit.verifyDetached(
            signature: cert.signature, message: digest, publicKey: identity.member.publicKey
        ))
        XCTAssertFalse(SodiumKit.verifyDetached(
            signature: cert.signature, message: digest, publicKey: identity.device.publicKey
        ))
        XCTAssertEqual(try DeviceCertificate(decoding: cert.encoded()), cert)

        // Reset clears keys + meta only.
        try manager.reset()
        XCTAssertNil(try manager.meta())
        XCTAssertThrowsError(try manager.identity()) { error in
            XCTAssertEqual(error as? EnrollmentError, .keysNotLoaded)
        }
    }

    func testEnrollmentBeginAndApprovalFlow() async throws {
        let store = InMemoryEnrollmentStore()
        var statusCalls = 0
        let client = stubClient { request in
            let path = request.url?.path ?? ""
            if path.hasSuffix("/enroll/begin") {
                return (200, Data(#"{"status":"pending","code":"c0ffee1234","expires_at":1700000600,"member_pubkey":"aa","device_pubkey":"bb"}"#.utf8))
            }
            if path.hasSuffix("/enroll/status") {
                statusCalls += 1
                if statusCalls == 1 {
                    return (200, Data(#"{"status":"pending","expires_at":1700000600}"#.utf8))
                }
                return (200, Data(#"{"status":"approved","member_pubkey":"aa","device_pubkey":"bb","expires_at":1700000600}"#.utf8))
            }
            return (404, Data(#"{"error":"unexpected"}"#.utf8))
        }
        let manager = EnrollmentManager(store: store, client: client, now: { 1_700_000_000 })
        _ = try manager.createIdentity(displayName: "Flow Test", deviceLabel: "Phone")

        let begun = try await manager.begin()
        XCTAssertEqual(begun.code, "c0ffee1234")
        XCTAssertEqual(try manager.meta()?.phase, .pending)
        XCTAssertEqual(try manager.pendingCode(), "c0ffee1234")

        let first = try await manager.check()
        XCTAssertEqual(first, .pending(expiresAt: 1_700_000_600))
        let second = try await manager.check()
        XCTAssertEqual(second, .approved(parentsReadChats: false), "an older box does not say")
        XCTAssertEqual(try manager.meta()?.phase, .enrolled)
        XCTAssertNil(try manager.meta()?.code)
    }

    // MARK: Events

    func testEventEnvelopeDigestUsesActorDeviceKey() throws {
        let alice = try identity(memberSeed: 0xA1, deviceSeed: 0xA2)
        let fields = Messaging.EventFields(
            title: "Dentist", notes: "bring card", location: "Clinic",
            startUnix: 1_795_388_400, endUnix: 1_795_393_800,
            timezone: "America/Denver", allDay: false, rrule: ""
        )
        let bytes = try Messaging.buildEventEnvelope(
            fields: fields, identity: alice, now: 1_700_000_000, eventId: twFill(0x11, 16)
        )
        let envelope = try Envelope(decoding: bytes)
        XCTAssertEqual(envelope.header.contentType, TinyWebContentType.calendarEvent)
        XCTAssertEqual(envelope.header.senderPubkey, alice.device.publicKey)
        XCTAssertEqual(envelope.payloadNonce, Data(repeating: 0, count: 24))
        XCTAssertEqual(envelope.ephemeralPubkey, alice.device.publicKey)

        let record = try Messaging.calendarEvent(inEnvelopeBytes: bytes)
        XCTAssertEqual(record.title, "Dentist")
        XCTAssertEqual(record.actorMemberPubkey, alice.member.publicKey)
        XCTAssertEqual(record.actorDevicePubkey, alice.device.publicKey)
        XCTAssertEqual(record.createdBy, alice.member.publicKey)

        // TWEVENT digest verifies under the DEVICE key only.
        let digest = try Digests.calendarEventDigest(event: record)
        XCTAssertTrue(SodiumKit.verifyDetached(
            signature: record.signature, message: digest, publicKey: alice.device.publicKey
        ))
        XCTAssertFalse(SodiumKit.verifyDetached(
            signature: record.signature, message: digest, publicKey: alice.member.publicKey
        ))

        // Envelope signature likewise (device key over TWENVELOPE).
        let envelopeDigest = try Digests.envelopeDigest(
            header: envelope.header, ciphertext: envelope.payloadCiphertext
        )
        XCTAssertTrue(SodiumKit.verifyDetached(
            signature: envelope.signature, message: envelopeDigest, publicKey: alice.device.publicKey
        ))

        // Update path: same id, updatedAt strictly after the held one.
        let updateBytes = try Messaging.buildEventEnvelope(
            fields: fields, existing: record, identity: alice, now: 1_700_000_000
        )
        let updated = try Messaging.calendarEvent(inEnvelopeBytes: updateBytes)
        XCTAssertEqual(updated.eventId, record.eventId)
        XCTAssertEqual(updated.createdBy, record.createdBy)
        XCTAssertEqual(updated.createdAt, record.createdAt)
        XCTAssertEqual(updated.updatedAt, record.updatedAt + 1)
        XCTAssertFalse(updated.deleted)

        // Tombstone path: same id/creator/createdAt, updatedAt
        // strictly later, and the deleted flag set — the box
        // rejects a DELETE whose payload is not a tombstone.
        let deleteBytes = try Messaging.buildEventEnvelope(
            fields: fields, existing: record, deleted: true,
            identity: alice, now: 1_700_000_000
        )
        let tombstone = try Messaging.calendarEvent(inEnvelopeBytes: deleteBytes)
        XCTAssertEqual(tombstone.eventId, record.eventId)
        XCTAssertEqual(tombstone.createdBy, record.createdBy)
        XCTAssertEqual(tombstone.createdAt, record.createdAt)
        XCTAssertEqual(tombstone.updatedAt, record.updatedAt + 1)
        XCTAssertTrue(tombstone.deleted)
    }

    // MARK: 1:1 messaging

    func testDirectMessageRoundTrip() throws {
        let alice = try identity(memberSeed: 0xA1, deviceSeed: 0xA2)
        let bob = try identity(memberSeed: 0xB1, deviceSeed: 0xB2)
        let carol = try identity(memberSeed: 0xC1, deviceSeed: 0xC2)

        let message = try Messaging.makeDirectMessage(
            recipientPubkey: bob.member.publicKey,
            text: "exact 1:1 plaintext",
            identity: alice,
            timestamp: 1_700_000_000
        )
        // Sender appended so they can read their own message.
        XCTAssertEqual(message.header.recipientsPubkey, [bob.member.publicKey, alice.member.publicKey])
        let wire = try Message(decoding: message.encoded())
        XCTAssertEqual(Messaging.decryptText(of: wire, ourKeyPair: bob.member), "exact 1:1 plaintext")
        XCTAssertEqual(Messaging.decryptText(of: wire, ourKeyPair: alice.member), "exact 1:1 plaintext")
        XCTAssertNil(Messaging.decryptText(of: wire, ourKeyPair: carol.member))

        // Message signature is the member key over TWMESSAGE.
        let digest = try Digests.messageDigest(header: wire.header, ciphertext: wire.payloadCiphertext)
        XCTAssertTrue(SodiumKit.verifyDetached(
            signature: wire.signature, message: digest, publicKey: alice.member.publicKey
        ))
    }

    // MARK: Client signing, config, error mapping

    func testClientSigningAndErrorMapping() async throws {
        let alice = try identity(memberSeed: 0xA1, deviceSeed: 0xA2)
        var captured: URLRequest?
        let client = stubClient(identity: alice) { request in
            captured = request
            let path = request.url?.path ?? ""
            if path.hasSuffix("/users") {
                return (200, Data(#"{"users":[{"pubkey":"ab","username":"testparent"}]}"#.utf8))
            }
            if path.hasSuffix("/messages/recent") {
                return (200, Data()) // empty MessageList protobuf
            }
            return (403, Data(#"{"error":"Session retired by a membership change; rotate the session"}"#.utf8))
        }

        let users = try await client.getUsers()
        XCTAssertEqual(users.first?.username, "testparent")
        let request = try XCTUnwrap(captured)
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Api-Key"), "unit-test-key")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-User-Pubkey"), alice.member.publicKey.twHex)
        let timestamp = try XCTUnwrap(request.value(forHTTPHeaderField: "X-Timestamp"))
        XCTAssertEqual(timestamp, "1700000000")
        let signature = try TinyWebHex.decode(XCTUnwrap(request.value(forHTTPHeaderField: "X-Signature")))
        let nonceHex = try XCTUnwrap(request.value(forHTTPHeaderField: "X-Nonce"))
        XCTAssertEqual(nonceHex.count, 32)
        XCTAssertEqual(nonceHex, nonceHex.lowercased())
        let nonce = try TinyWebHex.decode(nonceHex)
        XCTAssertEqual(nonce.count, 16)
        let digest = Digests.requestDigest(
            method: "GET", path: "/users", query: "", timestamp: timestamp,
            memberPubkey: alice.member.publicKey, nonce: nonce
        )
        XCTAssertTrue(SodiumKit.verifyDetached(
            signature: signature, message: digest, publicKey: alice.member.publicKey
        ))
        // The nonce is covered by the signature: the legacy
        // (nonce-less) digest must NOT verify.
        let legacyDigest = Digests.requestDigest(
            method: "GET", path: "/users", query: "", timestamp: timestamp,
            memberPubkey: alice.member.publicKey
        )
        XCTAssertFalse(SodiumKit.verifyDetached(
            signature: signature, message: legacyDigest, publicKey: alice.member.publicKey
        ))

        // The signed query is the exact query string sent.
        _ = try await client.getRecentMessages(userPubkeyHex: alice.member.publicKey.twHex, limit: 50)
        let recentRequest = try XCTUnwrap(captured)
        XCTAssertEqual(recentRequest.url?.query, "user=\(alice.member.publicKey.twHex)&limit=50")
        let recentSignature = try TinyWebHex.decode(
            XCTUnwrap(recentRequest.value(forHTTPHeaderField: "X-Signature"))
        )
        let recentNonce = try TinyWebHex.decode(
            XCTUnwrap(recentRequest.value(forHTTPHeaderField: "X-Nonce"))
        )
        XCTAssertEqual(recentNonce.count, 16)
        let recentDigest = Digests.requestDigest(
            method: "GET", path: "/messages/recent",
            query: "user=\(alice.member.publicKey.twHex)&limit=50",
            timestamp: timestamp, memberPubkey: alice.member.publicKey,
            nonce: recentNonce
        )
        XCTAssertTrue(SodiumKit.verifyDetached(
            signature: recentSignature, message: recentDigest, publicKey: alice.member.publicKey
        ))

        // Node error field + status surface, never swallowed.
        do {
            _ = try await client.submitMessage(Data([0x00]))
            XCTFail("expected node error")
        } catch let error as TinyWebClientError {
            XCTAssertEqual(error, .node(
                status: 403,
                message: "Session retired by a membership change; rotate the session"
            ))
        }
    }

    /// Every signed request carries a fresh 16-byte nonce, so two
    /// signatures of the SAME request (same method/path/query/body
    /// and, via the stubbed clock, the same timestamp) differ, and
    /// each verifies only against the digest covering its own
    /// nonce. A retry is a new signed request, so it re-signs.
    func testSignedRequestsGetFreshNonceAndDifferingSignatures() async throws {
        let alice = try identity(memberSeed: 0xA1, deviceSeed: 0xA2)
        var captured: [URLRequest] = []
        let client = stubClient(identity: alice) { request in
            captured.append(request)
            return (200, Data(#"{"users":[]}"#.utf8))
        }

        // The same call twice — the second is exactly what a retry
        // issues — must not reuse the first request's nonce.
        _ = try await client.getUsers()
        _ = try await client.getUsers()
        XCTAssertEqual(captured.count, 2)
        guard captured.count == 2 else { return }
        let first = captured[0]
        let second = captured[1]
        let firstNonceHex = try XCTUnwrap(first.value(forHTTPHeaderField: "X-Nonce"))
        let secondNonceHex = try XCTUnwrap(second.value(forHTTPHeaderField: "X-Nonce"))
        XCTAssertNotEqual(firstNonceHex, secondNonceHex)
        XCTAssertNotEqual(
            first.value(forHTTPHeaderField: "X-Signature"),
            second.value(forHTTPHeaderField: "X-Signature"))

        for request in captured {
            let nonceHex = try XCTUnwrap(request.value(forHTTPHeaderField: "X-Nonce"))
            XCTAssertEqual(nonceHex.count, 32)
            XCTAssertEqual(nonceHex, nonceHex.lowercased())
            let nonce = try TinyWebHex.decode(nonceHex)
            XCTAssertEqual(nonce.count, 16)
            let timestamp = try XCTUnwrap(request.value(forHTTPHeaderField: "X-Timestamp"))
            let signature = try TinyWebHex.decode(
                XCTUnwrap(request.value(forHTTPHeaderField: "X-Signature")))
            let digest = Digests.requestDigest(
                method: "GET", path: "/users", query: "", timestamp: timestamp,
                memberPubkey: alice.member.publicKey, nonce: nonce)
            XCTAssertTrue(SodiumKit.verifyDetached(
                signature: signature, message: digest, publicKey: alice.member.publicKey))
        }

        // signedHeaders itself: identical inputs, fresh nonce and
        // signature on every call.
        let headersA = try client.signedHeaders(method: "GET", nodePath: "/users", query: "")
        let headersB = try client.signedHeaders(method: "GET", nodePath: "/users", query: "")
        XCTAssertEqual(headersA["X-Timestamp"], headersB["X-Timestamp"])
        XCTAssertNotEqual(headersA["X-Nonce"], headersB["X-Nonce"])
        XCTAssertNotEqual(headersA["X-Signature"], headersB["X-Signature"])
    }

    func testClientConfigurationFromInfoPlist() throws {
        let config = try TinyWebClientConfiguration.fromInfoPlist(infoDictionary: [
            "TWNodeBase": "https://example.test/api",
            "TWApiKey": "unit-test-key",
        ])
        XCTAssertEqual(config.baseURL?.absoluteString, "https://example.test/api")
        XCTAssertEqual(config.apiKey, "unit-test-key")

        // CB-7 (shim-no-dev-url-default): a blank build base
        // refuses with missingBaseURL instead of defaulting to
        // any host — absent, empty, whitespace, and a blank
        // override over a valid plist alike.
        let blanks: [[String: Any]] = [
            [:],
            ["TWNodeBase": ""],
            ["TWNodeBase": "   "],
        ]
        for info in blanks {
            XCTAssertThrowsError(
                try TinyWebClientConfiguration.fromInfoPlist(infoDictionary: info)
            ) { error in
                XCTAssertEqual(error as? TinyWebClientError, .missingBaseURL)
            }
        }
        XCTAssertThrowsError(
            try TinyWebClientConfiguration.fromInfoPlist(
                baseURLOverride: " ",
                infoDictionary: ["TWNodeBase": "https://example.test/api"])
        ) { error in
            XCTAssertEqual(error as? TinyWebClientError, .missingBaseURL)
        }

        let overridden = try TinyWebClientConfiguration.fromInfoPlist(
            baseURLOverride: "http://localhost:8000",
            apiKeyOverride: "override-key",
            infoDictionary: ["TWNodeBase": "https://example.test/api", "TWApiKey": "plist-key"]
        )
        XCTAssertEqual(overridden.baseURL?.absoluteString, "http://localhost:8000")
        XCTAssertEqual(overridden.apiKey, "override-key")
    }

    func testEventsJSONParsing() async throws {
        let alice = try identity(memberSeed: 0xA1, deviceSeed: 0xA2)
        let client = stubClient(identity: alice) { _ in
            (200, Data(#"{"events":[{"event_id":"11111111111111111111111111111111","title":"T","notes":"","location":"","start_unix":100,"end_unix":200,"timezone":"America/Denver","all_day":false,"rrule":"","recurring":false,"created_by":"2222222222222222222222222222222222222222222222222222222222222222","created_at":1,"updated_at":2,"deleted":false}],"count":1}"#.utf8))
        }
        let events = try await client.getEvents(from: 0, to: 1000)
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events[0].title, "T")
        XCTAssertEqual(try events[0].existingRecord.eventId, twFill(0x11, 16))
        XCTAssertEqual(events[0].eventFields.timezone, "America/Denver")
    }

    // MARK: Keychain store

    func testKeychainStoreRoundTrip() throws {
        do {
            let store = KeychainEnrollmentStore()
            try store.resetEnrollment()
            defer { try? store.resetEnrollment() }
            let seed = twFill(0x5A, 32)
            try store.saveMemberSeed(seed)
            XCTAssertEqual(try store.loadMemberSeed(), seed)
            let meta = EnrollmentMeta(
                displayName: "KC", deviceLabel: "Phone",
                memberPubkey: "ab", devicePubkey: "cd", phase: .pending,
                code: "c0ffee", expiresAt: 42
            )
            try store.saveMeta(meta)
            XCTAssertEqual(try store.loadMeta(), meta)
            try store.resetEnrollment()
            XCTAssertNil(try store.loadMemberSeed())
            XCTAssertNil(try store.loadMeta())
        } catch KeychainStoreError.osStatus(let status) where status == -34018 {
            throw XCTSkip("Keychain unavailable in this test environment (\(status))")
        }
    }
}

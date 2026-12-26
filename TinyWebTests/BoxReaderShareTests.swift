import XCTest
@testable import TinyWeb

/// Box reader share tests, mirroring Android `BoxReaderShareTest`
/// (+ the `ensureSession` wiring, mirroring `BoxShareWiringTest`):
/// a group session share is built for each box reader pubkey from
/// the share-recipients reply, addressed member=device=reader
/// pubkey through the same share-envelope path as device shares.
/// Helpers twHex/twData/twFill live in KATTests.
final class BoxReaderShareTests: XCTestCase {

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
            .appendingPathComponent("tw-boxshare-\(UUID().uuidString).json")
    }

    private func groupHex() -> String { twHex(twFill(0x22, 16)) }

    private func manager(for identity: TinyWebIdentity) -> GroupSessionManager {
        GroupSessionManager(identityProvider: { identity }, stateFileURL: tempStateURL())
    }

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

    private func recipientsJSON(groupIdHex: String, bob: TinyWebIdentity, readerHex: String) -> Data {
        Data("""
        {"group_id":"\(groupIdHex)",\
        "devices":[{"member_pubkey":"\(bob.member.publicKey.twHex)","device_pubkey":"\(bob.device.publicKey.twHex)"}],\
        "metadata_parents":[],"full_parents":[],"box_reader_pubkeys":["\(readerHex)"]}
        """.utf8)
    }

    // MARK: (a) Decode with box_reader_pubkeys + encode round-trip

    func testDecodeWithBoxReaderPubkeysRoundTrips() throws {
        let member = String(repeating: "a", count: 64)
        let device = String(repeating: "b", count: 64)
        let reader1 = String(repeating: "c", count: 64)
        let reader2 = String(repeating: "d", count: 64)
        let json = Data("""
        {"group_id":"\(groupHex())",\
        "devices":[{"member_pubkey":"\(member)","device_pubkey":"\(device)"}],\
        "metadata_parents":["\(member)"],"full_parents":[],\
        "box_reader_pubkeys":["\(reader1)","\(reader2)"]}
        """.utf8)

        let decoded = try JSONDecoder().decode(ShareRecipientSet.self, from: json)
        XCTAssertEqual(decoded.box_reader_pubkeys, [reader1, reader2])
        XCTAssertEqual(decoded.devices, [ShareRecipientDevice(member_pubkey: member, device_pubkey: device)])
        XCTAssertEqual(decoded.metadata_parents, [member])
        XCTAssertEqual(decoded.full_parents, [])

        let encoded = try JSONEncoder().encode(decoded)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(object["box_reader_pubkeys"] as? [String], [reader1, reader2])

        let roundTripped = try JSONDecoder().decode(ShareRecipientSet.self, from: encoded)
        XCTAssertEqual(roundTripped, decoded)
    }

    // MARK: (b) Decode without the field tolerates absence

    func testDecodeWithoutBoxReaderPubkeysDefaultsToEmpty() throws {
        let member = String(repeating: "a", count: 64)
        let device = String(repeating: "b", count: 64)
        let json = Data("""
        {"group_id":"\(groupHex())",\
        "devices":[{"member_pubkey":"\(member)","device_pubkey":"\(device)"}],\
        "metadata_parents":[],"full_parents":[]}
        """.utf8)

        let decoded = try JSONDecoder().decode(ShareRecipientSet.self, from: json)
        XCTAssertEqual(decoded.box_reader_pubkeys, [])
        XCTAssertEqual(decoded.devices.count, 1)
    }

    // MARK: (c) One extra envelope per box reader, reader can unwrap

    func testStartSessionBuildsBoxReaderShareReaderCanUnwrap() throws {
        let alice = try identity(memberSeed: 0xA1, deviceSeed: 0xA2)
        let bob = try identity(memberSeed: 0xB1, deviceSeed: 0xB2)
        let readerPair = try SodiumKit.signKeyPair(seed: twFill(0xE3, 32))
        let readerHex = readerPair.publicKey.twHex
        let groupIdHex = groupHex()
        let managerA = manager(for: alice)

        let started = try managerA.startSession(
            groupIdHex: groupIdHex,
            devices: [ShareRecipientDevice(
                member_pubkey: bob.member.publicKey.twHex,
                device_pubkey: bob.device.publicKey.twHex
            )],
            boxReaderPubkeys: [readerHex],
            now: 1_700_000_000
        )
        XCTAssertEqual(started.envelopes.count, 2)
        XCTAssertTrue(started.warnings.isEmpty)

        // The extra envelope is the box share: member=device=reader.
        let envelope = try Envelope(decoding: started.envelopes[1])
        XCTAssertEqual(envelope.header.contentType, TinyWebContentType.groupKeyShare)
        XCTAssertEqual(envelope.header.recipientsPubkey, [readerPair.publicKey])
        let share = try GroupKeyShare(decoding: envelope.payloadCiphertext)
        XCTAssertEqual(share.recipientMemberPubkey, readerPair.publicKey)
        XCTAssertEqual(share.recipientDevicePubkey, readerPair.publicKey)
        XCTAssertNil(GroupSessionManager.verifyShare(envelope: envelope, share: share))

        // The reader identity unwraps the session root key from it.
        XCTAssertEqual(envelope.keywraps.count, 1)
        let rootKey = try SodiumKit.unwrapKey(
            wrappedKey: envelope.keywraps[0].wrappedKey,
            keyNonce: envelope.keywraps[0].keyNonce,
            ephemeralPubkey: envelope.ephemeralPubkey,
            ourKeyPair: readerPair
        )
        XCTAssertEqual(rootKey.count, 32)

        // And via acceptShare: the reader holds the session and can
        // decrypt a group message sent under it.
        let readerIdentity = TinyWebIdentity(member: readerPair, device: readerPair)
        let managerReader = manager(for: readerIdentity)
        XCTAssertTrue(try managerReader.acceptShare(envelope: envelope))
        let sent = try managerA.encryptGroupMessage(
            groupIdHex: groupIdHex,
            membersHex: [alice.member.publicKey.twHex, bob.member.publicKey.twHex],
            text: "box-readable plaintext", now: 1_700_000_001
        )
        let opened = managerReader.decryptGroupMessage(try Message(decoding: sent.send.message.encoded()))
        XCTAssertEqual(opened.text, "box-readable plaintext")
        XCTAssertNil(opened.error)
    }

    // MARK: (d) Failure semantics

    func testFailingBoxShareDegradesToWarningWhileDeviceShareLands() throws {
        let alice = try identity(memberSeed: 0xA1, deviceSeed: 0xA2)
        let bob = try identity(memberSeed: 0xB1, deviceSeed: 0xB2)
        // Invalid-hex reader pubkey forces the build failure.
        let invalidReader = String(repeating: "z", count: 64)

        let started = try manager(for: alice).startSession(
            groupIdHex: groupHex(),
            devices: [ShareRecipientDevice(
                member_pubkey: bob.member.publicKey.twHex,
                device_pubkey: bob.device.publicKey.twHex
            )],
            boxReaderPubkeys: [invalidReader],
            now: 1_700_000_000
        )
        XCTAssertEqual(started.envelopes.count, 1)
        XCTAssertEqual(started.warnings.count, 1)
        XCTAssertTrue(
            started.warnings[0].hasPrefix("share to box reader "),
            started.warnings[0]
        )
        XCTAssertTrue(started.warnings[0].contains(" failed: "), started.warnings[0])
    }

    func testDeviceFailureRescuedByBoxShareDoesNotThrow() throws {
        let alice = try identity(memberSeed: 0xA1, deviceSeed: 0xA2)
        let readerPair = try SodiumKit.signKeyPair(seed: twFill(0xE3, 32))
        let invalid = String(repeating: "z", count: 64)

        let started = try manager(for: alice).startSession(
            groupIdHex: groupHex(),
            devices: [ShareRecipientDevice(member_pubkey: invalid, device_pubkey: invalid)],
            boxReaderPubkeys: [readerPair.publicKey.twHex],
            now: 1_700_000_000
        )
        XCTAssertEqual(started.envelopes.count, 1)
        XCTAssertEqual(started.warnings.count, 1)
        XCTAssertTrue(started.warnings[0].hasPrefix("share to device "), started.warnings[0])
    }

    func testThrowOnlyWhenEveryAttemptedShareFails() throws {
        let alice = try identity(memberSeed: 0xA1, deviceSeed: 0xA2)
        let invalid = String(repeating: "z", count: 64)

        // Device + box reader both fail -> throw.
        XCTAssertThrowsError(try manager(for: alice).startSession(
            groupIdHex: groupHex(),
            devices: [ShareRecipientDevice(member_pubkey: invalid, device_pubkey: invalid)],
            boxReaderPubkeys: [invalid],
            now: 1_700_000_000
        )) { error in
            guard case GroupSessionError.malformed(let message) = error else {
                return XCTFail("expected malformed, got \(error)")
            }
            XCTAssertTrue(
                message.hasPrefix("Could not hand out the group key to any device: "),
                message
            )
        }

        // Box reader alone fails -> throw (attempted = 1).
        XCTAssertThrowsError(try manager(for: alice).startSession(
            groupIdHex: groupHex(),
            devices: [],
            boxReaderPubkeys: [invalid],
            now: 1_700_000_000
        )) { error in
            guard case GroupSessionError.malformed(let message) = error else {
                return XCTFail("expected malformed, got \(error)")
            }
            XCTAssertTrue(
                message.hasPrefix("Could not hand out the group key to any device: "),
                message
            )
        }
    }

    func testZeroAttemptedSharesDoesNotThrow() throws {
        let alice = try identity(memberSeed: 0xA1, deviceSeed: 0xA2)
        let managerA = manager(for: alice)
        let groupIdHex = groupHex()

        let started = try managerA.startSession(
            groupIdHex: groupIdHex, devices: [], boxReaderPubkeys: [], now: 1_700_000_000
        )
        XCTAssertTrue(started.envelopes.isEmpty)
        XCTAssertTrue(started.warnings.isEmpty)
        XCTAssertFalse(started.sessionId.isEmpty)
        XCTAssertEqual(managerA.currentOwnSessionId(groupIdHex: groupIdHex), started.sessionId)
    }

    // MARK: ensureSession wiring (mirrors Android BoxShareWiringTest)

    func testEnsureSessionSubmitsDeviceAndBoxReaderShares() async throws {
        let alice = try identity(memberSeed: 0xA1, deviceSeed: 0xA2)
        let bob = try identity(memberSeed: 0xB1, deviceSeed: 0xB2)
        let readerPair = try SodiumKit.signKeyPair(seed: twFill(0xE3, 32))
        let readerHex = readerPair.publicKey.twHex
        var submitted: [Data] = []

        let client = stubClient(identity: alice) { request in
            let path = request.url?.path ?? ""
            if path.hasSuffix("/share-recipients") {
                return (200, self.recipientsJSON(groupIdHex: self.groupHex(), bob: bob, readerHex: readerHex))
            }
            if path.hasSuffix("/content/submit") {
                if let body = request.httpBody { submitted.append(body) }
                return (200, Data("ok".utf8))
            }
            return (404, Data(#"{"error":"unexpected"}"#.utf8))
        }
        let managerA = manager(for: alice)
        let ensured = try await managerA.ensureSession(using: client, groupIdHex: groupHex())
        XCTAssertTrue(ensured.warnings.isEmpty, ensured.warnings.joined(separator: "; "))
        XCTAssertEqual(submitted.count, 2)

        let boxEnvelope = try Envelope(decoding: submitted[1])
        let boxShare = try GroupKeyShare(decoding: boxEnvelope.payloadCiphertext)
        XCTAssertEqual(boxShare.recipientMemberPubkey, readerPair.publicKey)
        XCTAssertEqual(boxShare.recipientDevicePubkey, readerPair.publicKey)
    }

    func testEnsureSessionSubmitFailureCountsDevicesPlusBoxReaders() async throws {
        let alice = try identity(memberSeed: 0xA1, deviceSeed: 0xA2)
        let bob = try identity(memberSeed: 0xB1, deviceSeed: 0xB2)
        let readerPair = try SodiumKit.signKeyPair(seed: twFill(0xE3, 32))
        let readerHex = readerPair.publicKey.twHex
        var submitCount = 0

        // First submit (device share) fails, second (box share)
        // succeeds: attempted = 2, warnings = 1, so no throw. The
        // old devices-only check would have thrown here.
        let client = stubClient(identity: alice) { request in
            let path = request.url?.path ?? ""
            if path.hasSuffix("/share-recipients") {
                return (200, self.recipientsJSON(groupIdHex: self.groupHex(), bob: bob, readerHex: readerHex))
            }
            if path.hasSuffix("/content/submit") {
                submitCount += 1
                if submitCount == 1 {
                    return (500, Data(#"{"error":"boom"}"#.utf8))
                }
                return (200, Data("ok".utf8))
            }
            return (404, Data(#"{"error":"unexpected"}"#.utf8))
        }
        let ensured = try await manager(for: alice).ensureSession(using: client, groupIdHex: groupHex())
        XCTAssertEqual(submitCount, 2)
        XCTAssertEqual(ensured.warnings.count, 1)
        XCTAssertTrue(ensured.warnings[0].hasPrefix("share submit failed: "), ensured.warnings[0])
    }

    func testEnsureSessionThrowsWhenEverySubmitFails() async throws {
        let alice = try identity(memberSeed: 0xA1, deviceSeed: 0xA2)
        let bob = try identity(memberSeed: 0xB1, deviceSeed: 0xB2)
        let readerPair = try SodiumKit.signKeyPair(seed: twFill(0xE3, 32))
        let readerHex = readerPair.publicKey.twHex

        let client = stubClient(identity: alice) { request in
            let path = request.url?.path ?? ""
            if path.hasSuffix("/share-recipients") {
                return (200, self.recipientsJSON(groupIdHex: self.groupHex(), bob: bob, readerHex: readerHex))
            }
            if path.hasSuffix("/content/submit") {
                return (500, Data(#"{"error":"boom"}"#.utf8))
            }
            return (404, Data(#"{"error":"unexpected"}"#.utf8))
        }
        do {
            _ = try await manager(for: alice).ensureSession(using: client, groupIdHex: groupHex())
            XCTFail("expected malformed throw")
        } catch let error as GroupSessionError {
            guard case .malformed(let message) = error else {
                return XCTFail("expected malformed, got \(error)")
            }
            XCTAssertTrue(
                message.hasPrefix("Could not hand out the group key to any device: "),
                message
            )
        }
    }
}

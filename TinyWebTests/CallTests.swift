import XCTest
import CryptoKit
import Security
@testable import TinyWeb

/// Calls (content type 168): TWCALL digest byte-for-byte, record
/// bytes, envelope contract, fingerprint/ICE helpers, missed-note
/// store, client contract, and AppModel signal handling with stub
/// transport only — no live node, no second device.
final class CallTests: XCTestCase {

    override func setUp() {
        super.setUp()
        SodiumKit.initialize()
    }

    private func identity() throws -> (identity: TinyWebIdentity, member: TWSignKeyPair, device: TWSignKeyPair) {
        let member = try SodiumKit.signKeyPair(seed: twFill(0x71, 32))
        let device = try SodiumKit.signKeyPair(seed: twFill(0x72, 32))
        return (TinyWebIdentity(member: member, device: device), member, device)
    }

    private static let fingerprint = "SHA-256 D2:FA:0E:C3:22:59:5E:14:95:69:92:3D:13:B4:84:24:2C:C2:19:C4:8F:36:E6:2F:28:FE:DB:BB:7E:32:81:25"

    private var audioSDP: String {
        "v=0\r\no=- 461 2 IN IP4 127.0.0.1\r\ns=-\r\nt=0 0\r\n"
            + "a=fingerprint:\(Self.fingerprint.lowercased())\r\n"
            + "m=audio 9 UDP/TLS/RTP/SAVPF 111\r\na=mid:0\r\n"
    }

    private var videoSDP: String {
        audioSDP + "m=video 9 UDP/TLS/RTP/SAVPF 96\r\na=mid:1\r\n"
    }

    // MARK: Digest (byte-for-byte against the spec)

    func testCallSignalDigestHandComputed() throws {
        let callId = twFill(0x11, 16)
        let fromMember = twFill(0x21, 32)
        let fromDevice = twFill(0x22, 32)
        let toMember = twFill(0x31, 32)
        let toDevice = twFill(0x32, 32)
        func lp(_ bytes: Data, into data: inout Data) {
            var len = UInt32(bytes.count).littleEndian
            data.append(Data(bytes: &len, count: 4))
            data.append(bytes)
        }
        var input = Data("TWCALL".utf8)
        input.append(0)
        input.append(callId)
        lp(Data("invite".utf8), into: &input)
        input.append(fromMember)
        input.append(fromDevice)
        input.append(toMember)
        input.append(toDevice)
        lp(Data(Self.fingerprint.utf8), into: &input)
        lp(Data("SDP".utf8), into: &input)
        var ts = UInt64(1_700_000_000).littleEndian
        input.append(Data(bytes: &ts, count: 8))
        let expected = Data(SHA256.hash(data: input))
        XCTAssertEqual(
            try Digests.callSignalDigest(
                callId: callId, kind: "invite",
                fromMemberPubkey: fromMember, fromDevicePubkey: fromDevice,
                toMemberPubkey: toMember, toDevicePubkey: toDevice,
                mediaFingerprint: Self.fingerprint, payload: "SDP",
                createdAt: 1_700_000_000
            ),
            expected
        )
        // Empty payload/fingerprint still length-prefix as zero.
        var emptyInput = Data("TWCALL".utf8)
        emptyInput.append(0)
        emptyInput.append(callId)
        lp(Data("end".utf8), into: &emptyInput)
        emptyInput.append(fromMember); emptyInput.append(fromDevice)
        emptyInput.append(toMember); emptyInput.append(toDevice)
        lp(Data(), into: &emptyInput)
        lp(Data(), into: &emptyInput)
        emptyInput.append(Data(bytes: &ts, count: 8))
        XCTAssertEqual(
            try Digests.callSignalDigest(
                callId: callId, kind: "end",
                fromMemberPubkey: fromMember, fromDevicePubkey: fromDevice,
                toMemberPubkey: toMember, toDevicePubkey: toDevice,
                mediaFingerprint: "", payload: "", createdAt: 1_700_000_000
            ),
            Data(SHA256.hash(data: emptyInput))
        )
    }

    // MARK: Record bytes + round-trip

    func testCallSignalRecordBytesAndRoundTrip() throws {
        let record = CallSignal(
            callId: twFill(0x11, 16), kind: "invite",
            fromMemberPubkey: twFill(0x21, 32), fromDevicePubkey: twFill(0x22, 32),
            toMemberPubkey: twFill(0x31, 32), toDevicePubkey: twFill(0x32, 32),
            mediaFingerprint: Self.fingerprint, payload: "SDP",
            createdAt: 1_700_000_000,
            signature: twFill(0x23, 64)
        )
        XCTAssertEqual(try CallSignal(decoding: record.encoded()), record)
        let bytes = record.encoded()
        XCTAssertEqual(bytes[0], 0x0A) // field 1, wire type 2
        XCTAssertEqual(bytes[1], 16)
        // Empty strings/zero time elide; ids and keys remain.
        let minimal = CallSignal(
            callId: twFill(0x11, 16), kind: "end",
            fromMemberPubkey: twFill(0x21, 32), fromDevicePubkey: twFill(0x22, 32),
            toMemberPubkey: twFill(0x31, 32), toDevicePubkey: twFill(0x32, 32)
        )
        XCTAssertEqual(try CallSignal(decoding: minimal.encoded()), minimal)
    }

    // MARK: Envelope contract

    func testCallSignalEnvelopeContract() throws {
        let (identity, member, device) = try identity()
        let bytes = try Calls.buildSignalEnvelope(
            callId: twFill(0x33, 16), kind: "invite",
            toMemberPubkey: twFill(0x41, 32), toDevicePubkey: twFill(0x42, 32),
            mediaFingerprint: Self.fingerprint, payload: "SDP",
            identity: identity, now: 1_700_000_500
        )
        let envelope = try Envelope(decoding: bytes)
        XCTAssertEqual(envelope.header.contentType, 168)
        XCTAssertEqual(envelope.header.contentType, TinyWebContentType.callSignal)
        XCTAssertEqual(envelope.header.version, 1)
        XCTAssertEqual(envelope.header.schemaVersion, 1)
        XCTAssertEqual(envelope.header.timestamp, 1_700_000_500)
        XCTAssertEqual(envelope.header.senderPubkey, device.publicKey)
        XCTAssertTrue(envelope.header.recipientsPubkey.isEmpty)
        XCTAssertEqual(envelope.payloadNonce, Data(repeating: 0, count: 24))
        XCTAssertEqual(envelope.ephemeralPubkey, device.publicKey)
        XCTAssertTrue(envelope.keywraps.isEmpty)
        let envDigest = try Digests.envelopeDigest(header: envelope.header, ciphertext: envelope.payloadCiphertext)
        XCTAssertTrue(SodiumKit.verifyDetached(signature: envelope.signature, message: envDigest, publicKey: device.publicKey))

        let record = try Calls.signal(inEnvelopeBytes: bytes)
        XCTAssertEqual(record.kind, "invite")
        XCTAssertEqual(record.payload, "SDP")
        XCTAssertEqual(record.fromMemberPubkey, member.publicKey)
        XCTAssertEqual(record.fromDevicePubkey, device.publicKey)
        XCTAssertEqual(record.signature.count, 64)
        XCTAssertTrue(Calls.verify(record))
    }

    // MARK: Every kind on the wire (signature field regression)

    /// Each kind the app can send must arrive on the wire with
    /// the 64-byte signature in protobuf field 10 — the field
    /// the box (`content.proto` `CallSignal.signature = 10`,
    /// mirrored by the Android client) reads — and that
    /// signature must verify over the TWCALL digest with the
    /// sender device key. A signature carried in any other
    /// field reads on the box as a short non-signature value
    /// and every signal is rejected as malformed.
    func testEverySignalKindCarriesVerifyingSignatureInField10() throws {
        let (identity, _, device) = try identity()
        for kind in ["invite", "accept", "decline", "end", "candidate", "restart"] {
            let bytes = try Calls.buildSignalEnvelope(
                callId: twFill(0x33, 16), kind: kind,
                toMemberPubkey: twFill(0x41, 32), toDevicePubkey: twFill(0x42, 32),
                mediaFingerprint: kind == "invite" || kind == "accept" ? Self.fingerprint : "",
                payload: kind == "end" || kind == "decline" ? "" : "PAYLOAD",
                identity: identity, now: 1_700_000_500
            )
            let record = try Calls.signal(inEnvelopeBytes: bytes)
            XCTAssertEqual(record.kind, kind)
            XCTAssertEqual(record.signature.count, 64, "\(kind): signature must be 64 bytes")
            XCTAssertTrue(Calls.verify(record), "\(kind): signature must verify over TWCALL")
            XCTAssertTrue(SodiumKit.verifyDetached(
                signature: record.signature,
                message: try Digests.callSignalDigest(signal: record),
                publicKey: device.publicKey
            ), "\(kind): signature must verify with the sender device key")

            var fields: [Int: [Data]] = [:]
            var reader = ProtobufReader(try Envelope(decoding: bytes).payloadCiphertext)
            while !reader.isAtEnd {
                let tag = try reader.readTag()
                if tag.wireType == 2 {
                    fields[tag.fieldNumber, default: []].append(try reader.readLengthDelimited())
                } else if tag.wireType == 0 {
                    _ = try reader.readVarint()
                } else {
                    try reader.skipField(wireType: tag.wireType)
                }
            }
            XCTAssertEqual(fields[10]?.first?.count, 64, "\(kind): wire field 10 must be the 64-byte signature")
            XCTAssertEqual(fields[10]?.first, record.signature, "\(kind): wire field 10 must carry the record signature")
            XCTAssertNil(fields[11], "\(kind): no field 11 on the wire")
            XCTAssertNil(fields[12], "\(kind): no field 12 on the wire")
        }
    }

    /// A record encoded the way the box and the Android client
    /// encode it (signature in field 10, no other tail fields)
    /// must decode with its signature intact.
    func testDecodesServerShapedRecordSignatureField10() throws {
        var w = ProtobufWriter()
        w.writeBytesField(1, twFill(0x11, 16))
        w.writeStringField(2, "invite")
        w.writeBytesField(3, twFill(0x21, 32))
        w.writeBytesField(4, twFill(0x22, 32))
        w.writeBytesField(5, twFill(0x31, 32))
        w.writeBytesField(6, twFill(0x32, 32))
        w.writeStringField(7, Self.fingerprint)
        w.writeStringField(8, "SDP")
        w.writeUInt64Field(9, 1_700_000_000)
        w.writeBytesField(10, twFill(0x23, 64))
        let record = try CallSignal(decoding: w.data)
        XCTAssertEqual(record.kind, "invite")
        XCTAssertEqual(record.signature, twFill(0x23, 64))
    }

    // MARK: Fingerprint + SDP media + ICE JSON

    func testFingerprintExtractionAndMatching() {
        XCTAssertEqual(Calls.fingerprint(fromSDP: audioSDP), Self.fingerprint)
        XCTAssertTrue(Calls.fingerprintMatchesSDP(Self.fingerprint, sdp: audioSDP))
        XCTAssertTrue(Calls.fingerprintMatchesSDP(Self.fingerprint.lowercased(), sdp: audioSDP))
        XCTAssertFalse(Calls.fingerprintMatchesSDP(
            "SHA-256 00:00:00:00:00:00:00:00:00:00:00:00:00:00:00:00:00:00:00:00:00:00:00:00:00:00:00:00:00:00:00:00",
            sdp: audioSDP
        ))
        XCTAssertNil(Calls.fingerprint(fromSDP: "v=0\r\nm=audio 9 UDP/TLS/RTP/SAVPF 111\r\n"))
        XCTAssertFalse(Calls.fingerprintMatchesSDP(Self.fingerprint, sdp: "v=0\r\n"))
    }

    // MARK: Fingerprint format interop (iOS "SHA-256 AA:.." vs Android hex-only)

    private static let fingerprintHexOnly = "D2:FA:0E:C3:22:59:5E:14:95:69:92:3D:13:B4:84:24:2C:C2:19:C4:8F:36:E6:2F:28:FE:DB:BB:7E:32:81:25"

    func testFingerprintInteropSignedPrefixedVsSDPSameValueMatches() {
        XCTAssertTrue(Calls.fingerprintMatchesSDP(Self.fingerprint, sdp: audioSDP))
        XCTAssertTrue(Calls.fingerprintsMatch(Self.fingerprint, Self.fingerprint.lowercased()))
        XCTAssertTrue(Calls.fingerprintsMatch("sha-256 \(Self.fingerprintHexOnly.lowercased())", Self.fingerprint))
    }

    func testFingerprintInteropSignedHexOnlyVsSDPMatches() {
        XCTAssertTrue(Calls.fingerprintMatchesSDP(Self.fingerprintHexOnly, sdp: audioSDP))
        XCTAssertTrue(Calls.fingerprintMatchesSDP(Self.fingerprintHexOnly.lowercased(), sdp: audioSDP))
        XCTAssertTrue(Calls.fingerprintsMatch(Self.fingerprintHexOnly, Self.fingerprint))
        XCTAssertTrue(Calls.fingerprintsMatch(Self.fingerprint, Self.fingerprintHexOnly.lowercased()))
    }

    func testFingerprintInteropDifferentHexDoesNotMatch() {
        let other = "00:11:22:33:44:55:66:77:88:99:AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99:AA:BB:CC:DD:EE:FF"
        XCTAssertFalse(Calls.fingerprintMatchesSDP("SHA-256 \(other)", sdp: audioSDP))
        XCTAssertFalse(Calls.fingerprintMatchesSDP(other, sdp: audioSDP))
        XCTAssertFalse(Calls.fingerprintsMatch(Self.fingerprint, "SHA-256 \(other)"))
        XCTAssertFalse(Calls.fingerprintsMatch(Self.fingerprintHexOnly, other))
    }

    func testFingerprintInteropEmptySignedNeverMatches() {
        XCTAssertFalse(Calls.fingerprintMatchesSDP("", sdp: audioSDP))
        XCTAssertFalse(Calls.fingerprintMatchesSDP("   ", sdp: audioSDP))
        XCTAssertFalse(Calls.fingerprintsMatch("", Self.fingerprint))
        XCTAssertFalse(Calls.fingerprintsMatch(Self.fingerprintHexOnly, ""))
        XCTAssertFalse(Calls.fingerprintMatchesSDP(Self.fingerprint, sdp: "v=0\r\n"))
    }

    func testFingerprintValueStripsAlgorithmPrefix() {
        XCTAssertEqual(Calls.fingerprintValue(Self.fingerprint), Self.fingerprintHexOnly)
        XCTAssertEqual(Calls.fingerprintValue(Self.fingerprintHexOnly.lowercased()), Self.fingerprintHexOnly)
        XCTAssertEqual(Calls.fingerprintValue("sha-256 \(Self.fingerprintHexOnly)"), Self.fingerprintHexOnly)
        XCTAssertEqual(Calls.fingerprintValue(""), "")
        XCTAssertEqual(Calls.fingerprintValue(fromSDP: audioSDP), Self.fingerprintHexOnly)
    }

    func testSendSideNormalizationBuiltInviteCarriesHexOnly() throws {
        let (identity, _, _) = try identity()
        let bytes = try Calls.buildSignalEnvelope(
            callId: twFill(0x33, 16), kind: "invite",
            toMemberPubkey: twFill(0x41, 32), toDevicePubkey: twFill(0x42, 32),
            mediaFingerprint: Self.fingerprint, payload: audioSDP,
            identity: identity, now: 1_700_000_500
        )
        let record = try Calls.signal(inEnvelopeBytes: bytes)
        XCTAssertEqual(record.mediaFingerprint, Self.fingerprintHexOnly)
        XCTAssertFalse(record.mediaFingerprint.contains("SHA-256"))
        XCTAssertTrue(Calls.verify(record))
        // Hex-only input stays hex-only.
        let bytes2 = try Calls.buildSignalEnvelope(
            callId: twFill(0x33, 16), kind: "accept",
            toMemberPubkey: twFill(0x41, 32), toDevicePubkey: twFill(0x42, 32),
            mediaFingerprint: Self.fingerprintHexOnly.lowercased(), payload: audioSDP,
            identity: identity, now: 1_700_000_500
        )
        let record2 = try Calls.signal(inEnvelopeBytes: bytes2)
        XCTAssertEqual(record2.mediaFingerprint, Self.fingerprintHexOnly)
        XCTAssertTrue(Calls.verify(record2))
    }

    func testMediaDetectionFromSDP() {
        XCTAssertEqual(CallMedia.fromSDP(audioSDP), .voice)
        XCTAssertEqual(CallMedia.fromSDP(videoSDP), .video)
    }

    func testAndroidCandidatePayloadParsesExactly() {
        // The exact shape the Android app sends in a candidate
        // signal: keys sdpMid, sdpMLineIndex, candidate.
        let payload = #"{"sdpMid":"0","sdpMLineIndex":0,"candidate":"candidate:10537 1 udp 2122260223 192.168.1.10 54321 typ host generation 0 ufrag abcd network-id 1"}"#
        let parsed = Calls.parseCandidateJSON(payload)
        XCTAssertEqual(parsed?.sdpMid, "0")
        XCTAssertEqual(parsed?.sdpMLineIndex, 0)
        XCTAssertEqual(parsed?.candidate, "candidate:10537 1 udp 2122260223 192.168.1.10 54321 typ host generation 0 ufrag abcd network-id 1")
        XCTAssertEqual(Calls.candidateType(fromJSON: payload), "host")
    }

    func testCandidateJSONRoundTrip() {
        let json = Calls.candidateJSON(
            candidate: "candidate:1 1 udp 2113937151 192.168.1.2 5000 typ host",
            sdpMid: "0", sdpMLineIndex: 0, usernameFragment: "abcd"
        )
        let parsed = Calls.parseCandidateJSON(json)
        XCTAssertEqual(parsed?.candidate, "candidate:1 1 udp 2113937151 192.168.1.2 5000 typ host")
        XCTAssertEqual(parsed?.sdpMid, "0")
        XCTAssertEqual(parsed?.sdpMLineIndex, 0)
        XCTAssertEqual(parsed?.usernameFragment, "abcd")
        XCTAssertNil(Calls.parseCandidateJSON("{}"))
        XCTAssertNil(Calls.parseCandidateJSON("not json"))
    }

    // MARK: Missed-call store + busy rule

    func testMissedCallStoreLifecycle() {
        let defaults = UserDefaults(suiteName: "tw-call-tests-\(UUID().uuidString)")!
        let store = MissedCallStore(defaults: defaults)
        XCTAssertFalse(store.hasMissed(familyId: "fam", memberHex: "aa"))
        store.markMissed(familyId: "fam", memberHex: "aa")
        XCTAssertTrue(store.hasMissed(familyId: "fam", memberHex: "aa"))
        XCTAssertFalse(store.hasMissed(familyId: "other", memberHex: "aa"))
        store.clear(familyId: "fam", memberHex: "aa")
        XCTAssertFalse(store.hasMissed(familyId: "fam", memberHex: "aa"))
    }

    func testBusyAndMissedRules() {
        XCTAssertTrue(Calls.shouldAutoDeclineInvite(hasActiveCall: true))
        XCTAssertFalse(Calls.shouldAutoDeclineInvite(hasActiveCall: false))
        XCTAssertTrue(Calls.owesMissedNote(connected: false, endedByRemoteDeclineOrTimeout: true))
        XCTAssertFalse(Calls.owesMissedNote(connected: true, endedByRemoteDeclineOrTimeout: true))
        XCTAssertFalse(Calls.owesMissedNote(connected: false, endedByRemoteDeclineOrTimeout: false))
    }

    // MARK: Client contract (stub transport)

    private func stubClient(
        handler: @escaping (URLRequest) -> (status: Int, body: Data)
    ) -> TinyWebClient {
        TinyWebClient(
            configuration: TinyWebClientConfiguration(
                baseURL: URL(string: "https://node.test/api")!,
                apiKey: "unit-test-key"
            ),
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

    func testGetCallSignalsParsesContract() async throws {
        let (identity, _, _) = try identity()
        var seenPath: String?
        var seenQuery: String?
        let client = stubClient { request in
            seenPath = request.url?.path
            seenQuery = request.url?.query
            return (200, Data(#"{"signals":[{"call_id":"00112233445566778899aabbccddeeff","kind":"invite","from_member_pubkey":"aa","from_device_pubkey":"bb","media_fingerprint":"SHA-256 AA","payload":"SDP","created_at":1700000000}],"count":1}"#.utf8))
        }.withIdentity(identity)
        let signals = try await client.getCallSignals(since: 42)
        XCTAssertEqual(seenPath, "/api/calls/signals")
        XCTAssertEqual(seenQuery, "since=42")
        XCTAssertEqual(signals.count, 1)
        XCTAssertEqual(signals.first?.kind, "invite")
        XCTAssertEqual(signals.first?.payload, "SDP")
        XCTAssertEqual(signals.first?.created_at, 1_700_000_000)
    }

    func testAudioOwnershipFirstLiveOwnsAndClosePromotes() {
        var ownership = CallAudioOwnership()
        XCTAssertTrue(ownership.register("pair-a"))
        XCTAssertFalse(ownership.register("pair-b"))
        XCTAssertEqual(ownership.ownerId, "pair-a")
        // A non-owner leaving must not disable the shared unit.
        var out = ownership.unregister("pair-b")
        XCTAssertFalse(out.wasOwner)
        XCTAssertFalse(out.isLast)
        XCTAssertNil(out.promotedId)
        // Rejoining while pair-a still lives queues behind it:
        // register returns true only for the (one) owner.
        XCTAssertFalse(ownership.register("pair-b"))
        XCTAssertEqual(ownership.ownerId, "pair-a")
        // The owner leaving promotes the next live engine.
        out = ownership.unregister("pair-a")
        XCTAssertTrue(out.wasOwner)
        XCTAssertFalse(out.isLast)
        XCTAssertEqual(out.promotedId, "pair-b")
        // Only the last close may disable the shared unit.
        out = ownership.unregister("pair-b")
        XCTAssertTrue(out.isLast)
    }

    func testPollSinceStepsBackOneSecondAndHandledSetDedupes() {
        XCTAssertEqual(Calls.pollSince(forCursor: 0), 0)
        XCTAssertEqual(Calls.pollSince(forCursor: 1), 0)
        XCTAssertEqual(Calls.pollSince(forCursor: 1_700_000_000), 1_699_999_999)
        var handled = CallSignalHandledSet()
        let candidate = NodeCallSignal(
            call_id: "aa", kind: "candidate", from_member_pubkey: "bb",
            from_device_pubkey: "cc", payload: "candidate:1", created_at: 100)
        XCTAssertTrue(handled.markIfNew(candidate))
        XCTAssertFalse(handled.markIfNew(candidate), "same-second re-delivery must be skipped")
        var other = candidate
        other.payload = "candidate:2"
        XCTAssertTrue(handled.markIfNew(other), "a different candidate in the same second is new")
    }

    func testGetCallSignalsDecodesWithoutCount() async throws {
        let (identity, _, _) = try identity()
        let client = stubClient { _ in
            (200, Data(#"{"signals":[{"call_id":"00112233445566778899aabbccddeeff","kind":"invite","from_member_pubkey":"aa","from_device_pubkey":"bb","media_fingerprint":"","payload":"SDP","created_at":1700000000}]}"#.utf8))
        }.withIdentity(identity)
        let signals = try await client.getCallSignals(since: 42)
        XCTAssertEqual(signals.count, 1)
        XCTAssertEqual(signals.first?.kind, "invite")
    }

    func testSubmitCallSignalUsesContentSubmit() async throws {
        let (identity, _, _) = try identity()
        var paths: [String] = []
        let client = stubClient { request in
            paths.append(request.url?.path ?? "")
            return (200, Data("ok".utf8))
        }.withIdentity(identity)
        let bytes = try Calls.buildSignalEnvelope(
            callId: twFill(0x11, 16), kind: "end",
            toMemberPubkey: twFill(0x31, 32), toDevicePubkey: twFill(0x32, 32),
            identity: identity, now: 7
        )
        _ = try await client.submitCallSignal(bytes)
        XCTAssertEqual(paths, ["/api/content/submit"])
    }

    // MARK: AppModel signal handling (stub transport)

    private final class CallCapture {
        var submitBodies: [Data] = []
        var statsBodies: [Data] = []
        var statsPaths: [String] = []
    }

    @MainActor
    private func enrolledCallModel(capture: CallCapture) async -> AppModel {
        let client = stubClient { request in
            let path = request.url?.path ?? ""
            if path.hasSuffix("/setup/status") {
                return (200, Data(#"{"fresh":true,"member_count":0}"#.utf8))
            }
            if path.hasSuffix("/setup/founder") {
                guard let body = request.httpBody,
                      let object = try? JSONSerialization.jsonObject(with: body),
                      let fields = object as? [String: Any],
                      let member = fields["member_pubkey"] as? String,
                      let device = fields["device_pubkey"] as? String else {
                    return (400, Data(#"{"error":"bad founder body"}"#.utf8))
                }
                return (200, Data("{\"member_pubkey\":\"\(member)\",\"device_pubkey\":\"\(device)\"}".utf8))
            }
            if path.hasSuffix("/content/submit") {
                capture.submitBodies.append(request.httpBody ?? Data())
                return (200, Data("ok".utf8))
            }
            if path.hasSuffix("/calls/stats") {
                capture.statsPaths.append(path)
                capture.statsBodies.append(request.httpBody ?? Data())
                return (200, Data("ok".utf8))
            }
            if path.hasSuffix("/calls/signals") {
                return (200, Data(#"{"signals":[],"count":0}"#.utf8))
            }
            if path.hasSuffix("/lobby/signals") {
                return (200, Data(#"{"signals":[],"count":0}"#.utf8))
            }
            if path.hasSuffix("/household/devices") {
                let member = twFill(0x61, 32).twHex
                let device = twFill(0x62, 32).twHex
                let json = "{\"members\":[{\"member\":\"\(member)\",\"username\":\"Partner\",\"parents\":[],\"devices\":[{\"device_pubkey\":\"\(device)\",\"label\":\"Partner phone\",\"status\":\"active\",\"issued_at\":1,\"expires_at\":0}]}]}"
                return (200, Data(json.utf8))
            }
            return (404, Data(#"{"error":"unexpected"}"#.utf8))
        }
        let store = InMemoryEnrollmentStore()
        let manager = EnrollmentManager(store: store, client: client, now: { 1_700_000_000 })
        let sessions = GroupSessionManager(
            identityProvider: { try manager.identity() },
            stateFileURL: FileManager.default.temporaryDirectory
                .appendingPathComponent("tw-call-\(UUID().uuidString).json")
        )
        let model = AppModel(
            enrollmentManager: manager,
            groupSessions: sessions,
            configuration: client.configuration
        )
        model.joining.displayNameDraft = "Founder Parent"
        model.joining.deviceLabelDraft = "Parent iPhone"
        await model.joining.submitFounderSetup()
        return model
    }

    private func inviteSignal(createdAt: UInt64) -> NodeCallSignal {
        NodeCallSignal(
            call_id: twFill(0x51, 16).twHex, kind: "invite",
            from_member_pubkey: twFill(0x61, 32).twHex,
            from_device_pubkey: twFill(0x62, 32).twHex,
            media_fingerprint: Self.fingerprint, payload: audioSDP,
            created_at: createdAt
        )
    }

    @MainActor
    func testIncomingInviteRingsThenRemoteEndMisses() async {
        let capture = CallCapture()
        let model = await enrolledCallModel(capture: capture)
        let now = UInt64(Date().timeIntervalSince1970)
        await model.calls.handleCallSignal(inviteSignal(createdAt: now))
        guard case .incoming(_, let partner, let media) = model.calls.callPhase else {
            return XCTFail("expected incoming, got \(model.calls.callPhase)")
        }
        XCTAssertEqual(partner, twFill(0x61, 32).twHex)
        XCTAssertEqual(media, .voice)
        await model.calls.handleCallSignal(NodeCallSignal(
            call_id: twFill(0x51, 16).twHex, kind: "end",
            from_member_pubkey: twFill(0x61, 32).twHex,
            from_device_pubkey: twFill(0x62, 32).twHex, created_at: now
        ))
        XCTAssertEqual(model.calls.callPhase, .idle)
        if let familyId = model.houseFamilyId {
            XCTAssertTrue(model.missedCalls.missedCallStore.hasMissed(familyId: familyId, memberHex: partner))
            model.missedCalls.dismissMissedCall(from: partner)
            XCTAssertFalse(model.missedCalls.hasMissedCall(from: partner))
        }
    }

    @MainActor
    func testBusyInviteIsAutoDeclined() async throws {
        let capture = CallCapture()
        let model = await enrolledCallModel(capture: capture)
        model.calls.callPhase = .inCall(callId: twFill(0x99, 16).twHex, partnerHex: twFill(0x61, 32).twHex, media: .voice)
        let now = UInt64(Date().timeIntervalSince1970)
        await model.calls.handleCallSignal(inviteSignal(createdAt: now))
        guard case .inCall = model.calls.callPhase else {
            return XCTFail("busy call must survive, got \(model.calls.callPhase)")
        }
        let records = try capture.submitBodies.map { try Calls.signal(inEnvelopeBytes: $0) }
        XCTAssertEqual(records.last?.kind, "decline")
        XCTAssertEqual(records.last?.callId, twFill(0x51, 16))
    }

    @MainActor
    func testDuplicateInviteWhileConnectingDoesNotDeclineSameCall() async throws {
        // The locked/cold path delivers one invite twice (VoIP
        // wake fetch + signal poll). The second copy can land
        // after the owner answered, when the phase is no longer
        // .incoming; it must never be busy-declined, or the app
        // declines the very call it is connecting.
        let capture = CallCapture()
        let model = await enrolledCallModel(capture: capture)
        let now = UInt64(Date().timeIntervalSince1970)
        await model.calls.handleCallSignal(inviteSignal(createdAt: now))
        guard case .incoming = model.calls.callPhase else {
            return XCTFail("expected incoming, got \(model.calls.callPhase)")
        }
        model.calls.callPhase = .connecting(
            callId: twFill(0x51, 16).twHex,
            partnerHex: twFill(0x61, 32).twHex, media: .voice)
        let sentBefore = capture.submitBodies.count
        await model.calls.handleCallSignal(inviteSignal(createdAt: now))
        guard case .connecting = model.calls.callPhase else {
            return XCTFail("connecting call must survive a duplicate invite, got \(model.calls.callPhase)")
        }
        XCTAssertEqual(capture.submitBodies.count, sentBefore,
                       "duplicate invite must not send any signal, least of all decline")
    }

    @MainActor
    func testDuplicateInviteWhileInCallDoesNotDeclineSameCall() async throws {
        let capture = CallCapture()
        let model = await enrolledCallModel(capture: capture)
        let now = UInt64(Date().timeIntervalSince1970)
        await model.calls.handleCallSignal(inviteSignal(createdAt: now))
        model.calls.callPhase = .inCall(
            callId: twFill(0x51, 16).twHex,
            partnerHex: twFill(0x61, 32).twHex, media: .voice)
        let sentBefore = capture.submitBodies.count
        await model.calls.handleCallSignal(inviteSignal(createdAt: now))
        guard case .inCall = model.calls.callPhase else {
            return XCTFail("live call must survive a duplicate invite, got \(model.calls.callPhase)")
        }
        XCTAssertEqual(capture.submitBodies.count, sentBefore)
    }

    func testInviteDispositionMatrix() {
        let now: UInt64 = 1_700_000_100
        // Same call, any active phase: always a duplicate.
        XCTAssertEqual(
            Calls.inviteDisposition(
                signalCallId: "call-a", activeCallId: "call-a",
                hasActiveCall: true, createdAt: now, now: now),
            .ignoreDuplicate)
        // Different call while busy: genuine busy decline.
        XCTAssertEqual(
            Calls.inviteDisposition(
                signalCallId: "call-b", activeCallId: "call-a",
                hasActiveCall: true, createdAt: now, now: now),
            .declineBusy)
        // Idle + fresh: ring. Idle + stale: missed, never decline.
        XCTAssertEqual(
            Calls.inviteDisposition(
                signalCallId: "call-b", activeCallId: nil,
                hasActiveCall: false, createdAt: now, now: now),
            .ring)
        XCTAssertEqual(
            Calls.inviteDisposition(
                signalCallId: "call-b", activeCallId: nil,
                hasActiveCall: false, createdAt: now - 3600, now: now),
            .missedStale)
    }

    func testIdentityKeysStayReadableWhileLocked() {
        // The wake path reads its identity with the phone
        // locked; the Keychain class must not require unlock.
        XCTAssertEqual(
            KeychainStore.accessibleClass,
            kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly)
        XCTAssertNotEqual(
            KeychainStore.accessibleClass,
            kSecAttrAccessibleWhenUnlockedThisDeviceOnly)
    }

    func testRingWindowMathOnColdStart() {
        let now: UInt64 = 1_700_000_100
        // Age within the window rings, beyond it does not; a
        // future timestamp is clock skew, not age.
        XCTAssertTrue(Calls.isInviteLive(createdAt: now, now: now))
        XCTAssertTrue(Calls.isInviteLive(createdAt: now - Calls.ringWindow, now: now))
        XCTAssertFalse(Calls.isInviteLive(createdAt: now - Calls.ringWindow - 1, now: now))
        XCTAssertTrue(Calls.isInviteLive(createdAt: now + 60, now: now))
        // A cold start must look back over the whole ring
        // window, not start its poll cursor at launch time.
        XCTAssertEqual(Calls.coldStartPollCursor(now: now), now - Calls.ringWindow)
        XCTAssertEqual(Calls.coldStartPollCursor(now: 10), 0)
    }

    func testAudioGateEnablesOnlyAfterCallKitActivation() {
        // CallKit owns activation: the unit may be enabled only
        // once the session is configured AND didActivate has
        // arrived, in either order — and never without it (the
        // app no longer self-activates; that path connected
        // silently on device).
        var early = CallAudioGate()
        early.callKitActivated()
        XCTAssertFalse(early.shouldEnableAudioUnit)
        early.sessionConfigured()
        XCTAssertTrue(early.shouldEnableAudioUnit)
        // Configured but CallKit never activated: no enable.
        var late = CallAudioGate()
        late.sessionConfigured()
        XCTAssertFalse(late.shouldEnableAudioUnit)
        late.callKitActivated()
        XCTAssertTrue(late.shouldEnableAudioUnit)
        late.markEnabled()
        XCTAssertFalse(late.shouldEnableAudioUnit)
        // Deactivation and call end reset enablement.
        late.callKitDeactivated()
        XCTAssertFalse(late.isEnabled)
        XCTAssertFalse(late.shouldEnableAudioUnit)
        var ended = CallAudioGate()
        ended.sessionConfigured()
        ended.callKitActivated()
        ended.markEnabled()
        ended.callEnded()
        XCTAssertFalse(ended.shouldEnableAudioUnit)
        XCTAssertFalse(ended.isEnabled)
    }

    @MainActor
    func testStaleInviteBecomesMissedNotRing() async {
        let capture = CallCapture()
        let model = await enrolledCallModel(capture: capture)
        let old = UInt64(Date().timeIntervalSince1970) - 3600
        await model.calls.handleCallSignal(inviteSignal(createdAt: old))
        XCTAssertEqual(model.calls.callPhase, .idle)
        if let familyId = model.houseFamilyId {
            XCTAssertTrue(model.missedCalls.missedCallStore.hasMissed(familyId: familyId, memberHex: twFill(0x61, 32).twHex))
        }
    }

    @MainActor
    func testFakeGatheredLocalCandidateProducesExactlyOneCandidateSignalSend() async throws {
        let capture = CallCapture()
        let model = await enrolledCallModel(capture: capture)
        let now = UInt64(Date().timeIntervalSince1970)
        await model.calls.handleCallSignal(inviteSignal(createdAt: now))
        guard case .incoming = model.calls.callPhase else {
            return XCTFail("expected incoming, got \(model.calls.callPhase)")
        }
        let sentBefore = capture.submitBodies.count
        let fake = Calls.candidateJSON(
            candidate: "candidate:10537 1 udp 2122260223 192.168.1.10 54321 typ host generation 0",
            sdpMid: "0", sdpMLineIndex: 0, usernameFragment: nil
        )
        await model.calls.handleLocalCandidate(fake)
        XCTAssertEqual(capture.submitBodies.count, sentBefore + 1)
        let record = try Calls.signal(inEnvelopeBytes: capture.submitBodies.last ?? Data())
        XCTAssertEqual(record.kind, "candidate")
        XCTAssertEqual(record.payload, fake)
        XCTAssertEqual(record.callId, twFill(0x51, 16))
    }

    // MARK: In-call control bar (descriptors)

    func testInCallControlBarVideoExposesFiveSingleLineControls() {
        let items = CallControls.items(
            isMuted: false, isSpeakerOn: false, isCameraOn: true, media: .video
        )
        XCTAssertEqual(items.map(\.title), ["Mute", "Speaker", "Camera", "Flip", "End"])
        XCTAssertEqual(items.map(\.id), ["mute", "speaker", "camera", "flip", "end"])
        for item in items {
            XCTAssertFalse(item.title.contains("\n"), "\(item.title) must stay on one line")
            XCTAssertLessThanOrEqual(item.title.count, 7, "\(item.title) must stay short")
            XCTAssertFalse(item.systemImage.isEmpty)
        }
        XCTAssertEqual(items.last?.isDestructive, true)
        XCTAssertTrue(items.dropLast().allSatisfy { !$0.isDestructive })
        XCTAssertEqual(CallControls.controlWidth, CallControls.controlHeight)
        XCTAssertGreaterThan(CallControls.controlWidth, 0)
    }

    func testControlBarButtonSizeFits375PointContainer() {
        let size = CallControls.buttonSize(forContainerWidth: 375, count: 5)
        let total = size * 5
            + CallControls.interButtonSpacing * 4
            + CallControls.panelHorizontalPadding * 2
            + CallControls.screenHorizontalInset * 2
        XCTAssertLessThanOrEqual(total, 375)
        XCTAssertGreaterThanOrEqual(size, 56)
        XCTAssertLessThanOrEqual(size, 60)
    }

    func testControlBarButtonSizeClampsAndShrinks() {
        XCTAssertEqual(CallControls.buttonSize(forContainerWidth: 800, count: 5), CallControls.maxButtonSize)
        let small = CallControls.buttonSize(forContainerWidth: 320, count: 5)
        let totalSmall = small * 5
            + CallControls.interButtonSpacing * 4
            + CallControls.panelHorizontalPadding * 2
            + CallControls.screenHorizontalInset * 2
        XCTAssertLessThanOrEqual(totalSmall, 320)
        XCTAssertGreaterThanOrEqual(small, CallControls.minButtonSize)
    }

    func testInCallControlBarVoiceExposesThreeSingleLineControls() {
        let items = CallControls.items(
            isMuted: false, isSpeakerOn: false, isCameraOn: true, media: .voice
        )
        XCTAssertEqual(items.map(\.title), ["Mute", "Speaker", "End"])
        XCTAssertEqual(items.last?.isDestructive, true)
    }

    func testControlBarRowFits375WithMarginForVoiceAndVideo() {
        // The one control bar is a single fixed-size row: at
        // 375pt (iPhone 13 mini) the whole row plus screen
        // margins fits without overlap or stretching.
        for media in [CallMedia.voice, CallMedia.video] {
            let items = CallControls.items(
                isMuted: false, isSpeakerOn: false, isCameraOn: true, media: media)
            let width = CallControls.rowWidth(
                forContainerWidth: 375, count: items.count)
            XCTAssertLessThanOrEqual(
                width + CallControls.screenHorizontalInset * 2, 375,
                "\(media) control row must fit 375pt with margin to spare")
            XCTAssertEqual(
                CallControls.buttonSize(forContainerWidth: 375, count: items.count),
                media == .voice ? CallControls.maxButtonSize
                    : CallControls.buttonSize(forContainerWidth: 375, count: items.count))
        }
        XCTAssertEqual(
            CallControls.buttonSize(forContainerWidth: 375, count: 3),
            CallControls.maxButtonSize,
            "voice calls get full-size 60pt buttons")
    }

    func testInCallControlTitlesStayShortInEveryToggleState() {
        for isMuted in [false, true] {
            for isSpeakerOn in [false, true] {
                for isCameraOn in [false, true] {
                    let items = CallControls.items(
                        isMuted: isMuted, isSpeakerOn: isSpeakerOn,
                        isCameraOn: isCameraOn, media: .video
                    )
                    XCTAssertEqual(items.map(\.title), ["Mute", "Speaker", "Camera", "Flip", "End"])
                }
            }
        }
        let muted = CallControls.items(isMuted: true, isSpeakerOn: false, isCameraOn: true, media: .video)
        let unmuted = CallControls.items(isMuted: false, isSpeakerOn: false, isCameraOn: true, media: .video)
        XCTAssertNotEqual(muted.first?.systemImage, unmuted.first?.systemImage)
    }

    // MARK: Call audio path (session config + mute seam)

    func testCallAudioSessionConfigVoiceIsPlayAndRecordVoiceChat() {
        let config = CallAudioSessionConfig.forCall(video: false)
        XCTAssertEqual(config.category, .playAndRecord)
        XCTAssertEqual(config.mode, .voiceChat)
        XCTAssertTrue(config.options.contains(.allowBluetooth))
        XCTAssertFalse(config.options.contains(.defaultToSpeaker))
    }

    func testCallAudioSessionConfigVideoIsVideoChatAndDefaultsToSpeaker() {
        let config = CallAudioSessionConfig.forCall(video: true)
        XCTAssertEqual(config.category, .playAndRecord)
        XCTAssertEqual(config.mode, .videoChat)
        XCTAssertTrue(config.options.contains(.allowBluetooth))
        XCTAssertTrue(config.options.contains(.defaultToSpeaker))
    }

    func testMuteStateStartsUnmutedAndToggleFlipsTrackEnabled() {
        var state = CallMuteState()
        XCTAssertFalse(state.isMuted)
        XCTAssertTrue(state.trackEnabled)
        state.toggle()
        XCTAssertTrue(state.isMuted)
        XCTAssertFalse(state.trackEnabled)
        state.toggle()
        XCTAssertFalse(state.isMuted)
        XCTAssertTrue(state.trackEnabled)
        state.setMuted(true)
        XCTAssertFalse(state.trackEnabled)
        state.setMuted(false)
        XCTAssertTrue(state.trackEnabled)
    }

    func testCallEngineMuteToggleFlipsMutedState() {
        let engine = CallEngine()
        XCTAssertFalse(engine.isMuted)
        engine.setMuted(true)
        XCTAssertTrue(engine.isMuted)
        engine.setMuted(false)
        XCTAssertFalse(engine.isMuted)
    }

    // MARK: One incoming call, one ring, clean state between calls

    private func invite(idByte: UInt8, createdAt: UInt64) -> NodeCallSignal {
        NodeCallSignal(
            call_id: twFill(idByte, 16).twHex, kind: "invite",
            from_member_pubkey: twFill(0x61, 32).twHex,
            from_device_pubkey: twFill(0x62, 32).twHex,
            media_fingerprint: Self.fingerprint, payload: audioSDP,
            created_at: createdAt
        )
    }

    private func followUpSignal(idByte: UInt8, kind: String, createdAt: UInt64) -> NodeCallSignal {
        NodeCallSignal(
            call_id: twFill(idByte, 16).twHex, kind: kind,
            from_member_pubkey: twFill(0x61, 32).twHex,
            from_device_pubkey: twFill(0x62, 32).twHex,
            created_at: createdAt
        )
    }

    @MainActor
    func testSecondCallFromSameCallerRingsFreshAfterFirstAnsweredAndEnded() async throws {
        // Regression: the first call is answered and ends; a
        // second call from the SAME caller (new call id) must
        // ring as a fresh call — nothing from the finished call
        // (CallKit binding, answered record, pending invite) may
        // mark it already handled or busy-decline it.
        let capture = CallCapture()
        let model = await enrolledCallModel(capture: capture)
        let now = UInt64(Date().timeIntervalSince1970)
        await model.calls.handleCallSignal(invite(idByte: 0x51, createdAt: now))
        guard case .incoming(let ringingA, _, _) = model.calls.callPhase else {
            return XCTFail("first call must ring, got \(model.calls.callPhase)")
        }
        XCTAssertEqual(model.voIPPushManager.reportedCallIdHex, ringingA,
                       "the in-app ring and the CallKit binding share one call id")
        // Simulate the answer (WebRTC itself is out of scope
        // here; the phase move is what the answer produces).
        model.calls.callPhase = .inCall(
            callId: ringingA, partnerHex: twFill(0x61, 32).twHex, media: .voice)
        XCTAssertTrue(model.voIPPushManager.markAnswered(callId: ringingA, via: .app))
        await model.calls.handleCallSignal(followUpSignal(idByte: 0x51, kind: "end", createdAt: now))
        XCTAssertEqual(model.calls.callPhase, .idle)
        XCTAssertNil(model.voIPPushManager.reportedCallIdHex,
                     "the finished call's CallKit binding must be cleared")
        XCTAssertNil(model.voIPPushManager.answeredCallIdHex,
                     "the finished call's answered record must be cleared")
        let sentBefore = capture.submitBodies.count
        await model.calls.handleCallSignal(invite(idByte: 0x52, createdAt: now))
        guard case .incoming(let ringingB, _, _) = model.calls.callPhase else {
            return XCTFail("second call must ring as a fresh call, got \(model.calls.callPhase)")
        }
        XCTAssertNotEqual(ringingB, ringingA)
        XCTAssertEqual(model.voIPPushManager.reportedCallIdHex, ringingB)
        let newRecords = try capture.submitBodies.dropFirst(sentBefore)
            .map { try Calls.signal(inEnvelopeBytes: $0) }
        XCTAssertFalse(
            newRecords.contains { $0.kind == "decline" },
            "the fresh second call must not be treated as already handled")
    }

    @MainActor
    func testCallKitAnswerAfterAppAnswerKeepsTheConnectingCall() async {
        // Answering via one path marks the other answered: the
        // CallKit answer that merely confirms an in-app answer
        // must not answer twice or drop the connecting call.
        let capture = CallCapture()
        let model = await enrolledCallModel(capture: capture)
        let now = UInt64(Date().timeIntervalSince1970)
        await model.calls.handleCallSignal(invite(idByte: 0x51, createdAt: now))
        guard case .incoming(let callId, _, _) = model.calls.callPhase else {
            return XCTFail("expected incoming, got \(model.calls.callPhase)")
        }
        model.calls.callPhase = .connecting(
            callId: callId, partnerHex: twFill(0x61, 32).twHex, media: .voice)
        XCTAssertTrue(model.voIPPushManager.markAnswered(callId: callId, via: .app))
        XCTAssertFalse(model.voIPPushManager.markAnswered(callId: callId, via: .callKit),
                       "answering via CallKit after the app must be a sync, not a second answer")
        let sentBefore = capture.submitBodies.count
        // The phone routes CallKit to the family with the call.
        let phone = PhoneModel(first: model)
        defer { withExtendedLifetime(phone) {} }
        model.voIPPushManager.onAnswer?(callId)
        try? await Task.sleep(nanoseconds: 100_000_000)
        guard case .connecting = model.calls.callPhase else {
            return XCTFail("the connecting call must survive the CallKit echo, got \(model.calls.callPhase)")
        }
        XCTAssertEqual(capture.submitBodies.count, sentBefore,
                       "the CallKit echo must not send any signal")
    }

    @MainActor
    func testDeclineViaCallKitDeclinesForBothPresentations() async throws {
        // Declining on the CallKit side declines the one call
        // for the in-app side too, and clears every record.
        let capture = CallCapture()
        let model = await enrolledCallModel(capture: capture)
        let now = UInt64(Date().timeIntervalSince1970)
        await model.calls.handleCallSignal(invite(idByte: 0x51, createdAt: now))
        guard case .incoming(let callId, _, _) = model.calls.callPhase else {
            return XCTFail("expected incoming, got \(model.calls.callPhase)")
        }
        XCTAssertEqual(model.voIPPushManager.reportedCallIdHex, callId)
        // The phone routes CallKit to the family with the call.
        let phone = PhoneModel(first: model)
        defer { withExtendedLifetime(phone) {} }
        model.voIPPushManager.onEnd?(callId)
        // The decline is sent first, however long that takes here.
        for _ in 0..<500 where model.calls.callPhase != .idle {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(model.calls.callPhase, .idle)
        XCTAssertNil(model.voIPPushManager.reportedCallIdHex)
        let records = try capture.submitBodies.map { try Calls.signal(inEnvelopeBytes: $0) }
        XCTAssertEqual(records.last?.kind, "decline")
        XCTAssertEqual(records.last?.callId, twFill(0x51, 16))
        // And the next call from the same caller rings fresh.
        await model.calls.handleCallSignal(invite(idByte: 0x52, createdAt: now))
        guard case .incoming = model.calls.callPhase else {
            return XCTFail("the next call must ring after a CallKit decline, got \(model.calls.callPhase)")
        }
    }

    // MARK: Double answer / double call (in-app answer regression)

    /// A real WebRTC offer as the invite payload: the minimal
    /// hand-written SDP in this file rings fine (media is only
    /// validated on answer), but a peer connection refuses it as
    /// a remote offer, so answer-path tests need a genuine offer.
    @MainActor
    private func realOfferInvite(createdAt: UInt64) async throws -> NodeCallSignal {
        let offerEngine = CallEngine()
        offerEngine.prepare(wantsVideo: false, iceServers: [])
        let offer = try await offerEngine.makeOffer()
        offerEngine.close()
        // A real call with no sound flowing. Answering one with sound
        // starts the simulator's audio unit, and when its audio service
        // hangs (AURemoteIO RPC timeout) that aborts the whole run.
        let silent = offer.sdp.replacingOccurrences(of: "a=sendrecv", with: "a=inactive")
        XCTAssertNotEqual(silent, offer.sdp)
        return NodeCallSignal(
            call_id: twFill(0x51, 16).twHex, kind: "invite",
            from_member_pubkey: twFill(0x61, 32).twHex,
            from_device_pubkey: twFill(0x62, 32).twHex,
            media_fingerprint: offer.fingerprint, payload: silent,
            created_at: createdAt
        )
    }

    @MainActor
    func testDoubleAnswerAttemptPostsExactlyOneAcceptAndCreatesOnePeerConnection() async throws {
        // Regression (live, Dec 10 2026): answering from inside
        // the app took effect only after permission checks and a
        // relay fetch, with the phase still `.incoming` throughout,
        // so a second tap re-entered `answerCall`, built a second
        // peer connection, and posted a second accept with a
        // different SDP session id. Two concurrent answers must
        // now produce exactly one engine and one accept.
        let capture = CallCapture()
        let model = await enrolledCallModel(capture: capture)
        var engineCount = 0
        model.calls.callEngineFactory = { engineCount += 1; return CallEngine() }
        model.mediaPermissionRequester = { _ in true }
        let now = UInt64(Date().timeIntervalSince1970)
        await model.calls.handleCallSignal(try await realOfferInvite(createdAt: now))
        guard case .incoming = model.calls.callPhase else {
            return XCTFail("expected incoming, got \(model.calls.callPhase)")
        }
        let sentBefore = capture.submitBodies.count
        let first = Task { await model.calls.answerCall() }
        let second = Task { await model.calls.answerCall() }
        await first.value
        await second.value
        // A later sequential tap must be a no-op too.
        await model.calls.answerCall()
        let records = try capture.submitBodies.dropFirst(sentBefore)
            .map { try Calls.signal(inEnvelopeBytes: $0) }
        XCTAssertEqual(records.filter { $0.kind == "accept" }.count, 1,
                       "a double answer must post exactly one accept")
        XCTAssertEqual(engineCount, 1,
                       "a double answer must create exactly one peer connection")
        guard case .connecting = model.calls.callPhase else {
            return XCTFail("expected connecting after one answer, got \(model.calls.callPhase)")
        }
        await model.calls.handleCallSignal(NodeCallSignal(
            call_id: twFill(0x51, 16).twHex, kind: "end",
            from_member_pubkey: twFill(0x61, 32).twHex,
            from_device_pubkey: twFill(0x62, 32).twHex, created_at: now
        ))
        XCTAssertEqual(model.calls.callPhase, .idle)
    }

    @MainActor
    func testAppAndCallKitAnswerRacePostsExactlyOneAccept() async throws {
        // The other half of the race: an in-app answer and a
        // CallKit answer for the same call arriving together must
        // still produce one accept and one peer connection,
        // whichever presentation wins.
        let capture = CallCapture()
        let model = await enrolledCallModel(capture: capture)
        var engineCount = 0
        model.calls.callEngineFactory = { engineCount += 1; return CallEngine() }
        model.mediaPermissionRequester = { _ in true }
        let now = UInt64(Date().timeIntervalSince1970)
        await model.calls.handleCallSignal(try await realOfferInvite(createdAt: now))
        guard case .incoming = model.calls.callPhase else {
            return XCTFail("expected incoming, got \(model.calls.callPhase)")
        }
        let sentBefore = capture.submitBodies.count
        let appTap = Task { await model.calls.answerCall(via: .app) }
        let callKitTap = Task { await model.calls.answerCall(via: .callKit) }
        await appTap.value
        await callKitTap.value
        let records = try capture.submitBodies.dropFirst(sentBefore)
            .map { try Calls.signal(inEnvelopeBytes: $0) }
        XCTAssertEqual(records.filter { $0.kind == "accept" }.count, 1,
                       "an app/CallKit answer race must post exactly one accept")
        XCTAssertEqual(engineCount, 1,
                       "an app/CallKit answer race must create exactly one peer connection")
        await model.calls.handleCallSignal(NodeCallSignal(
            call_id: twFill(0x51, 16).twHex, kind: "end",
            from_member_pubkey: twFill(0x61, 32).twHex,
            from_device_pubkey: twFill(0x62, 32).twHex, created_at: now
        ))
        XCTAssertEqual(model.calls.callPhase, .idle)
    }

    // MARK: A call takes you out of the voice lobby

    private func lobbyActions(_ capture: CallCapture) throws -> [String] {
        try capture.submitBodies
            .filter { try Envelope(decoding: $0).header.contentType == TinyWebContentType.lobbyPresence }
            .map { try LobbyRecords.presencePayload(inEnvelopeBytes: $0).action }
    }

    @MainActor
    private func modelInTheLobby(_ capture: CallCapture) async -> AppModel {
        let model = await enrolledCallModel(capture: capture)
        model.mediaPermissionRequester = { _ in true }
        await model.lobby.joinGameRoomLobby()
        XCTAssertTrue(model.lobby.isInGameRoomLobby)
        model.errorMessage = nil
        return model
    }

    /// The leave record goes out beside the call, not before it.
    @MainActor
    private func waitForLeave(_ capture: CallCapture) async throws {
        for _ in 0..<100 {
            if try lobbyActions(capture).contains("leave") { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(try lobbyActions(capture).filter { $0 == "leave" }.count, 1)
    }

    @MainActor
    func testPlacingACallLeavesTheLobby() async throws {
        let capture = CallCapture()
        let model = await modelInTheLobby(capture)
        await model.calls.startCall(partnerHex: twFill(0x61, 32).twHex, media: .voice)
        guard case .outgoing = model.calls.callPhase else {
            return XCTFail("expected outgoing, got \(model.calls.callPhase)")
        }
        XCTAssertFalse(model.lobby.isInGameRoomLobby)
        XCTAssertFalse(LobbyAudioEngine.sessionClaimed)
        XCTAssertNil(model.errorMessage)
        try await waitForLeave(capture)
        model.calls.endCall()
    }

    @MainActor
    func testARingLeavesYouInTheLobbyUntilYouAnswer() async throws {
        let capture = CallCapture()
        let model = await modelInTheLobby(capture)
        // An offer WebRTC refuses, so this proves only that answering
        // leaves the lobby. A real answer here hung in the simulator's
        // audio service on 2 of 4 CI runs (AURemoteIO RPC timeout), cause
        // not proven: lobby to live call audio needs checking on a phone.
        await model.calls.handleCallSignal(
            invite(idByte: 0x51, createdAt: UInt64(Date().timeIntervalSince1970)))
        guard case .incoming = model.calls.callPhase else {
            return XCTFail("expected incoming, got \(model.calls.callPhase)")
        }
        XCTAssertTrue(model.lobby.isInGameRoomLobby)
        await model.calls.answerCall()
        XCTAssertEqual(model.errorMessage?.hasPrefix("Could not answer the call."), true)
        XCTAssertFalse(model.lobby.isInGameRoomLobby)
        XCTAssertFalse(LobbyAudioEngine.sessionClaimed)
        try await waitForLeave(capture)
        model.calls.endCall()
    }

    /// CallKit turns audio on once the answer is accepted, so the lobby
    /// has to be out before `fulfill`, not when the app gets to it.
    @MainActor
    func testACallKitAnswerReleasesTheLobbyBeforeItIsAccepted() async throws {
        let capture = CallCapture()
        let model = await modelInTheLobby(capture)
        let phone = PhoneModel(first: model)
        phone.voIPPushManager.onWillAnswer?()
        XCTAssertFalse(model.lobby.isInGameRoomLobby)
        XCTAssertFalse(LobbyAudioEngine.sessionClaimed)

        let source = try String(
            contentsOf: URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("TinyWeb/Calls/PushWake.swift"), encoding: .utf8)
        let answer = try XCTUnwrap(source.range(of: "perform action: CXAnswerCallAction"))
        let rest = source[answer.upperBound...]
        let letGo = try XCTUnwrap(rest.range(of: "onWillAnswer?()"))
        let accept = try XCTUnwrap(rest.range(of: "action.fulfill()"))
        XCTAssertLessThan(letGo.lowerBound, accept.lowerBound)
    }

    @MainActor
    func testDoubleStartCallPostsExactlyOneInviteAndCreatesOnePeerConnection() async throws {
        // Mirror risk on the calling side: `startCall` also used
        // to stay in its entry phase (`.idle`) across permission
        // and device lookups, so a double-tap posted two invites
        // under two call ids. Two concurrent starts must now
        // produce one invite (one device) and one engine.
        let capture = CallCapture()
        let model = await enrolledCallModel(capture: capture)
        var engineCount = 0
        model.calls.callEngineFactory = { engineCount += 1; return CallEngine() }
        model.mediaPermissionRequester = { _ in true }
        let partner = twFill(0x61, 32).twHex
        let sentBefore = capture.submitBodies.count
        let first = Task { await model.calls.startCall(partnerHex: partner, media: .voice) }
        let second = Task { await model.calls.startCall(partnerHex: partner, media: .voice) }
        await first.value
        await second.value
        let records = try capture.submitBodies.dropFirst(sentBefore)
            .map { try Calls.signal(inEnvelopeBytes: $0) }
        XCTAssertEqual(records.filter { $0.kind == "invite" }.count, 1,
                       "a double-tap on Call must post exactly one invite per device")
        XCTAssertEqual(engineCount, 1,
                       "a double-tap on Call must create exactly one peer connection")
        guard case .outgoing(let callId, _, _) = model.calls.callPhase else {
            return XCTFail("expected outgoing after one start, got \(model.calls.callPhase)")
        }
        let now = UInt64(Date().timeIntervalSince1970)
        await model.calls.handleCallSignal(NodeCallSignal(
            call_id: callId, kind: "end",
            from_member_pubkey: partner,
            from_device_pubkey: twFill(0x62, 32).twHex, created_at: now
        ))
        XCTAssertEqual(model.calls.callPhase, .idle)
    }

    @MainActor
    func testInviteWithMismatchedFingerprintStillRings() async {
        // Ringing must not gate on media: the fingerprint-vs-SDP
        // check runs in answerCall when the call is answered,
        // so an unverifiable invite still rings first.
        let capture = CallCapture()
        let model = await enrolledCallModel(capture: capture)
        let now = UInt64(Date().timeIntervalSince1970)
        var signal = inviteSignal(createdAt: now)
        signal.media_fingerprint = "SHA-256 00:11:22:33:44:55:66:77:88:99:AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99:AA:BB:CC:DD:EE:FF"
        await model.calls.handleCallSignal(signal)
        guard case .incoming = model.calls.callPhase else {
            return XCTFail("expected incoming, got \(model.calls.callPhase)")
        }
        XCTAssertTrue(capture.submitBodies.isEmpty)
    }

    // MARK: Relay fallback (credentials fetch / cache / relay-only ICE)

    func testTurnCredentialsParseListAndSingleStringURLForms() throws {
        let listJSON = #"{"ice_servers":[{"urls":["turn:relay.test:3478","turns:relay.test:5349"],"username":"user1","credential":"secret1"},{"urls":"stun:stun.test:3478"}],"fetched_at":1700000000}"#
        let decoded = try JSONDecoder().decode(TurnCredentialsResponse.self, from: Data(listJSON.utf8))
        XCTAssertEqual(decoded.iceServers.count, 2)
        XCTAssertEqual(decoded.iceServers[0].urls, ["turn:relay.test:3478", "turns:relay.test:5349"])
        XCTAssertEqual(decoded.iceServers[0].username, "user1")
        XCTAssertEqual(decoded.iceServers[1].urls, ["stun:stun.test:3478"])
        XCTAssertNil(decoded.iceServers[1].username)
        XCTAssertEqual(decoded.fetchedAt, 1_700_000_000)
    }

    func testTurnCredentialsClientUsesSignedBoxEndpoint() async throws {
        let (identity, _, _) = try identity()
        var seenPath: String?
        var seenHeaders: [String: String] = [:]
        let client = stubClient { request in
            seenPath = request.url?.path
            seenHeaders = request.allHTTPHeaderFields ?? [:]
            return (200, Data(#"{"ice_servers":[{"urls":"turn:relay.test:3478","username":"u","credential":"c"}],"fetched_at":7}"#.utf8))
        }.withIdentity(identity)
        let reply = try await client.getTurnCredentials()
        XCTAssertEqual(seenPath, "/api/calls/turn-credentials")
        XCTAssertNotNil(seenHeaders["X-Signature"])
        XCTAssertNotNil(seenHeaders["X-User-Pubkey"])
        XCTAssertEqual(reply.iceServers.first?.urls, ["turn:relay.test:3478"])
    }

    func testRelayResolverCachesForAnHourThenRefetches() async {
        var now = Date(timeIntervalSince1970: 1_700_000_000)
        let resolver = TurnCredentialsResolver(now: { now })
        var fetchCount = 0
        let relay = [IceServerConfig(urls: ["turn:relay.test:3478"], username: "u", credential: "c")]
        let first = await resolver.resolve { fetchCount += 1; return relay }
        XCTAssertEqual(first, relay)
        let second = await resolver.resolve { fetchCount += 1; return [] }
        XCTAssertEqual(second, relay)
        XCTAssertEqual(fetchCount, 1, "second call within the hour must use the cache")
        now = now.addingTimeInterval(TurnCredentialsResolver.cacheTTL + 60)
        let third = await resolver.resolve { fetchCount += 1; return relay }
        XCTAssertEqual(third, relay)
        XCTAssertEqual(fetchCount, 2, "an expired cache must refetch")
    }

    func testRelayResolverCachesEmptyOnlyBriefly() async {
        var now = Date(timeIntervalSince1970: 1_700_000_000)
        let resolver = TurnCredentialsResolver(now: { now })
        var fetchCount = 0
        let first = await resolver.resolve { fetchCount += 1; return [] }
        XCTAssertEqual(first, [])
        now = now.addingTimeInterval(TurnCredentialsResolver.emptyCacheTTL + 1)
        let relay = [IceServerConfig(urls: ["turn:relay.test:3478"], username: "u", credential: "c")]
        let second = await resolver.resolve { fetchCount += 1; return relay }
        XCTAssertEqual(second, relay, "an empty result must not be cached for the full hour")
        XCTAssertEqual(fetchCount, 2)
    }

    func testRelayResolverEmptyIceListOnFailureAnd503() async throws {
        struct FetchFailed: Error {}
        let resolver = TurnCredentialsResolver(now: { Date(timeIntervalSince1970: 1_700_000_000) })
        let onThrow = await resolver.resolve { throw FetchFailed() }
        XCTAssertEqual(onThrow, [], "a failed fetch yields no relay servers")
        XCTAssertEqual(CallIceConfiguration.servers(relay: onThrow), [])

        // The client surfaces the box's 503 as a thrown error;
        // the resolver must treat it exactly like any failure.
        let (identity, _, _) = try identity()
        let client503 = stubClient { _ in
            (503, Data(#"{"error":"no relay configured"}"#.utf8))
        }.withIdentity(identity)
        let resolver503 = TurnCredentialsResolver(now: { Date(timeIntervalSince1970: 1_700_000_000) })
        let on503 = await resolver503.resolve {
            try await client503.getTurnCredentials().iceServers
        }
        XCTAssertEqual(on503, [])
        let ice = CallIceConfiguration.servers(relay: on503)
        XCTAssertTrue(ice.isEmpty)
        XCTAssertEqual(CallIceConfiguration.relayCount(in: ice), 0)
    }

    func testIceConfigurationRelayOnly() {
        let relay = [IceServerConfig(urls: ["turn:relay.test:3478"], username: "u", credential: "c")]
        let servers = CallIceConfiguration.servers(relay: relay)
        XCTAssertEqual(servers.count, 1)
        XCTAssertEqual(servers[0], relay[0])
        XCTAssertEqual(CallIceConfiguration.relayCount(in: servers), 1)
        XCTAssertEqual(CallIceConfiguration.servers(relay: []), [])
    }

    func testTurnCredentialsBoxStunIsPrependedToIceList() throws {
        let json = #"{"ice_servers":[{"urls":"turn:relay.test:3478","username":"u","credential":"c"}],"stun_url":"stun:box.test:3478","fetched_at":99}"#
        let decoded = try JSONDecoder().decode(TurnCredentialsResponse.self, from: Data(json.utf8))
        let servers = CallIceConfiguration.servers(from: decoded)
        XCTAssertEqual(servers.count, 2)
        XCTAssertEqual(servers[0].urls, ["stun:box.test:3478"])
        XCTAssertEqual(servers[1].urls, ["turn:relay.test:3478"])
        XCTAssertEqual(CallIceConfiguration.relayCount(in: servers), 1)
    }

    func testCallStatsPostBodyMatchesBoxContract() async throws {
        let (identity, _, _) = try identity()
        var seenPath: String?
        var seenBody: Data?
        let client = stubClient { request in
            seenPath = request.url?.path
            seenBody = request.httpBody
            return (200, Data("ok".utf8))
        }.withIdentity(identity)
        try await client.postCallStats(CallStatsSummary(
            callId: "abc", role: "caller", durationSeconds: 12.5, path: "relayed",
            packetsLostPct: 3.5, jitterMs: 21, rttMs: 88, endedReason: "connection-lost",
            devicePubkey: "dd11"))
        XCTAssertEqual(seenPath, "/api/calls/stats")
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: XCTUnwrap(seenBody)) as? [String: Any])
        XCTAssertEqual(object["call_id"] as? String, "abc")
        XCTAssertEqual(object["role"] as? String, "caller")
        XCTAssertEqual(object["path"] as? String, "relayed")
        XCTAssertEqual(object["ended_reason"] as? String, "connection-lost")
        XCTAssertEqual((object["duration_seconds"] as? NSNumber)?.doubleValue, 12.5)
        XCTAssertEqual((object["packets_lost_pct"] as? NSNumber)?.doubleValue, 3.5)
        XCTAssertEqual((object["jitter_ms"] as? NSNumber)?.doubleValue, 21)
        XCTAssertEqual((object["rtt_ms"] as? NSNumber)?.doubleValue, 88)
        XCTAssertEqual(object["device_pubkey"] as? String, "dd11")
    }

    @MainActor
    func testCallEndPostsExactlyOneStatsSummary() async {
        let capture = CallCapture()
        let model = await enrolledCallModel(capture: capture)
        let now = UInt64(Date().timeIntervalSince1970)
        await model.calls.handleCallSignal(inviteSignal(createdAt: now))
        guard case .incoming = model.calls.callPhase else {
            return XCTFail("expected incoming, got \(model.calls.callPhase)")
        }
        await model.calls.handleCallSignal(NodeCallSignal(
            call_id: twFill(0x51, 16).twHex, kind: "end",
            from_member_pubkey: twFill(0x61, 32).twHex,
            from_device_pubkey: twFill(0x62, 32).twHex, created_at: now
        ))
        XCTAssertEqual(model.calls.callPhase, .idle)
        try? await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(capture.statsPaths, ["/api/calls/stats"])
        XCTAssertEqual(capture.statsBodies.count, 1)
        let object = (try? JSONSerialization.jsonObject(
            with: capture.statsBodies[0])) as? [String: Any]
        XCTAssertEqual(object?["call_id"] as? String, twFill(0x51, 16).twHex)
        XCTAssertEqual(object?["role"] as? String, "callee")
    }

    // MARK: Restart state machine

    func testRestartCallerDisconnectedReconnectingOfferRecovered() {
        var machine = CallRestartStateMachine(isCaller: true)
        XCTAssertEqual(machine.handleDisconnected(), .showReconnecting)
        XCTAssertTrue(machine.isReconnecting)
        XCTAssertEqual(machine.state, .reconnecting)
        XCTAssertEqual(machine.handleReconnectTimeout(), .makeRestartOffer(attempt: 1))
        XCTAssertEqual(machine.attemptCount, 1)
        XCTAssertEqual(machine.handleConnected(), .recovered)
        XCTAssertEqual(machine.state, .stable)
        XCTAssertEqual(machine.attemptCount, 0)
        XCTAssertFalse(machine.isReconnecting)
    }

    func testRestartCallerGivesUpAfterThreeAttempts() {
        var machine = CallRestartStateMachine(isCaller: true)
        XCTAssertEqual(machine.handleDisconnected(), .showReconnecting)
        XCTAssertEqual(machine.handleReconnectTimeout(), .makeRestartOffer(attempt: 1))
        XCTAssertEqual(machine.handleReconnectTimeout(), .makeRestartOffer(attempt: 2))
        XCTAssertEqual(machine.handleReconnectTimeout(), .makeRestartOffer(attempt: 3))
        XCTAssertEqual(machine.handleReconnectTimeout(), .giveUp)
        XCTAssertEqual(machine.state, .gaveUp)
    }

    func testRestartFailedSkipsGraceAndGivesUpAfterThree() {
        var machine = CallRestartStateMachine(isCaller: true)
        XCTAssertEqual(machine.handleFailed(), .makeRestartOffer(attempt: 1))
        XCTAssertEqual(machine.handleFailed(), .makeRestartOffer(attempt: 2))
        XCTAssertEqual(machine.handleFailed(), .makeRestartOffer(attempt: 3))
        XCTAssertEqual(machine.handleFailed(), .giveUp)
        XCTAssertEqual(machine.state, .gaveUp)
    }

    func testRestartCalleeWaitsForOfferAndRecovers() {
        var machine = CallRestartStateMachine(isCaller: false)
        XCTAssertEqual(machine.handleDisconnected(), .showReconnecting)
        XCTAssertEqual(machine.handleReconnectTimeout(), .waitForRestart(attempt: 1))
        XCTAssertEqual(machine.handleRestartOfferReceived(), .none)
        XCTAssertTrue(machine.isReconnecting)
        XCTAssertEqual(machine.handleConnected(), .recovered)
        XCTAssertEqual(machine.state, .stable)
    }

    func testRestartCalleeGivesUpAfterThreeWaits() {
        var machine = CallRestartStateMachine(isCaller: false)
        _ = machine.handleDisconnected()
        XCTAssertEqual(machine.handleReconnectTimeout(), .waitForRestart(attempt: 1))
        XCTAssertEqual(machine.handleReconnectTimeout(), .waitForRestart(attempt: 2))
        XCTAssertEqual(machine.handleReconnectTimeout(), .waitForRestart(attempt: 3))
        XCTAssertEqual(machine.handleReconnectTimeout(), .giveUp)
    }

    func testRestartOfferReceivedWhileStableShowsReconnecting() {
        var machine = CallRestartStateMachine(isCaller: false)
        XCTAssertEqual(machine.handleRestartOfferReceived(), .showReconnecting)
        XCTAssertTrue(machine.isReconnecting)
        XCTAssertEqual(machine.handleConnected(), .recovered)
    }

    // MARK: Opus audio protection

    private var opusSDP: String {
        "v=0\r\no=- 461 2 IN IP4 127.0.0.1\r\ns=-\r\nt=0 0\r\n"
            + "a=fingerprint:\(Self.fingerprint.lowercased())\r\n"
            + "m=audio 9 UDP/TLS/RTP/SAVPF 111 63\r\na=mid:0\r\n"
            + "a=rtpmap:111 opus/48000/2\r\n"
            + "a=fmtp:111 minptime=10;useinbandfec=0\r\n"
            + "a=rtpmap:63 telephone-event/8000\r\n"
            + "m=video 9 UDP/TLS/RTP/SAVPF 96\r\na=mid:1\r\n"
            + "a=rtpmap:96 VP8/90000\r\n"
    }

    func testOpusProtectionForcesFECAndDTXOnExistingFmtp() {
        let out = Calls.applyingOpusAudioProtection(toSDP: opusSDP)
        XCTAssertTrue(out.contains("useinbandfec=1"))
        XCTAssertTrue(out.contains("usedtx=1"))
        XCTAssertFalse(out.contains("useinbandfec=0"))
        XCTAssertTrue(out.contains("minptime=10"), "other fmtp parameters must be kept")
        // The fingerprint binding must survive untouched.
        XCTAssertTrue(Calls.fingerprintMatchesSDP(Self.fingerprint, sdp: out))
        XCTAssertEqual(Calls.fingerprint(fromSDP: out), Calls.fingerprint(fromSDP: opusSDP))
    }

    func testOpusProtectionInsertsFmtpWhenMissing() {
        let sdp = "v=0\r\nm=audio 9 UDP/TLS/RTP/SAVPF 111\r\na=rtpmap:111 opus/48000/2\r\n"
        let out = Calls.applyingOpusAudioProtection(toSDP: sdp)
        XCTAssertTrue(out.contains("a=fmtp:111 useinbandfec=1;usedtx=1"))
    }

    func testOpusProtectionLeavesNonOpusSDPUnchanged() {
        let sdp = "v=0\r\nm=audio 9 UDP/TLS/RTP/SAVPF 0\r\na=rtpmap:0 PCMU/8000\r\n"
        XCTAssertEqual(Calls.applyingOpusAudioProtection(toSDP: sdp), sdp)
        XCTAssertEqual(Calls.applyingOpusAudioProtection(toSDP: audioSDP), audioSDP)
    }

    // MARK: Quality labels + path + stats parsing

    func testQualityThresholdBoundaries() {
        // At the Weak thresholds exactly: still Good.
        XCTAssertEqual(CallQuality.assess(jitterMs: 50, packetsLostPct: 10, rttMs: 150), .good)
        XCTAssertEqual(CallQuality.assess(jitterMs: 0, packetsLostPct: 0, rttMs: 0), .good)
        // Just past any one Weak threshold: Weak.
        XCTAssertEqual(CallQuality.assess(jitterMs: 51, packetsLostPct: 0, rttMs: 0), .weak)
        XCTAssertEqual(CallQuality.assess(jitterMs: 0, packetsLostPct: 11, rttMs: 0), .weak)
        XCTAssertEqual(CallQuality.assess(jitterMs: 0, packetsLostPct: 0, rttMs: 151), .weak)
        // At the Poor thresholds exactly: still Weak.
        XCTAssertEqual(CallQuality.assess(jitterMs: 100, packetsLostPct: 20, rttMs: 300), .weak)
        // Just past any one Poor threshold: Poor.
        XCTAssertEqual(CallQuality.assess(jitterMs: 101, packetsLostPct: 0, rttMs: 0), .poor)
        XCTAssertEqual(CallQuality.assess(jitterMs: 0, packetsLostPct: 21, rttMs: 0), .poor)
        XCTAssertEqual(CallQuality.assess(jitterMs: 0, packetsLostPct: 0, rttMs: 301), .poor)
        XCTAssertEqual(CallQuality.good.label, "Good")
        XCTAssertEqual(CallQuality.weak.label, "Weak")
        XCTAssertEqual(CallQuality.poor.label, "Poor")
    }

    func testPathFromCandidateTypes() {
        XCTAssertEqual(CallPath.fromCandidateType("relay"), .relayed)
        XCTAssertEqual(CallPath.fromCandidateType("host"), .direct)
        XCTAssertEqual(CallPath.fromCandidateType("srflx"), .direct)
        XCTAssertEqual(CallPath.fromCandidateType("prflx"), .direct)
        XCTAssertEqual(CallPath.fromCandidateType(nil), .unknown)
        XCTAssertEqual(CallPath.fromCandidateType("bogus"), .unknown)
        XCTAssertEqual(CallPath.fromPair(localType: "host", remoteType: "relay"), .relayed)
        XCTAssertEqual(CallPath.fromPair(localType: "host", remoteType: "srflx"), .direct)
    }

    func testStatsSnapshotParsesPairJitterLossAndRTT() {
        let entries: [CallStatsSnapshot.Entry] = [
            .init(id: "pair1", type: "candidate-pair", values: [
                "state": "succeeded", "currentRoundTripTime": "0.2",
                "localCandidateId": "local1", "remoteCandidateId": "remote1",
            ]),
            .init(id: "local1", type: "local-candidate", values: ["candidateType": "host"]),
            .init(id: "remote1", type: "remote-candidate", values: ["candidateType": "relay"]),
            .init(id: "in1", type: "inbound-rtp", values: [
                "jitter": "0.06", "packetsLost": "15", "packetsReceived": "85",
            ]),
        ]
        let snapshot = CallStatsSnapshot.from(entries: entries)
        XCTAssertEqual(snapshot?.jitterMs, 60)
        XCTAssertEqual(snapshot?.packetsLostPct, 15)
        XCTAssertEqual(snapshot?.rttMs, 200)
        XCTAssertEqual(snapshot?.path, .relayed)
        XCTAssertEqual(snapshot?.candidateType, "relay")
        XCTAssertEqual(snapshot?.quality, .weak)
        XCTAssertNil(CallStatsSnapshot.from(entries: []))
    }
}

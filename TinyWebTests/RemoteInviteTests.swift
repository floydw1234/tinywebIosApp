import CryptoKit
import XCTest
@testable import TinyWeb

final class RemoteInviteTests: XCTestCase {
    override func setUp() { super.setUp(); SodiumKit.initialize() }

    // Independent vectors computed with python3 hashlib (see REPORT).
    func testWordKeyAndVerifierVectors() throws {
        let invite = try TinyWebHex.decode("000102030405060708090a0b0c0d0e0f")
        let key = RemoteInviteCrypto.wordKey(
            inviteId: invite, normalizedWords: "apple banana cherry")
        XCTAssertEqual(key.twHex,
            "5b66c78d72f400ddd4e95f1deef86a1d12f189a911bda044a1b5e93ca034b732")
        XCTAssertEqual(RemoteInviteCrypto.verifierHash(wordKey: key).twHex,
            "11b8ce271c5cb9b26a5252c10a546289a750cf09667eeb9ed17522f635ba1cc1")
        // Words path must agree with raw path after normalization.
        let viaWords = try RemoteInviteCrypto.wordKey(
            inviteIdHex: "000102030405060708090a0b0c0d0e0f",
            words: [" Apple ", "BANANA", "cherry"])
        XCTAssertEqual(viaWords, key)
    }

    func testFounderDigestVector() throws {
        let invite = try TinyWebHex.decode("000102030405060708090a0b0c0d0e0f")
        let verifier = try TinyWebHex.decode(
            "11b8ce271c5cb9b26a5252c10a546289a750cf09667eeb9ed17522f635ba1cc1")
        let digest = try RemoteInviteCrypto.founderDigest(
            inviteId: invite, role: .user,
            sponsorPubkey: Data(repeating: 0xAA, count: 32),
            kind: .resident, householdId: "household-test",
            expiresAt: 1_700_086_400, verifierHash: verifier)
        XCTAssertEqual(digest.twHex,
            "f98373546827d48cf0f00d31dec5c83f8eb0b0285103cb89b60e87f5bbf8ded7")
        // Role/kind bytes are bound into the digest.
        let other = try RemoteInviteCrypto.founderDigest(
            inviteId: invite, role: .fledgling,
            sponsorPubkey: Data(repeating: 0xAA, count: 32),
            kind: .helper, householdId: "household-test",
            expiresAt: 1_700_086_400, verifierHash: verifier)
        XCTAssertNotEqual(other, digest)
    }

    func testNormalization() {
        XCTAssertEqual(RemoteInviteWords.normalize("  Apple   BANANA \n cherry "),
                       "apple banana cherry")
        XCTAssertEqual(RemoteInviteWords.normalize(words: [" One", "TWO ", " three "]),
                       "one two three")
        XCTAssertEqual(RemoteInviteWords.normalize("Apple, banana,cherry."), "apple banana cherry")
        XCTAssertEqual(RemoteInviteWords.normalize(""), "")
    }

    func testWordListResource() {
        let list = RemoteInviteWords.wordList
        // The same file as Android's, to the byte.
        XCTAssertEqual(
            Digests.sha256(Data((list.joined(separator: "\n") + "\n").utf8)).twHex,
            "b7a35def5f54d75d1dd6fbfd0175b3731ef3755d378727d0b6c0dd2aeacf42c8")
        XCTAssertEqual(Set(list).count, 816)
        for word in list {
            XCTAssertTrue(word.range(of: #"^[a-z]{2,9}$"#, options: .regularExpression) != nil,
                          "bad word: \(word)")
        }
        let picked = RemoteInviteWords.pick(from: list, indices: [0, 1, 2])
        XCTAssertEqual(picked.count, 3)
    }

    func testSealUnsealRoundTripIVPrepended() throws {
        let invite = try TinyWebHex.decode("000102030405060708090a0b0c0d0e0f")
        let key = RemoteInviteCrypto.wordKey(inviteId: invite, normalizedWords: "apple banana cherry")
        let payload = RemoteSealedPayload(
            invite_id: invite.twHex, household_id: "household-test",
            role: "user", membership_kind: "resident",
            sponsor: String(repeating: "a", count: 64),
            issuer: String(repeating: "b", count: 64),
            expires_at: 1_700_086_400, signature: String(repeating: "c", count: 128))
        let iv = Data(repeating: 0x07, count: 12)
        let sealed = try RemoteInviteCrypto.seal(payload: payload, wordKey: key, iv: iv)
        XCTAssertFalse(sealed.contains("="))
        XCTAssertFalse(sealed.contains("+")); XCTAssertFalse(sealed.contains("/"))
        let wire = try XCTUnwrap(RemoteInviteCrypto.base64URLDecode(sealed))
        XCTAssertEqual(Data(wire.prefix(12)), iv, "wire must start with the 12-byte IV")
        XCTAssertGreaterThan(wire.count, 12 + 16)
        let opened = try RemoteInviteCrypto.unseal(sealedPayload: sealed, wordKey: key)
        XCTAssertEqual(opened, payload)
        let wrong = RemoteInviteCrypto.wordKey(inviteId: invite, normalizedWords: "wrong words here")
        XCTAssertThrowsError(try RemoteInviteCrypto.unseal(sealedPayload: sealed, wordKey: wrong)) {
            XCTAssertEqual($0 as? RemoteInviteError, .unsealFailed)
        }
    }

    func testLinkBuildParse() throws {
        let id = "000102030405060708090a0b0c0d0e0f"
        let link = RemoteInviteLinkCodec.buildLink(nodeBase: "https://box.example/", inviteId: id)
        XCTAssertEqual(link, "https://box.example/join#\(id)")
        let box = RemoteInviteLink(nodeBase: "https://box.example", inviteId: id)
        XCTAssertEqual(box.boxName, "box.example")
        for same in [
            link, "  \(link)\n", link.uppercased().replacingOccurrences(of: "HTTPS://BOX.EXAMPLE/JOIN", with: "https://box.example/join"),
            "https://box.example/join/#\(id)", "https://box.example/join?utm=x#\(id)",
            "tinyweb://join?box=https%3A%2F%2Fbox.example&invite=\(id)",
            "tinyweb://join?box=https://box.example/&invite=\(id)",
            // From an app before this one.
            "https://box.example#/remote/\(id)/abc_DEF-123",
        ] { XCTAssertEqual(try RemoteInviteLinkCodec.parse(same), box, same) }
        // A family hosted under a name on someone's box.
        XCTAssertEqual(
            try RemoteInviteLinkCodec.parse("https://box.example/d/smiths/join#\(id)").nodeBase,
            "https://box.example/d/smiths")
        for bad in [
            "", "https://example.com/hello", "https://box.example/join", "https://box.example/join#nothex",
            "https://box.example/other#\(id)", "http://box.example/join#\(id)",
            "https://home.tinyweb.win@evil.example/join#\(id)",
            "tinyweb://join?box=http%3A%2F%2Fbox.example&invite=\(id)",
            "tinyweb://join?box=https%3A%2F%2Fgood.example%40evil.example&invite=\(id)",
            "tinyweb://join?invite=\(id)", "tinyweb://other?box=https%3A%2F%2Fbox.example&invite=\(id)",
            "https://box.example#/remote/nothex/abc",
        ] { XCTAssertThrowsError(try RemoteInviteLinkCodec.parse(bad), bad) }
    }

    // MARK: Client wire (mock transport, same style as other tests)

    private func stubClient(
        handler: @escaping (URLRequest) -> (status: Int, body: Data)
    ) -> TinyWebClient {
        TinyWebClient(
            configuration: TinyWebClientConfiguration(
                baseURL: URL(string: "https://node.test/api")!, apiKey: "unit-test-key"),
            transport: { request in
                let reply = stubTurn.withLock { handler(request) }
                return (reply.body, HTTPURLResponse(
                    url: request.url!, statusCode: reply.status,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"])!)
            },
            now: { Date(timeIntervalSince1970: 1_700_000_000) })
    }

    func testRemoteAddAndStatusRequests() async throws {
        var seen: [(String, String, Data?)] = []
        let client = stubClient { request in
            seen.append((request.httpMethod ?? "", request.url?.path ?? "", request.httpBody))
            if request.url?.path.hasSuffix("/family/remote-add") == true {
                return (200, Data(#"{"enabled":true}"#.utf8))
            }
            return (200, Data(#"{"invite_id":"000102030405060708090a0b0c0d0e0f","role":"user","membership_kind":"resident","expires_at":1700086400,"failed_attempts":2,"failed_attempts_max":5}"#.utf8))
        }
        // Signed endpoints need an identity.
        let identity = TinyWebIdentity(
            member: try SodiumKit.generateSignKeyPair(),
            device: try SodiumKit.generateSignKeyPair())
        let signed = client.withIdentity(identity)
        let state = try await signed.getRemoteAdd()
        XCTAssertTrue(state.enabled)
        let status = try await signed.getRemoteInviteStatus()
        XCTAssertEqual(status.failed_attempts, 2)
        XCTAssertEqual(status.failed_attempts_max, 5)
        XCTAssertEqual(status.invite_id, "000102030405060708090a0b0c0d0e0f")
        XCTAssertTrue(seen.allSatisfy { $0.0 == "GET" })
    }

    func testRedeemRequestIsUnsigned() async throws {
        var captured: URLRequest?
        let client = stubClient { request in
            captured = request
            return (200, Data(#"{"status":"ok","role":"user","membership_kind":"resident","household_id":"h1"}"#.utf8))
        }
        let result = try await client.remoteRedeem(
            inviteId: "000102030405060708090a0b0c0d0e0f", wordKeyHex: "ab",
            memberPubkey: "cd", devicePubkey: "ef",
            displayName: "Alex", deviceCertHex: "1234")
        XCTAssertEqual(result.household_id, "h1")
        XCTAssertEqual(result.role, "user")
        let body = try XCTUnwrap(captured?.httpBody)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(json["invite_id"] as? String, "000102030405060708090a0b0c0d0e0f")
        XCTAssertEqual(json["display_name"] as? String, "Alex")
        XCTAssertNotNil(json["device_cert"])
        XCTAssertNil(captured?.value(forHTTPHeaderField: "X-Signature"),
                     "redeem must be unauthenticated")
    }

    func testRemoteAddPutAndInviteIssueAndCancelRequests() async throws {
        var seen: [(String, String, Data?)] = []
        let client = stubClient { request in
            seen.append((request.httpMethod ?? "", request.url?.path ?? "", request.httpBody))
            return (200, Data(#"{"ok":true}"#.utf8))
        }
        let identity = TinyWebIdentity(
            member: try SodiumKit.generateSignKeyPair(),
            device: try SodiumKit.generateSignKeyPair())
        let signed = client.withIdentity(identity)
        try await signed.setRemoteAdd(enabled: true)
        let body = RemoteInviteIssueBody(
            invite_id: "000102030405060708090a0b0c0d0e0f", role: "user",
            membership_kind: "resident", expires_at: 1_700_086_400,
            signature: "aa", household_id: "h1", verifier_hash: "bb",
            sealed_payload: "cc")
        try await signed.issueRemoteInvite(body)
        try await signed.cancelRemoteInvite(inviteId: "000102030405060708090a0b0c0d0e0f")
        XCTAssertEqual(seen.count, 3)
        XCTAssertEqual(seen[0].0, "PUT")
        XCTAssertTrue(seen[0].1.hasSuffix("/family/remote-add"))
        let putJSON = try XCTUnwrap(JSONSerialization.jsonObject(
            with: XCTUnwrap(seen[0].2)) as? [String: Any])
        XCTAssertEqual(putJSON["enabled"] as? Bool, true)
        XCTAssertEqual(seen[1].0, "POST")
        XCTAssertTrue(seen[1].1.hasSuffix("/enroll/remote-invite"))
        let issueJSON = try XCTUnwrap(JSONSerialization.jsonObject(
            with: XCTUnwrap(seen[1].2)) as? [String: Any])
        XCTAssertEqual(issueJSON["invite_id"] as? String, "000102030405060708090a0b0c0d0e0f")
        XCTAssertEqual(issueJSON["role"] as? String, "user")
        XCTAssertEqual(issueJSON["membership_kind"] as? String, "resident")
        XCTAssertEqual(issueJSON["household_id"] as? String, "h1")
        XCTAssertEqual(issueJSON["verifier_hash"] as? String, "bb")
        XCTAssertEqual(issueJSON["sealed_payload"] as? String, "cc")
        XCTAssertNotNil(issueJSON["expires_at"])
        XCTAssertNotNil(issueJSON["signature"])
        XCTAssertEqual(seen[2].0, "POST")
        XCTAssertTrue(seen[2].1.hasSuffix("/enroll/remote-invite/cancel"))
        let cancelJSON = try XCTUnwrap(JSONSerialization.jsonObject(
            with: XCTUnwrap(seen[2].2)) as? [String: Any])
        XCTAssertEqual(cancelJSON["invite_id"] as? String, "000102030405060708090a0b0c0d0e0f")
        XCTAssertEqual(cancelJSON.count, 1)
    }

    func testIssueBodyEncodingOmitsSponsorForNonFledgling() throws {
        let body = RemoteInviteIssueBody(
            invite_id: "00", role: "user", membership_kind: "resident",
            expires_at: 1, signature: "aa", household_id: "h",
            verifier_hash: "bb", sealed_payload: "cc")
        let data = try JSONEncoder().encode(body)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNil(json["fledgling_sponsor_member_pubkey"])
        XCTAssertEqual(json["sealed_payload"] as? String, "cc")
    }
}

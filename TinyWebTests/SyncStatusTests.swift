import XCTest
@testable import TinyWeb

/// Box sync: `GET /sync/status` JSON decoding and plain-language
/// formatting for the Utility Room card.
final class SyncStatusTests: XCTestCase {

    override func setUp() {
        super.setUp()
        SodiumKit.initialize()
    }

    private func json(_ string: String) -> Data { Data(string.utf8) }

  // MARK: Decoding

    func testDecodeEmptyPeers() throws {
        let status = try JSONDecoder().decode(
            SyncStatus.self,
            from: json(#"{"own_records":42,"own_blobs":7,"peers":[]}"#)
        )
        XCTAssertEqual(status.own_records, 42)
        XCTAssertEqual(status.own_blobs, 7)
        XCTAssertTrue(status.peers.isEmpty)
    }

    func testDecodePeerInSync() throws {
        let status = try JSONDecoder().decode(
            SyncStatus.self,
            from: json(#"""
            {"own_records":1,"own_blobs":0,"peers":[{
                "hostname":"box-b.example","api_port":8443,"trusted":true,
                "last_round_unix":1700000000,"in_sync":true,
                "pulled":null,"refused":null,"blobs":null,"blobs_refused":null,
                "error":null
            }]}
            """#)
        )
        XCTAssertEqual(status.peers.count, 1)
        let peer = status.peers[0]
        XCTAssertEqual(peer.hostname, "box-b.example")
        XCTAssertTrue(peer.trusted)
        XCTAssertEqual(peer.last_round_unix, 1_700_000_000)
        XCTAssertEqual(peer.in_sync, true)
    }

    func testDecodePeerWithError() throws {
        let status = try JSONDecoder().decode(
            SyncStatus.self,
            from: json(#"""
            {"own_records":0,"own_blobs":0,"peers":[{
                "hostname":"other.local","api_port":443,"trusted":false,
                "last_round_unix":null,"in_sync":false,
                "pulled":5,"refused":2,"blobs":0,"blobs_refused":null,
                "error":"TLS handshake failed"
            }]}
            """#)
        )
        XCTAssertEqual(status.peers[0].error, "TLS handshake failed")
        XCTAssertFalse(status.peers[0].trusted)
    }

    func testGetSyncStatusViaStubClient() async throws {
        let identity = TinyWebIdentity(
            member: try SodiumKit.signKeyPair(seed: Data(repeating: 0xA1, count: 32)),
            device: try SodiumKit.signKeyPair(seed: Data(repeating: 0xA2, count: 32))
        )
        let client = TinyWebClient(
            configuration: TinyWebClientConfiguration(
                baseURL: URL(string: "https://node.test/api")!,
                apiKey: "unit-test-key"
            ),
            identity: identity,
            transport: { request in
                let path = request.url?.path ?? ""
                XCTAssertTrue(path.hasSuffix("/sync/status"))
                let body = Data(#"{"own_records":3,"own_blobs":1,"peers":[]}"#.utf8)
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"]
                )!
                return (body, response)
            },
            now: { Date(timeIntervalSince1970: 1_700_000_000) }
        )
        let status = try await client.getSyncStatus()
        XCTAssertEqual(status.own_records, 3)
        XCTAssertTrue(status.peers.isEmpty)
    }

    // MARK: Formatting

    func testOwnBoxLine() {
        XCTAssertEqual(
            BoxSyncFormatting.ownBoxLine(records: 10, blobs: 2),
            "This box holds 10 records and 2 photos and files"
        )
    }

    func testPeerStateInSync() {
        let peer = SyncPeerStatus(
            hostname: "x", api_port: 1, trusted: true,
            last_round_unix: nil, in_sync: true,
            pulled: 99, refused: 1, blobs: 3, blobs_refused: nil,
            error: "ignored"
        )
        XCTAssertEqual(BoxSyncFormatting.peerStateLine(peer), "In sync")
    }

    func testPeerStateError() {
        let peer = SyncPeerStatus(
            hostname: "x", api_port: 1, trusted: false,
            last_round_unix: nil, in_sync: false,
            pulled: nil, refused: nil, blobs: nil, blobs_refused: nil,
            error: "Connection reset"
        )
        XCTAssertEqual(BoxSyncFormatting.peerStateLine(peer), "Connection reset")
    }

    func testPeerStateCountsWithBlobs() {
        let peer = SyncPeerStatus(
            hostname: "x", api_port: 1, trusted: true,
            last_round_unix: nil, in_sync: nil,
            pulled: 12, refused: 1, blobs: 3, blobs_refused: 0,
            error: nil
        )
        XCTAssertEqual(
            BoxSyncFormatting.peerStateLine(peer),
            "Pulled 12 · Refused 1 · 3 photos/files"
        )
    }

    func testPeerStateSkipsZeroBlobs() {
        let peer = SyncPeerStatus(
            hostname: "x", api_port: 1, trusted: true,
            last_round_unix: nil, in_sync: false,
            pulled: 4, refused: 0, blobs: nil, blobs_refused: nil,
            error: nil
        )
        XCTAssertEqual(BoxSyncFormatting.peerStateLine(peer), "Pulled 4 · Refused 0")
    }
}
import XCTest
import CryptoKit
@testable import TinyWeb

/// Watch (content type 167): TWPROG digest byte-for-byte,
/// record bytes, envelope contract, grouping, continue-watching,
/// watched threshold, and client fetch/token contract tests
/// with stub transport only — no live node.
final class WatchTests: XCTestCase {

    override func setUp() {
        super.setUp()
        SodiumKit.initialize()
    }

    private func identity() throws -> (identity: TinyWebIdentity, member: TWSignKeyPair, device: TWSignKeyPair) {
        let member = try SodiumKit.signKeyPair(seed: twFill(0x71, 32))
        let device = try SodiumKit.signKeyPair(seed: twFill(0x72, 32))
        return (TinyWebIdentity(member: member, device: device), member, device)
    }

    private func item(
        id: String, title: String, kind: String,
        show: String = "", season: Int = 0, episode: Int = 0,
        runtime: UInt64 = 3600
    ) -> NodeWatchItem {
        NodeWatchItem(
            item_id: id, title: title, kind: kind,
            show_title: show, season: season, episode: episode,
            runtime_seconds: runtime, media_blob_id: "aa",
            poster_blob_id: "", format: "mp4"
        )
    }

    private func progress(_ id: String, pos: UInt64, watched: Bool, updated: UInt64 = 100) -> NodeWatchProgress {
        NodeWatchProgress(item_id: id, member_pubkey: "me", position_seconds: pos, watched: watched, updated_at: updated)
    }

    // MARK: Digest (byte-for-byte against the spec)

    func testWatchProgressDigestHandComputed() throws {
        let itemId = twFill(0x11, 16)
        let member = twFill(0x61, 32)
        let device = twFill(0x62, 32)
        var input = Data("TWPROG".utf8)
        input.append(0)
        input.append(itemId)
        var pos = UInt64(1234).littleEndian
        input.append(Data(bytes: &pos, count: 8))
        input.append(Data([0]))
        var ts = UInt64(1_700_000_000).littleEndian
        input.append(Data(bytes: &ts, count: 8))
        input.append(member)
        input.append(device)
        let expected = Data(SHA256.hash(data: input))
        XCTAssertEqual(
            try Digests.watchProgressDigest(
                itemId: itemId, positionSeconds: 1234, watched: false,
                updatedAt: 1_700_000_000, actorMemberPubkey: member,
                actorDevicePubkey: device),
            expected
        )
        // watched flips exactly its one byte.
        var watchedInput = input
        // "TWPROG\0" (7) + item (16) + pos (8) = offset 31
        watchedInput[31] = 1
        XCTAssertEqual(
            try Digests.watchProgressDigest(
                itemId: itemId, positionSeconds: 1234, watched: true,
                updatedAt: 1_700_000_000, actorMemberPubkey: member,
                actorDevicePubkey: device),
            Data(SHA256.hash(data: watchedInput))
        )
    }

    // MARK: Record bytes + round-trip

    func testWatchProgressRecordBytesAndRoundTrip() throws {
        let record = WatchProgress(
            itemId: twFill(0x11, 16), positionSeconds: 300, watched: true,
            updatedAt: 1_700_000_000,
            actorMemberPubkey: twFill(0x21, 32), actorDevicePubkey: twFill(0x22, 32),
            signature: twFill(0x23, 64)
        )
        XCTAssertEqual(try WatchProgress(decoding: record.encoded()), record)
        // Field 1 tag 0x0A + len 16; signature field 7 present.
        let bytes = record.encoded()
        XCTAssertEqual(bytes[0], 0x0A)
        XCTAssertEqual(bytes[1], 16)
        // Unwatched/zero record elides bool and zeros except ids/keys.
        let empty = WatchProgress(itemId: twFill(0x11, 16), actorMemberPubkey: twFill(0x21, 32), actorDevicePubkey: twFill(0x22, 32))
        XCTAssertEqual(try WatchProgress(decoding: empty.encoded()), empty)
    }

    // MARK: Envelope contract

    func testWatchProgressEnvelopeContract() throws {
        let (identity, member, device) = try identity()
        let itemId = twFill(0x33, 16)
        let bytes = try Watch.buildProgressEnvelope(
            itemId: itemId, positionSeconds: 600, watched: false,
            identity: identity, now: 1_700_000_500
        )
        let envelope = try Envelope(decoding: bytes)
        XCTAssertEqual(envelope.header.contentType, 167)
        XCTAssertEqual(envelope.header.contentType, TinyWebContentType.watchProgress)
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

        let record = try Watch.progress(inEnvelopeBytes: bytes)
        XCTAssertEqual(record.itemId, itemId)
        XCTAssertEqual(record.positionSeconds, 600)
        XCTAssertFalse(record.watched)
        XCTAssertEqual(record.updatedAt, 1_700_000_500)
        XCTAssertEqual(record.actorMemberPubkey, member.publicKey)
        XCTAssertEqual(record.actorDevicePubkey, device.publicKey)
        XCTAssertTrue(SodiumKit.verifyDetached(
            signature: record.signature, message: try Digests.watchProgressDigest(progress: record), publicKey: device.publicKey
        ))
    }

    func testBuildProgressEnvelopeFromHex() throws {
        let (identity, _, _) = try identity()
        let hex = twFill(0x44, 16).twHex
        let bytes = try Watch.buildProgressEnvelope(itemIdHex: hex, positionSeconds: 1, watched: true, identity: identity, now: 42)
        let record = try Watch.progress(inEnvelopeBytes: bytes)
        XCTAssertEqual(record.itemId.twHex, hex)
        XCTAssertTrue(record.watched)
    }

    // MARK: Grouping

    func testGroupingMoviesVsEpisodesByShowAndSeason() {
        let items = [
            item(id: "m2", title: "Zebra Movie", kind: "movie"),
            item(id: "m1", title: "Apple Movie", kind: "movie"),
            item(id: "e3", title: "Third", kind: "episode", show: "Beta Show", season: 2, episode: 1),
            item(id: "e2", title: "Second", kind: "episode", show: "Beta Show", season: 1, episode: 2),
            item(id: "e1", title: "First", kind: "episode", show: "Beta Show", season: 1, episode: 1),
            item(id: "e4", title: "Pilot", kind: "episode", show: "Alpha Show", season: 1, episode: 1),
        ]
        XCTAssertEqual(Watch.movies(items: items).map(\.item_id), ["m1", "m2"])
        let shows = Watch.shows(items: items)
        XCTAssertEqual(shows.map(\.showTitle), ["Alpha Show", "Beta Show"])
        XCTAssertEqual(shows[1].seasons.map(\.season), [1, 2])
        XCTAssertEqual(shows[1].seasons[0].episodes.map(\.item_id), ["e1", "e2"])
        XCTAssertEqual(shows[1].seasons[1].episodes.map(\.item_id), ["e3"])
        XCTAssertTrue(Watch.movies(items: []).isEmpty)
        XCTAssertTrue(Watch.shows(items: []).isEmpty)
    }

    // MARK: Continue watching

    func testContinueWatchingExcludesWatchedAndZeroPosition() {
        let items = [
            item(id: "a", title: "A", kind: "movie"),
            item(id: "b", title: "B", kind: "movie"),
            item(id: "c", title: "C", kind: "movie"),
            item(id: "d", title: "D", kind: "movie"),
        ]
        let rows = [
            progress("a", pos: 100, watched: false, updated: 200),
            progress("b", pos: 100, watched: true, updated: 300),
            progress("c", pos: 0, watched: false, updated: 400),
            // d has no progress row
            progress("zz", pos: 50, watched: false, updated: 500),
        ]
        let result = Watch.continueWatching(items: items, progress: rows)
        XCTAssertEqual(result.map(\.item.item_id), ["a"])
        XCTAssertEqual(result.first?.progress.position_seconds, 100)
    }

    func testContinueWatchingMostRecentFirst() {
        let items = [
            item(id: "a", title: "A", kind: "movie"),
            item(id: "b", title: "B", kind: "movie"),
        ]
        let rows = [
            progress("a", pos: 10, watched: false, updated: 100),
            progress("b", pos: 10, watched: false, updated: 300),
        ]
        XCTAssertEqual(Watch.continueWatching(items: items, progress: rows).map(\.item.item_id), ["b", "a"])
    }

    func testProgressFractionAndWatchedThreshold() {
        let movie = item(id: "a", title: "A", kind: "movie", runtime: 1000)
        XCTAssertEqual(Watch.progressFraction(item: movie, progress: progress("a", pos: 250, watched: false)), 0.25)
        XCTAssertEqual(Watch.progressFraction(item: movie, progress: nil), 0)
        XCTAssertEqual(Watch.progressFraction(item: item(id: "a", title: "A", kind: "movie", runtime: 0), progress: progress("a", pos: 250, watched: false)), 0)
        XCTAssertFalse(Watch.isWatched(positionSeconds: 899, runtimeSeconds: 1000))
        XCTAssertTrue(Watch.isWatched(positionSeconds: 900, runtimeSeconds: 1000))
        XCTAssertTrue(Watch.isWatched(positionSeconds: 1000, runtimeSeconds: 1000))
        // Runtime unknown: fall back to player duration.
        XCTAssertTrue(Watch.isWatched(positionSeconds: 900, runtimeSeconds: 0, playerDurationSeconds: 1000))
        XCTAssertFalse(Watch.isWatched(positionSeconds: 100, runtimeSeconds: 0, playerDurationSeconds: 1000))
        XCTAssertFalse(Watch.isWatched(positionSeconds: 100, runtimeSeconds: 0, playerDurationSeconds: nil))
        XCTAssertFalse(Watch.isWatched(positionSeconds: 100, runtimeSeconds: 0, playerDurationSeconds: 0))
    }

    func testResumePositionSeconds() {
        XCTAssertEqual(Watch.resumePositionSeconds(progress: nil), 0)
        XCTAssertEqual(Watch.resumePositionSeconds(progress: progress("a", pos: 0, watched: false)), 0)
        XCTAssertEqual(Watch.resumePositionSeconds(progress: progress("a", pos: 300, watched: false)), 300)
        XCTAssertEqual(Watch.resumePositionSeconds(progress: progress("a", pos: 300, watched: true)), 0)
    }

    // MARK: Empty shelf (web-only adding)

    func testEmptyShelfMessagePointsToWebAndOffersNoInAppAdd() {
        XCTAssertTrue(Watch.emptyShelfMessage.contains("web page"))
        let lower = Watch.emptyShelfMessage.lowercased()
        XCTAssertFalse(lower.contains("upload"))
        XCTAssertFalse(lower.contains("add a video"))
        XCTAssertFalse(lower.contains("add to"))
    }

    // MARK: Library grid layout

    func testWatchLayoutIsTwoColumnsWithSixteenNinePosters() {
        XCTAssertEqual(WatchLayout.columnCount, 2)
        XCTAssertEqual(WatchLayout.columns.count, 2)
        XCTAssertEqual(WatchLayout.posterAspectRatio, 16.0 / 9.0, accuracy: 0.0001)
        // Poster height derives from the column width, never a
        // fixed height that would let a 16:9 frame overflow.
        XCTAssertEqual(WatchLayout.posterHeight(forWidth: 160), 90, accuracy: 0.0001)
        XCTAssertEqual(WatchLayout.posterHeight(forWidth: 320), 180, accuracy: 0.0001)
    }

    // MARK: Monotonic progress stamps

    func testWatchProgressStamperIncreasesWithinSameSecond() {
        var stamper = WatchProgressStamper()
        XCTAssertEqual(stamper.next(now: 100), 100)
        XCTAssertEqual(stamper.next(now: 100), 101)
        XCTAssertEqual(stamper.next(now: 100), 102)
    }

    func testWatchProgressStamperIncreasesWhenClockGoesBackwards() {
        var stamper = WatchProgressStamper()
        XCTAssertEqual(stamper.next(now: 100), 100)
        XCTAssertEqual(stamper.next(now: 50), 101)
        XCTAssertEqual(stamper.next(now: 50), 102)
    }

    func testWatchProgressStamperFollowsClockForward() {
        var stamper = WatchProgressStamper()
        XCTAssertEqual(stamper.next(now: 100), 100)
        XCTAssertEqual(stamper.next(now: 200), 200)
        XCTAssertEqual(stamper.next(now: 200), 201)
    }

    // MARK: AppModel progress saving (stub transport)

    private final class WatchSubmitCapture {
        var submitBodies: [Data] = []
        var submitStatus = 200
        var submitError = "Watch progress rejected: stale watch version"
    }

    private func watchStubClient(capture: WatchSubmitCapture) -> TinyWebClient {
        stubClient { request in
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
                if capture.submitStatus != 200 {
                    return (capture.submitStatus, Data("{\"error\":\"\(capture.submitError)\"}".utf8))
                }
                return (200, Data("ok".utf8))
            }
            return (404, Data(#"{"error":"unexpected"}"#.utf8))
        }
    }

    @MainActor
    private func enrolledWatchModel(capture: WatchSubmitCapture) async -> AppModel {
        let store = InMemoryEnrollmentStore()
        let client = watchStubClient(capture: capture)
        let manager = EnrollmentManager(store: store, client: client, now: { 1_700_000_000 })
        let sessions = GroupSessionManager(
            identityProvider: { try manager.identity() },
            stateFileURL: FileManager.default.temporaryDirectory
                .appendingPathComponent("tw-watch-\(UUID().uuidString).json")
        )
        let model = AppModel(
            enrollmentManager: manager,
            groupSessions: sessions,
            configuration: client.configuration
        )
        model.displayNameDraft = "Founder Parent"
        model.deviceLabelDraft = "Parent iPhone"
        await model.submitFounderSetup()
        return model
    }

    private var watchMovie: NodeWatchItem {
        item(id: "00112233445566778899aabbccddeeff", title: "Film", kind: "movie")
    }

    @MainActor
    func testSaveWatchProgressStampsStrictlyIncrease() async throws {
        let capture = WatchSubmitCapture()
        let model = await enrolledWatchModel(capture: capture)
        await model.saveWatchProgress(item: watchMovie, positionSeconds: 100)
        await model.saveWatchProgress(item: watchMovie, positionSeconds: 200)
        let records = try capture.submitBodies.map { try Watch.progress(inEnvelopeBytes: $0) }
        XCTAssertEqual(records.map(\.positionSeconds), [100, 200])
        XCTAssertEqual(records.count, 2)
        XCTAssertGreaterThan(records[1].updatedAt, records[0].updatedAt)
        XCTAssertEqual(model.watchProgress.first?.updated_at, records[1].updatedAt)
        XCTAssertNil(model.warningMessage)
        XCTAssertNil(model.errorMessage)
    }

    @MainActor
    func testSaveWatchProgressFailureIsQuiet() async {
        let capture = WatchSubmitCapture()
        capture.submitStatus = 409
        capture.submitError = "Watch progress rejected: stale watch version: progress already has a different version at 1794935287"
        let model = await enrolledWatchModel(capture: capture)
        await model.saveWatchProgress(item: watchMovie, positionSeconds: 100)
        XCTAssertEqual(capture.submitBodies.count, 1)
        XCTAssertNil(model.warningMessage)
        XCTAssertNil(model.errorMessage)
        XCTAssertTrue(model.watchProgress.isEmpty)
    }

    @MainActor
    func testLoadWatchFailureStillWarns() async {
        let capture = WatchSubmitCapture()
        let model = await enrolledWatchModel(capture: capture)
        await model.loadWatch()
        XCTAssertNotNil(model.warningMessage)
        XCTAssertTrue(model.warningMessage?.contains("Could not load Watch") == true)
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
                let reply = handler(request)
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

    func testGetWatchItemsParsesContract() async throws {
        let (identity, _, _) = try identity()
        var seenPath: String?
        let client = stubClient { request in
            seenPath = request.url?.path
            return (200, Data(#"{"items":[{"item_id":"00112233445566778899aabbccddeeff","title":"Film","kind":"movie","show_title":"","season":0,"episode":0,"runtime_seconds":5400,"media_blob_id":"ab","poster_blob_id":"","format":"mp4","added_by_member_pubkey":"mm","added_by_device_pubkey":"dd","created_at":1,"updated_at":2}],"count":1}"#.utf8))
        }.withIdentity(identity)
        let items = try await client.getWatchItems()
        XCTAssertEqual(seenPath, "/api/watch/items")
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items.first?.item_id, "00112233445566778899aabbccddeeff")
        XCTAssertEqual(items.first?.kind, "movie")
        XCTAssertEqual(items.first?.runtime_seconds, 5400)
        XCTAssertEqual(items.first?.poster_blob_id, "")
    }

    func testGetWatchProgressParsesContract() async throws {
        let (identity, _, _) = try identity()
        var seenPath: String?
        let client = stubClient { request in
            seenPath = request.url?.path
            return (200, Data(#"{"progress":[{"item_id":"aa","member_pubkey":"me","position_seconds":120,"watched":false,"updated_at":99}],"count":1}"#.utf8))
        }.withIdentity(identity)
        let rows = try await client.getWatchProgress()
        XCTAssertEqual(seenPath, "/api/watch/progress")
        XCTAssertEqual(rows, [NodeWatchProgress(item_id: "aa", member_pubkey: "me", position_seconds: 120, watched: false, updated_at: 99)])
    }

    func testStreamTokenRequestAndPlaybackURL() async throws {
        let (identity, _, _) = try identity()
        var seenPath: String?
        var seenBody: Data?
        let client = stubClient { request in
            seenPath = request.url?.path
            seenBody = request.httpBody
            return (200, Data(#"{"stream_token":"tok123","expires_at":1700021600}"#.utf8))
        }.withIdentity(identity)
        let result = try await client.requestStreamToken(blobId: "deadbeef")
        XCTAssertEqual(seenPath, "/api/watch/stream-token")
        XCTAssertEqual(result, StreamTokenResult(stream_token: "tok123", expires_at: 1_700_021_600))
        let body = try JSONSerialization.jsonObject(with: seenBody!) as? [String: Any]
        XCTAssertEqual(body?["blob_id"] as? String, "deadbeef")
        XCTAssertEqual(
            client.playbackURL(mediaBlobId: "deadbeef", streamToken: "tok123")?.absoluteString,
            "https://node.test/api/blobs/deadbeef?stream_token=tok123"
        )
    }

    func testFetchBlobAndSubmitProgressPaths() async throws {
        let (identity, _, _) = try identity()
        var paths: [String] = []
        let posterBytes = Data([0xFF, 0xD8, 0xFF])
        let posterId = Digests.sha256(posterBytes).twHex
        let client = stubClient { request in
            paths.append(request.url?.path ?? "")
            if request.url?.path == "/api/blobs/\(posterId)" {
                return (200, posterBytes)
            }
            return (200, Data("ok".utf8))
        }.withIdentity(identity)
        let poster = try await client.fetchBlob(blobId: posterId)
        XCTAssertEqual(poster, posterBytes)
        let bytes = try Watch.buildProgressEnvelope(itemId: twFill(0x11, 16), positionSeconds: 5, watched: false, identity: identity, now: 7)
        _ = try await client.submitWatchProgress(bytes)
        XCTAssertEqual(paths, ["/api/blobs/\(posterId)", "/api/content/submit"])
    }

    func testFetchBlobRejectsBytesThatDoNotMatchHashId() async throws {
        let (identity, _, _) = try identity()
        let client = stubClient { _ in
            (200, Data("not the blob".utf8))
        }.withIdentity(identity)
        do {
            _ = try await client.fetchBlob(blobId: String(repeating: "ab", count: 32))
            XCTFail("bytes that do not hash to the blob id must throw")
        } catch TinyWebClientError.decoding {
            // Expected: corrupt/wrong bytes never reach a caller.
        }
    }
}

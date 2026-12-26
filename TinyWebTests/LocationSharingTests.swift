import XCTest
import CryptoKit
@testable import TinyWeb

/// Location sharing (content type 164): TWLOC digest + record
/// bytes byte-for-byte, tombstone, envelope contract, fetch /
/// submit client shapes, freshness, card visibility, pin
/// derivation and approximate rounding. Contract tests only —
/// no live node.
final class LocationSharingTests: XCTestCase {

    override func setUp() {
        super.setUp()
        SodiumKit.initialize()
    }

    private func identity() throws -> (identity: TinyWebIdentity, member: TWSignKeyPair, device: TWSignKeyPair) {
        let member = try SodiumKit.signKeyPair(seed: twFill(0x51, 32))
        let device = try SodiumKit.signKeyPair(seed: twFill(0x52, 32))
        return (TinyWebIdentity(member: member, device: device), member, device)
    }

    private func f64le(_ value: Double) -> Data {
        var bits = value.bitPattern.littleEndian
        return Data(bytes: &bits, count: 8)
    }

    // MARK: Digest (byte-for-byte against the spec)

    func testLocationDigestHandComputed() throws {
        let member = twFill(0x61, 32)
        let device = twFill(0x62, 32)
        var input = Data("TWLOC".utf8)
        input.append(0)
        input.append(f64le(37.7749))
        input.append(f64le(-122.4194))
        input.append(f64le(12.5))
        var ts = UInt64(1_700_000_000).littleEndian
        input.append(Data(bytes: &ts, count: 8))
        input.append(member)
        input.append(device)
        input.append(Data([0]))
        let expected = Data(SHA256.hash(data: input))
        XCTAssertEqual(
            try Digests.locationDigest(
                latitude: 37.7749, longitude: -122.4194, accuracy: 12.5,
                updatedAt: 1_700_000_000, actorMemberPubkey: member,
                actorDevicePubkey: device, sharingOff: false),
            expected
        )
        // sharing_off flips exactly the last byte.
        var offInput = input
        offInput[offInput.count - 1] = 1
        XCTAssertEqual(
            try Digests.locationDigest(
                latitude: 37.7749, longitude: -122.4194, accuracy: 12.5,
                updatedAt: 1_700_000_000, actorMemberPubkey: member,
                actorDevicePubkey: device, sharingOff: true),
            Data(SHA256.hash(data: offInput))
        )
    }

    // MARK: Record bytes (byte-for-byte) + round-trip

    func testLocationRecordBytesAndRoundTrip() throws {
        let record = MemberLocation(
            latitude: 37.7749, longitude: -122.4194, accuracy: 12.5,
            updatedAt: 1_700_000_000,
            actorMemberPubkey: twFill(0x21, 32), actorDevicePubkey: twFill(0x22, 32),
            signature: twFill(0x23, 64), sharingOff: false
        )
        var expected = Data()
        expected.append(0x09) // field 1, wire type 1
        expected.append(f64le(37.7749))
        expected.append(0x11) // field 2, wire type 1
        expected.append(f64le(-122.4194))
        expected.append(0x19) // field 3, wire type 1
        expected.append(f64le(12.5))
        expected.append(0x20) // field 4, varint
        var ts = UInt64(1_700_000_000)
        while true {
            let byte = UInt8(ts & 0x7F)
            ts >>= 7
            if ts == 0 { expected.append(byte); break }
            expected.append(byte | 0x80)
        }
        expected.append(0x2A) // field 5, length-delimited
        expected.append(32)
        expected.append(twFill(0x21, 32))
        expected.append(0x32) // field 6
        expected.append(32)
        expected.append(twFill(0x22, 32))
        expected.append(0x3A) // field 7
        expected.append(64)
        expected.append(twFill(0x23, 64))
        // sharing_off = false is elided (proto3).
        XCTAssertEqual(record.encoded(), expected)
        XCTAssertEqual(try MemberLocation(decoding: record.encoded()), record)

        var tombstone = record
        tombstone.sharingOff = true
        // field 8, varint 1
        XCTAssertEqual(Array(tombstone.encoded().suffix(2)), [0x40, 0x01])
        XCTAssertEqual(try MemberLocation(decoding: tombstone.encoded()), tombstone)
    }

    // MARK: Envelope contract

    func testLocationEnvelopeContract() throws {
        let (identity, member, device) = try identity()
        let bytes = try Locations.buildLocationEnvelope(
            latitude: 37.7749, longitude: -122.4194, accuracy: 12.5,
            identity: identity, now: 1_700_000_500
        )
        let envelope = try Envelope(decoding: bytes)
        XCTAssertEqual(envelope.header.contentType, 164)
        XCTAssertEqual(envelope.header.contentType, TinyWebContentType.memberLocation)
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

        let record = try Locations.location(inEnvelopeBytes: bytes)
        XCTAssertEqual(record.latitude, 37.7749, accuracy: 1e-9)
        XCTAssertEqual(record.longitude, -122.4194, accuracy: 1e-9)
        XCTAssertEqual(record.accuracy, 12.5, accuracy: 1e-9)
        XCTAssertEqual(record.updatedAt, 1_700_000_500)
        XCTAssertEqual(record.actorMemberPubkey, member.publicKey)
        XCTAssertEqual(record.actorDevicePubkey, device.publicKey)
        XCTAssertFalse(record.sharingOff)
        XCTAssertTrue(SodiumKit.verifyDetached(
            signature: record.signature, message: try Digests.locationDigest(location: record), publicKey: device.publicKey
        ))
    }

    func testTombstoneBuild() throws {
        let (identity, member, device) = try identity()
        let bytes = try Locations.buildTombstoneEnvelope(identity: identity, now: 1_700_000_900)
        let envelope = try Envelope(decoding: bytes)
        XCTAssertEqual(envelope.header.contentType, 164)
        XCTAssertEqual(envelope.header.timestamp, 1_700_000_900)
        let record = try Locations.location(inEnvelopeBytes: bytes)
        XCTAssertTrue(record.sharingOff)
        XCTAssertEqual(record.updatedAt, 1_700_000_900)
        XCTAssertEqual(record.actorMemberPubkey, member.publicKey)
        XCTAssertEqual(record.actorDevicePubkey, device.publicKey)
        XCTAssertTrue(SodiumKit.verifyDetached(
            signature: record.signature, message: try Digests.locationDigest(location: record), publicKey: device.publicKey
        ))
    }

    // MARK: Freshness

    func testFreshnessFormatting() {
        let now: UInt64 = 1_700_000_000
        XCTAssertEqual(Locations.freshnessText(updatedAt: now, nowUnix: now), "just now")
        XCTAssertEqual(Locations.freshnessText(updatedAt: now - 30, nowUnix: now), "just now")
        XCTAssertEqual(Locations.freshnessText(updatedAt: now - 59, nowUnix: now), "just now")
        XCTAssertEqual(Locations.freshnessText(updatedAt: now - 60, nowUnix: now), "1 min ago")
        XCTAssertEqual(Locations.freshnessText(updatedAt: now - 5 * 60, nowUnix: now), "5 min ago")
        XCTAssertEqual(Locations.freshnessText(updatedAt: now - 59 * 60, nowUnix: now), "59 min ago")
        XCTAssertEqual(Locations.freshnessText(updatedAt: now - 3_600, nowUnix: now), "1 h ago")
        XCTAssertEqual(Locations.freshnessText(updatedAt: now - 2 * 3_600, nowUnix: now), "2 h ago")
        XCTAssertEqual(Locations.freshnessText(updatedAt: now - 23 * 3_600, nowUnix: now), "23 h ago")
        XCTAssertEqual(Locations.freshnessText(updatedAt: now - 86_400, nowUnix: now), "1 day ago")
        XCTAssertEqual(Locations.freshnessText(updatedAt: now - 3 * 86_400, nowUnix: now), "3 days ago")
        // Clock skew / missing stamp reads "just now", never negative.
        XCTAssertEqual(Locations.freshnessText(updatedAt: now + 600, nowUnix: now), "just now")
        XCTAssertEqual(Locations.freshnessText(updatedAt: 0, nowUnix: now), "just now")
    }

    // MARK: Card visibility

    func testCardVisibilityOnlyForSharingMembers() {
        let locations = [
            NodeLocation(member_pubkey: "aa", latitude: 1, longitude: 2, accuracy: 10, updated_at: 100),
            NodeLocation(member_pubkey: "bb", latitude: 3, longitude: 4, accuracy: 10, updated_at: 200),
        ]
        XCTAssertTrue(Locations.shouldShowLocationCard(forMemberHex: "aa", in: locations))
        XCTAssertTrue(Locations.shouldShowLocationCard(forMemberHex: "bb", in: locations))
        XCTAssertFalse(Locations.shouldShowLocationCard(forMemberHex: "cc", in: locations))
        XCTAssertFalse(Locations.shouldShowLocationCard(forMemberHex: "aa", in: []))
        XCTAssertEqual(Locations.location(forMemberHex: "bb", in: locations)?.updated_at, 200)
        XCTAssertNil(Locations.location(forMemberHex: "cc", in: locations))
    }

    // MARK: Pin derivation

    func testPinDerivationFromFetchResults() {
        let users = [
            NodeUser(pubkey: "bb", username: "Ben"),
            NodeUser(pubkey: "aa", username: "Amy"),
            NodeUser(pubkey: "cc", username: "Zoe"),
        ]
        let locations = [
            NodeLocation(member_pubkey: "bb", latitude: 40.0, longitude: -105.0, accuracy: 20, updated_at: 300),
            NodeLocation(member_pubkey: "aa", latitude: 37.7749, longitude: -122.4194, accuracy: 12.5, updated_at: 100),
        ]
        let pins = Locations.pins(locations: locations, users: users)
        // Name order; Zoe shares nothing, so no pin for her.
        XCTAssertEqual(pins.map(\.name), ["Amy", "Ben"])
        XCTAssertEqual(pins.map(\.memberHex), ["aa", "bb"])
        XCTAssertEqual(pins.first?.latitude, 37.7749)
        XCTAssertEqual(pins.first?.longitude, -122.4194)
        XCTAssertEqual(pins.first?.updatedAt, 100)
        XCTAssertEqual(
            pins.first?.freshnessText(now: Date(timeIntervalSince1970: 100 + 5 * 60)),
            "5 min ago"
        )
        XCTAssertTrue(Locations.pins(locations: [], users: users).isEmpty)
    }

    // MARK: Approximate rounding

    func testApproximateRoundingSnapsToKilometerGrid() {
        let precise = Locations.rounded(latitude: 37.7749, longitude: -122.4194, precise: true)
        XCTAssertEqual(precise.latitude, 37.7749)
        XCTAssertEqual(precise.longitude, -122.4194)

        let approx = Locations.approximate(latitude: 37.7749, longitude: -122.4194)
        // On the grid: each coordinate is a whole number of steps.
        let latitudeStep = 1_000.0 / 111_320.0
        let latitudeSteps = approx.latitude / latitudeStep
        XCTAssertEqual(latitudeSteps, latitudeSteps.rounded(), accuracy: 1e-9)
        let cosine = cos(approx.latitude * .pi / 180)
        let longitudeStep = 1_000.0 / (111_320.0 * cosine)
        let longitudeSteps = approx.longitude / longitudeStep
        XCTAssertEqual(longitudeSteps, longitudeSteps.rounded(), accuracy: 1e-9)
        // And within about a kilometer of the true fix.
        XCTAssertLessThan(abs(approx.latitude - 37.7749) * 111_320, 600)
        XCTAssertLessThan(abs(approx.longitude - (-122.4194)) * 111_320 * cosine, 600)
        // Rounding an already-rounded fix changes nothing.
        let again = Locations.approximate(latitude: approx.latitude, longitude: approx.longitude)
        XCTAssertEqual(again.latitude, approx.latitude, accuracy: 1e-12)
        XCTAssertEqual(again.longitude, approx.longitude, accuracy: 1e-12)
    }

    func testApproximateEnvelopeSignsRoundedCoordinates() throws {
        let (identity, _, device) = try identity()
        let bytes = try Locations.buildLocationEnvelope(
            latitude: 37.7749, longitude: -122.4194, accuracy: 12.5,
            precise: false, identity: identity, now: 1_700_000_500
        )
        let record = try Locations.location(inEnvelopeBytes: bytes)
        let expected = Locations.approximate(latitude: 37.7749, longitude: -122.4194)
        XCTAssertEqual(record.latitude, expected.latitude, accuracy: 1e-12)
        XCTAssertEqual(record.longitude, expected.longitude, accuracy: 1e-12)
        XCTAssertNotEqual(record.latitude, 37.7749)
        // The signature covers the rounded fix.
        XCTAssertTrue(SodiumKit.verifyDetached(
            signature: record.signature, message: try Digests.locationDigest(location: record), publicKey: device.publicKey
        ))
    }

    // MARK: Approximate accuracy widening (row 26)

    func testSubmittedAccuracyWidensApproximateOnly() {
        // Approximate: never tighter than the 1 km grid.
        XCTAssertEqual(Locations.submittedAccuracy(25, precise: false), 1_000)
        XCTAssertEqual(Locations.submittedAccuracy(999.9, precise: false), 1_000)
        XCTAssertEqual(Locations.submittedAccuracy(1_000, precise: false), 1_000)
        XCTAssertEqual(Locations.submittedAccuracy(1_500, precise: false), 1_500)
        // Precise: reported accuracy passes through unchanged.
        XCTAssertEqual(Locations.submittedAccuracy(25, precise: true), 25)
        XCTAssertEqual(Locations.submittedAccuracy(1_500, precise: true), 1_500)
        // Sharing-off tombstone: passes through unchanged.
        XCTAssertEqual(Locations.submittedAccuracy(0, precise: false, sharingOff: true), 0)
        XCTAssertEqual(Locations.submittedAccuracy(25, precise: false, sharingOff: true), 25)
    }

    func testApproximateEnvelopeWidensAccuracyToGrid() throws {
        let (identity, _, device) = try identity()
        // The proof-report fixture shape: a 25 m fix snapped approximate.
        let bytes = try Locations.buildLocationEnvelope(
            latitude: 39.7392, longitude: -104.9903, accuracy: 25,
            precise: false, identity: identity, now: 1_700_000_500
        )
        let record = try Locations.location(inEnvelopeBytes: bytes)
        XCTAssertEqual(record.accuracy, 1_000, accuracy: 1e-9)
        let expected = Locations.approximate(latitude: 39.7392, longitude: -104.9903)
        XCTAssertEqual(record.latitude, expected.latitude, accuracy: 1e-12)
        XCTAssertEqual(record.longitude, expected.longitude, accuracy: 1e-12)
        // The signature covers the widened accuracy, not the reported one.
        XCTAssertTrue(SodiumKit.verifyDetached(
            signature: record.signature, message: try Digests.locationDigest(location: record), publicKey: device.publicKey
        ))
        // A reported accuracy already above the grid is kept, not clamped.
        let wideBytes = try Locations.buildLocationEnvelope(
            latitude: 39.7392, longitude: -104.9903, accuracy: 1_500,
            precise: false, identity: identity, now: 1_700_000_500
        )
        XCTAssertEqual(try Locations.location(inEnvelopeBytes: wideBytes).accuracy, 1_500, accuracy: 1e-9)
    }

    func testPreciseEnvelopePassesAccuracyThroughUnchanged() throws {
        let (identity, _, _) = try identity()
        for accuracy in [12.5, 1_500.0] {
            let bytes = try Locations.buildLocationEnvelope(
                latitude: 37.7749, longitude: -122.4194, accuracy: accuracy,
                precise: true, identity: identity, now: 1_700_000_500
            )
            let record = try Locations.location(inEnvelopeBytes: bytes)
            XCTAssertEqual(record.latitude, 37.7749, accuracy: 1e-9)
            XCTAssertEqual(record.longitude, -122.4194, accuracy: 1e-9)
            XCTAssertEqual(record.accuracy, accuracy, accuracy: 1e-9)
        }
        // Tombstone accuracy stays 0.
        let tombstone = try Locations.buildTombstoneEnvelope(identity: identity, now: 1_700_000_900)
        XCTAssertEqual(try Locations.location(inEnvelopeBytes: tombstone).accuracy, 0, accuracy: 1e-9)
    }

    // MARK: Preferences (default Off, persisted on-device)

    private func freshDefaults() -> UserDefaults {
        let suite = "location-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return defaults
    }

    func testPreferencesDefaultOffAndPersistPerFamily() {
        let defaults = freshDefaults()
        let store = LocationSharingStore(defaults: defaults)
        let chosen = LocationSharingPreferences(mode: .always, precise: false)
        XCTAssertEqual(store.load(familyId: "A"), LocationSharingPreferences(mode: .off, precise: true))
        store.save(chosen, familyId: "A")
        XCTAssertEqual(LocationSharingStore(defaults: defaults).load(familyId: "A"), chosen)
        XCTAssertEqual(store.load(familyId: "B"), .defaults)
        XCTAssertEqual(store.load(familyId: nil), .defaults)
    }

    /// The old phone-wide choice goes to the family on screen only,
    /// once, and never over a choice already made for it.
    func testPhoneWideChoiceGoesToTheFamilyOnScreenOnly() {
        let defaults = freshDefaults()
        let store = LocationSharingStore(defaults: defaults)
        defaults.set("always", forKey: "location.sharing.v1.mode")
        defaults.set(false, forKey: "location.sharing.v1.precise")

        store.adoptPhoneWideChoice(familyId: "A")
        store.adoptPhoneWideChoice(familyId: "B")

        XCTAssertEqual(
            store.load(familyId: "A"), LocationSharingPreferences(mode: .always, precise: false))
        XCTAssertEqual(store.load(familyId: "B"), .defaults)

        store.save(LocationSharingPreferences(mode: .off, precise: true), familyId: "A")
        defaults.set("always", forKey: "location.sharing.v1.mode")
        store.adoptPhoneWideChoice(familyId: "A")
        XCTAssertEqual(store.load(familyId: "A").mode, .off)
    }

    func testCoordinateTextFallback() {
        XCTAssertEqual(
            Locations.coordinateText(latitude: 37.7749, longitude: -122.4194),
            "37.7749, -122.4194"
        )
    }

    // MARK: Client fetch / submit contract (stub transport)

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

    func testGetLocationsParsesFetchContract() async throws {
        let (identity, _, _) = try identity()
        var seenPath: String?
        let client = stubClient { request in
            seenPath = request.url?.path
            return (200, Data(#"{"locations":[{"member_pubkey":"aabb","latitude":37.7749,"longitude":-122.4194,"accuracy":12.5,"updated_at":1700000000}],"count":1}"#.utf8))
        }.withIdentity(identity)
        let locations = try await client.getLocations()
        XCTAssertEqual(seenPath, "/api/locations")
        XCTAssertEqual(locations, [
            NodeLocation(member_pubkey: "aabb", latitude: 37.7749, longitude: -122.4194, accuracy: 12.5, updated_at: 1_700_000_000),
        ])
    }

    func testSubmitLocationPostsEnvelopeToContentSubmit() async throws {
        let (identity, _, _) = try identity()
        var seenPath: String?
        var seenBody: Data?
        let client = stubClient { request in
            seenPath = request.url?.path
            seenBody = request.httpBody
            return (200, Data("ok".utf8))
        }.withIdentity(identity)
        let bytes = try Locations.buildLocationEnvelope(
            latitude: 1, longitude: 2, accuracy: 3, identity: identity, now: 1_700_000_500
        )
        _ = try await client.submitLocation(bytes)
        XCTAssertEqual(seenPath, "/api/content/submit")
        XCTAssertEqual(seenBody, bytes)
    }
}

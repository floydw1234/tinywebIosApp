import CryptoKit
import Foundation
import XCTest
@testable import TinyWeb

/// Missed-call notes (content type 172): the TWMISS digest is
/// pinned against values computed independently from the spec
/// in SETUP_API.md, the codec round-trips, and the envelope
/// carries the record exactly like a reaction envelope.
final class MissedNoteTests: XCTestCase {

    private func katNote(hasVoice: Bool) -> MissedCallNote {
        MissedCallNote(
            callId: Data((0..<16).map { UInt8($0) }),
            callerMemberPubkey: Data(repeating: 0x11, count: 32),
            callerDevicePubkey: Data(repeating: 0x22, count: 32),
            calleeMemberPubkey: Data(repeating: 0x33, count: 32),
            createdAt: 1_700_000_000,
            voiceBlobId: hasVoice ? Data(repeating: 0x44, count: 32) : Data(),
            voiceDurationSeconds: hasVoice ? 12 : 0,
            voiceFormat: hasVoice ? "m4a" : ""
        )
    }

    func testMissedNoteDigestKATWithVoice() throws {
        XCTAssertEqual(
            try Digests.missedNoteDigest(note: katNote(hasVoice: true)).twHex,
            "8b87805289fd50531c822833da36563f31d2c2623cc6473081b9dc9e63719c2a"
        )
    }

    func testMissedNoteDigestKATPlain() throws {
        XCTAssertEqual(
            try Digests.missedNoteDigest(note: katNote(hasVoice: false)).twHex,
            "4d878590a713a058960056752fc6cf87a227170bfdfa108ca89ac9c9dc844f07"
        )
    }

    func testMissedNoteCodecRoundTrip() throws {
        var note = katNote(hasVoice: true)
        note.signature = Data(repeating: 0x55, count: 64)
        let decoded = try MissedCallNote(decoding: note.encoded())
        XCTAssertEqual(decoded, note)

        var plain = katNote(hasVoice: false)
        plain.signature = Data(repeating: 0x55, count: 64)
        let decodedPlain = try MissedCallNote(decoding: plain.encoded())
        XCTAssertEqual(decodedPlain, plain)
    }

    func testMissedNoteEnvelopeContract() throws {
        let member = try SodiumKit.signKeyPair(seed: Data(repeating: 0x41, count: 32))
        let device = try SodiumKit.signKeyPair(seed: Data(repeating: 0x42, count: 32))
        let identity = TinyWebIdentity(member: member, device: device)
        let callee = Data(repeating: 0x33, count: 32)
        let callId = Data((0..<16).map { UInt8($0) })
        let blob = Data(repeating: 0x44, count: 32)
        let bytes = try MissedNotes.buildEnvelope(
            callId: callId, calleeMemberPubkey: callee,
            voiceBlobId: blob, voiceDurationSeconds: 12, voiceFormat: "m4a",
            identity: identity, now: 1_700_000_500
        )
        let envelope = try Envelope(decoding: bytes)
        XCTAssertEqual(envelope.header.contentType, 172)
        XCTAssertEqual(envelope.header.version, 1)
        XCTAssertEqual(envelope.header.schemaVersion, 1)
        XCTAssertEqual(envelope.header.timestamp, 1_700_000_500)
        XCTAssertEqual(envelope.header.senderPubkey, device.publicKey)
        XCTAssertTrue(envelope.header.recipientsPubkey.isEmpty)
        XCTAssertEqual(envelope.payloadNonce, Data(repeating: 0, count: 24))
        XCTAssertEqual(envelope.ephemeralPubkey, device.publicKey)
        XCTAssertTrue(envelope.keywraps.isEmpty)

        let record = try MissedNotes.note(inEnvelopeBytes: bytes)
        XCTAssertEqual(record.callId, callId)
        XCTAssertEqual(record.callerMemberPubkey, member.publicKey)
        XCTAssertEqual(record.callerDevicePubkey, device.publicKey)
        XCTAssertEqual(record.calleeMemberPubkey, callee)
        XCTAssertEqual(record.createdAt, 1_700_000_500)
        XCTAssertEqual(record.voiceBlobId, blob)
        XCTAssertEqual(record.voiceDurationSeconds, 12)
        XCTAssertEqual(record.voiceFormat, "m4a")
        XCTAssertEqual(record.signature.count, 64)
        XCTAssertTrue(record.hasVoice)
    }

    func testPlainEnvelopeHasNoVoice() throws {
        let member = try SodiumKit.signKeyPair(seed: Data(repeating: 0x41, count: 32))
        let device = try SodiumKit.signKeyPair(seed: Data(repeating: 0x42, count: 32))
        let identity = TinyWebIdentity(member: member, device: device)
        let bytes = try MissedNotes.buildEnvelope(
            callId: Data((0..<16).map { UInt8($0) }),
            calleeMemberPubkey: Data(repeating: 0x33, count: 32),
            identity: identity, now: 1_700_000_500
        )
        let record = try MissedNotes.note(inEnvelopeBytes: bytes)
        XCTAssertFalse(record.hasVoice)
        XCTAssertEqual(record.voiceDurationSeconds, 0)
        XCTAssertEqual(record.voiceFormat, "")
    }
}

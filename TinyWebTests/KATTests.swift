import XCTest
@testable import TinyWeb

// MARK: - Hex helpers (test-local)

func twHex(_ data: Data) -> String {
    data.map { String(format: "%02x", $0) }.joined()
}

func twData(hex: String) -> Data {
    precondition(hex.count % 2 == 0, "hex must have even length")
    var out = Data()
    out.reserveCapacity(hex.count / 2)
    var index = hex.startIndex
    while index < hex.endIndex {
        let next = hex.index(index, offsetBy: 2)
        out.append(UInt8(hex[index..<next], radix: 16)!)
        index = next
    }
    return out
}

func twFill(_ byte: UInt8, _ count: Int) -> Data {
    Data(repeating: byte, count: count)
}

/// Mandatory known-answer vectors from native-port-spec.md,
/// ported verbatim (Rust sessions.rs::ratchet_known_answer_vector
/// and events.rs::event_known_answer_vector via the page KAT scripts).
final class KATTests: XCTestCase {

    // MARK: Ratchet chain / message keys / nonce

    func testRatchetKnownAnswerVector() {
        let root = twFill(0x11, 32)

        let mk0 = Ratchet.messageKey(chainKey: root)
        XCTAssertEqual(
            twHex(mk0),
            "d00408aa711fd302fe2e80959c56642654223ca7058c36901a867afe92381787"
        )

        let chain1 = Ratchet.nextChainKey(chainKey: root)
        XCTAssertEqual(
            twHex(chain1),
            "3878f4eac1458397a520067d0087ba0967bd15e06d3b86b7312ef5d222fe2b31"
        )

        let mk1 = Ratchet.messageKey(chainKey: chain1)
        XCTAssertEqual(
            twHex(mk1),
            "5f0db29d692d81264311840d4d68e37e2ebf6eee053ad432270396d996207a2a"
        )

        let nonce0 = Ratchet.messageNonce(messageKey: mk0)
        XCTAssertEqual(
            twHex(nonce0),
            "3c72c3cd2c2374b4aaf2d53c4c6f654c052753766220d39f"
        )
    }

    // MARK: AEAD seal of the KAT plaintext

    func testAEADSealKnownAnswerVector() throws {
        let root = twFill(0x11, 32)
        let mk0 = Ratchet.messageKey(chainKey: root)
        let nonce0 = Ratchet.messageNonce(messageKey: mk0)
        let group = twFill(0x22, 16)
        let session = twFill(0x33, 16)
        let sender = twFill(0x44, 32)

        let aad = Ratchet.groupMessageAAD(
            groupId: group,
            sessionId: session,
            index: 0,
            senderMemberPubkey: sender
        )
        let ciphertext = try SodiumKit.aeadSeal(
            message: Data("tinyweb group kat".utf8),
            key: mk0,
            nonce: nonce0,
            additionalData: aad
        )
        XCTAssertEqual(
            twHex(ciphertext),
            "79689d035c8fdd061ea5f28fe42da76ff9606b049e1f7bd0c8bc2f47bab56e845e"
        )

        let opened = try SodiumKit.aeadOpen(
            ciphertext: ciphertext,
            key: mk0,
            nonce: nonce0,
            additionalData: aad
        )
        XCTAssertEqual(String(decoding: opened, as: UTF8.self), "tinyweb group kat")
    }

    // MARK: Group share digest

    func testGroupShareDigestKnownAnswerVector() throws {
        let wrappedHash = Digests.sha256(Data("kat wrapped key".utf8))
        let digest = try Digests.groupShareDigest(
            groupId: twFill(0x22, 16),
            sessionId: twFill(0x33, 16),
            senderMemberPubkey: twFill(0x44, 32),
            senderDevicePubkey: twFill(0x55, 32),
            recipientMemberPubkey: twFill(0x66, 32),
            recipientDevicePubkey: twFill(0x77, 32),
            createdAt: 1_700_000_000,
            wrappedKeyHash: wrappedHash
        )
        XCTAssertEqual(
            twHex(digest),
            "ebca0a43923dd18692564345fcc5f2fc8c6439e3842b7f0dca484ab36fe72340"
        )
    }

    // MARK: Events KAT record

    private func katEvent() -> CalendarEvent {
        CalendarEvent(
            eventId: twFill(0x11, 16),
            title: "KAT event",
            notes: "known answer",
            location: "Test Range",
            startUnix: 1_795_388_400,
            endUnix: 1_795_393_800,
            timezone: "America/Denver",
            allDay: false,
            rrule: "FREQ=WEEKLY",
            createdBy: twFill(0x22, 32),
            actorMemberPubkey: twFill(0x22, 32),
            actorDevicePubkey: twFill(0x33, 32),
            createdAt: 1_700_000_000,
            updatedAt: 1_700_000_100,
            deleted: false,
            signature: twFill(0xAA, 64)
        )
    }

    func testCalendarEventDigestKnownAnswerVector() throws {
        let digest = try Digests.calendarEventDigest(event: katEvent())
        XCTAssertEqual(
            twHex(digest),
            "932677988c074eee5803d8769949ab7e687c219732e5f93f9a6614b57786966d"
        )
    }

    func testCalendarEventSerializedBytesKnownAnswerVector() throws {
        let expected =
            "0a101111111111111111111111111111111112094b4154206576656e741a0c6b6e6f776e20616e73776572220a546573742052616e676528f0e78dd8063088928ed8063a0e416d65726963612f44656e7665724a0b465245513d5745454b4c59522022222222222222222222222222222222222222222222222222222222222222225a202222222222222222222222222222222222222222222222222222222222222222622033333333333333333333333333333333333333333333333333333333333333336880e2cfaa0670e4e2cfaa06820140aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
        let bytes = katEvent().encoded()
        XCTAssertEqual(twHex(bytes), expected)

        let decoded = try CalendarEvent(decoding: bytes)
        XCTAssertEqual(decoded, katEvent())
    }
}

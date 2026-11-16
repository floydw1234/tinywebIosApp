import XCTest
@testable import TinyWeb

/// The backwards-conversation fix: decodeDirect must hand the UI
/// messages oldest first (newest at the bottom), whatever order
/// the node returned them in.
final class ThreadOrderTests: XCTestCase {

    override func setUp() {
        super.setUp()
        SodiumKit.initialize()
    }

    private func fixture(timestamp: UInt64, sender: Data, recipient: Data) -> Message {
        Message(
            header: MessageHeader(
                version: 1,
                timestamp: timestamp,
                senderPubkey: sender,
                recipientsPubkey: [recipient],
                groupId: nil
            ),
            payloadNonce: twFill(0x05, 24),
            ephemeralPubkey: twFill(0x06, 32),
            payloadCiphertext: Data("ciphertext-bytes".utf8),
            keywraps: [
                KeyWrap(recipientPubkey: recipient, keyNonce: twFill(0x07, 24), wrappedKey: twFill(0x08, 48)),
            ],
            signature: twFill(0x0B, 64),
            sessionId: Data(),
            messageIndex: 0
        )
    }

    func testDecodeDirectReturnsOldestFirst() throws {
        let me = try SodiumKit.signKeyPair(seed: twFill(0x42, 32))
        let other = twFill(0x02, 32)
        // Node order: newest first.
        let messages = [
            fixture(timestamp: 300, sender: other, recipient: me.publicKey),
            fixture(timestamp: 100, sender: me.publicKey, recipient: other),
            fixture(timestamp: 200, sender: other, recipient: me.publicKey),
        ]
        let decoded = Messaging.decodeDirect(messages: messages, ourKeyPair: me)
        XCTAssertEqual(decoded.map { $0.message.header.timestamp }, [100, 200, 300])
    }
}

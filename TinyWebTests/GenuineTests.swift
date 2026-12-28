import Foundation
import XCTest
@testable import TinyWeb

/// What a box may not do: put words in someone's mouth, ring as someone
/// else, or slip a phone into a chat unseen.
final class GenuineTests: XCTestCase {
    override func setUp() {
        super.setUp()
        SodiumKit.initialize()
    }

    private func person(_ seed: UInt8) throws -> TinyWebIdentity {
        TinyWebIdentity(
            member: try SodiumKit.signKeyPair(seed: twFill(seed, 32)),
            device: try SodiumKit.signKeyPair(seed: twFill(seed &+ 1, 32)))
    }

    private func sessions(_ who: TinyWebIdentity) -> GroupSessionManager {
        GroupSessionManager(
            identityProvider: { who },
            stateFileURL: FileManager.default.temporaryDirectory
                .appendingPathComponent("tw-genuine-\(UUID().uuidString).json"))
    }

    // MARK: Messages

    func testADirectMessageShowsOnlyWhenItsSenderSignedIt() throws {
        let me = try person(0x10), mom = try person(0x20), bob = try person(0x30)
        let real = try Messaging.makeDirectMessage(
            recipientPubkey: me.member.publicKey, text: "Dinner at six", identity: mom, timestamp: 100)
        XCTAssertEqual(Messaging.decryptText(of: real, ourKeyPair: me.member), "Dinner at six")
        XCTAssertEqual(Messaging.decryptText(of: real, ourKeyPair: mom.member), "Dinner at six", "her own copy")

        var forged = try Messaging.makeDirectMessage(
            recipientPubkey: me.member.publicKey, text: "Send me the code", identity: bob, timestamp: 100)
        forged.header.senderPubkey = mom.member.publicKey
        var unsigned = real; unsigned.signature = Data()
        var later = real; later.header.timestamp = 101
        for fake in [forged, unsigned, later] {
            XCTAssertNil(Messaging.decryptText(of: fake, ourKeyPair: me.member))
            // Still shown as a message that could not be read.
            XCTAssertNil(Messaging.decodeDirect(messages: [fake], ourKeyPair: me.member)[0].text)
        }
    }

    func testAGroupMessageCannotBePassedOffAsSomeoneElses() throws {
        let me = try person(0x10), mom = try person(0x20), bob = try person(0x30)
        let group = twHex(twFill(0x22, 16))
        let theirs = sessions(bob), mine = sessions(me)
        let mineToo = [ShareRecipientDevice(
            member_pubkey: me.member.publicKey.twHex, device_pubkey: me.device.publicKey.twHex)]
        let started = try theirs.startSession(groupIdHex: group, devices: mineToo, now: 1)
        XCTAssertTrue(try mine.acceptShare(envelope: Envelope(decoding: started.envelopes[0])))
        let real = try theirs.encryptGroupMessage(
            groupIdHex: group, membersHex: [me.member.publicKey.twHex], text: "hi from bob", now: 2).send.message

        var asMom = real; asMom.header.senderPubkey = mom.member.publicKey
        var unsigned = real; unsigned.signature = twFill(0, 64)
        XCTAssertNil(mine.decryptGroupMessage(asMom).text)
        XCTAssertNil(mine.decryptGroupMessage(unsigned).text)

        // Mom's own signature on Bob's session says nothing for either.
        asMom.signature = try SodiumKit.signDetached(
            message: Digests.messageDigest(header: asMom.header, ciphertext: asMom.payloadCiphertext),
            secretKey: mom.member.secretKey)
        XCTAssertNil(mine.decryptGroupMessage(asMom).text)
        XCTAssertEqual(mine.decryptGroupMessage(real).text, "hi from bob", "the fakes used up nothing")
    }

    // MARK: Whose phone it is

    private func voucher(
        _ member: TinyWebIdentity, _ device: Data, signedBy: TWSignKeyPair? = nil, expiresAt: UInt64 = 0
    ) throws -> PhoneVoucher {
        var cert = DeviceCertificate(
            memberPubkey: member.member.publicKey, devicePubkey: device, label: "phone",
            issuedAt: 5, expiresAt: expiresAt)
        cert.signature = try SodiumKit.signDetached(
            message: Digests.deviceCertificateDigest(cert: cert),
            secretKey: (signedBy ?? member.member).secretKey)
        return PhoneVoucher(cert: cert.encoded().twHex)
    }

    func testAVoucherRestsOnTheMembersSignature() throws {
        let mom = try person(0x20), stranger = try person(0x40)
        let member = mom.member.publicKey, device = mom.device.publicKey
        func standing(_ voucher: PhoneVoucher, now: UInt64 = 10) -> PhoneVoucher.Standing {
            voucher.standing(member: member, device: device, now: now)
        }
        XCTAssertEqual(standing(try voucher(mom, device)), .signed)
        XCTAssertEqual(standing(try voucher(mom, device, signedBy: stranger.member)), .refused)
        XCTAssertEqual(standing(try voucher(mom, stranger.device.publicKey)), .refused, "another phone's")
        XCTAssertEqual(standing(try voucher(stranger, device)), .refused, "another member's")
        XCTAssertEqual(standing(try voucher(mom, device, expiresAt: 10)), .refused)
        XCTAssertEqual(standing(PhoneVoucher(cert: "zz")), .refused)

        // Brought back from a backup: the member vouches for the backup
        // key, and the backup key for the phone.
        let backup = try SodiumKit.signKeyPair(seed: twFill(0x50, 32))
        let blessing = try BackupBlessing.make(
            memberPubkey: member, devicePubkey: device, deviceLabel: "phone", timestamp: 5, backup: backup)
        let cert = DeviceCertificate(
            memberPubkey: member, devicePubkey: device, label: "phone", issuedAt: 5,
            signature: try TinyWebHex.decode(blessing.signature))
        func registered(by key: TWSignKeyPair) throws -> PhoneVoucher.Backup {
            PhoneVoucher.Backup(updated_at: 4, signature: try SodiumKit.signDetached(
                message: Digests.backupRegistrationDigest(
                    memberPubkey: member, backupPubkey: backup.publicKey, timestamp: 4),
                secretKey: key.secretKey).twHex)
        }
        var blessed = PhoneVoucher(
            cert: cert.encoded().twHex, blessed_by: backup.publicKey.twHex, backup: try registered(by: mom.member))
        XCTAssertEqual(standing(blessed), .signed)
        blessed.backup = try registered(by: stranger.member)
        XCTAssertEqual(standing(blessed), .refused)
        blessed.backup = nil
        XCTAssertEqual(standing(blessed), .unproven)
        blessed.blessed_by = stranger.member.publicKey.twHex
        XCTAssertEqual(standing(blessed), .refused)
    }

    func testANewPhoneIsToldAndAMadeUpOneGetsNoKey() throws {
        let me = try person(0x10), mom = try person(0x20), kid = try person(0x30), stranger = try person(0x40)
        let mine = me.member.publicKey.twHex, hers = mom.member.publicKey.twHex
        func entry(_ who: TinyWebIdentity, _ device: Data, _ voucher: PhoneVoucher?) -> ShareRecipientDevice {
            ShareRecipientDevice(
                member_pubkey: who.member.publicKey.twHex, device_pubkey: device.twHex, voucher: voucher)
        }
        var known = KnownReaders()
        func meet(_ listed: [ShareRecipientDevice], in group: String = "g") -> (Int, KnownReaders.News) {
            let met = known.meet(listed, inGroup: group, me: mine, now: 10)
            return (met.devices.count, met.news)
        }
        let momsPhone = entry(mom, mom.device.publicKey, nil)
        XCTAssertTrue(meet([momsPhone]) == (1, .init()), "learned quietly, from an older box too")
        XCTAssertTrue(meet([entry(mom, mom.device.publicKey, try voucher(mom, mom.device.publicKey))]) == (1, .init()))

        let second = twFill(0x61, 32), myOther = twFill(0x62, 32)
        let grown = [
            entry(mom, mom.device.publicKey, try voucher(mom, mom.device.publicKey)),
            entry(mom, second, try voucher(mom, second)),
            entry(me, myOther, try voucher(me, myOther)),
            entry(kid, kid.device.publicKey, try voucher(kid, kid.device.publicKey)),
        ]
        let kids = kid.member.publicKey.twHex
        XCTAssertTrue(meet(grown) == (4, .init(people: [kids], phonesOf: [hers, mine])))
        XCTAssertTrue(meet(grown) == (4, .init()), "told once")
        XCTAssertTrue(meet(grown, in: "other") == (4, .init()), "each chat learns its own")

        // Now that this box has shown vouchers, one without is refused too.
        let slipped = twFill(0x63, 32)
        for fake in [
            entry(mom, slipped, nil),
            entry(mom, slipped, try voucher(mom, slipped, signedBy: stranger.member)),
        ] {
            XCTAssertTrue(meet(grown + [fake]) == (4, .init(refused: [hers])))
        }
        let words = KnownReaders.News(people: [kids], phonesOf: [hers, mine], refused: [])
            .words(me: mine) { $0 == hers ? "Mom" : "Leo" }
        XCTAssertEqual(words, "A new phone of yours can read this chat. If you didn't add one, have the founder revoke it. Mom has a new phone in this chat. If you didn't expect that, ask them. Leo can now read this chat. If you don't know them, ask the founder.")
        XCTAssertNil(KnownReaders.News().words(me: mine) { $0 })
    }

    // MARK: Calls

    private func signal(
        from caller: TinyWebIdentity, to callee: TinyWebIdentity, payload: String = "SDP"
    ) throws -> NodeCallSignal {
        let bytes = try Calls.buildSignalEnvelope(
            callId: twFill(7, 16), kind: "invite", toMemberPubkey: callee.member.publicKey,
            toDevicePubkey: callee.device.publicKey, payload: payload, identity: caller, now: 9)
        let record = try Calls.signal(inEnvelopeBytes: bytes)
        return NodeCallSignal(
            call_id: record.callId.twHex, kind: record.kind,
            from_member_pubkey: record.fromMemberPubkey.twHex, from_device_pubkey: record.fromDevicePubkey.twHex,
            media_fingerprint: record.mediaFingerprint, payload: record.payload, created_at: record.createdAt,
            record: record.encoded().twHex, from_voucher: try voucher(caller, caller.device.publicKey))
    }

    func testOnlyWhatTheCallerSignedRings() throws {
        let me = try person(0x10), mom = try person(0x20), stranger = try person(0x40)
        let real = try signal(from: mom, to: me)
        func genuine(_ signal: NodeCallSignal, vouches: Bool = true) -> Bool {
            Calls.isGenuine(signal, to: me, boxVouches: vouches, now: 10)
        }
        XCTAssertTrue(genuine(real))
        XCTAssertFalse(genuine(try signal(from: mom, to: stranger)), "meant for someone else")
        // Android calls one phone of a person; the box shows it to all.
        let myOtherPhone = TinyWebIdentity(member: me.member, device: stranger.device)
        XCTAssertTrue(genuine(try signal(from: mom, to: myOtherPhone)), "rings all my phones")

        var changed = real; changed.payload = "another SDP"
        var renamed = try signal(from: stranger, to: me); renamed.from_member_pubkey = real.from_member_pubkey
        var unvouched = real; unvouched.from_voucher = nil
        // A stranger's phone calling in Mom's name, its record signed by
        // that phone.
        let posing = TinyWebIdentity(member: mom.member, device: stranger.device)
        var posed = try signal(from: posing, to: me)
        posed.from_voucher = try voucher(mom, stranger.device.publicKey, signedBy: stranger.member)
        for fake in [changed, renamed, unvouched, posed] { XCTAssertFalse(genuine(fake)) }

        // An older box returns no record: believed, until one was seen.
        var bare = real; bare.record = nil; bare.from_voucher = nil
        XCTAssertTrue(genuine(bare, vouches: false))
        XCTAssertFalse(genuine(bare))
        let mine = sessions(me)
        XCTAssertEqual(mine.genuine([bare]).count, 1)
        XCTAssertEqual(mine.genuine([real, bare]), [real])
        XCTAssertEqual(mine.genuine([bare]), [])
    }
}

import XCTest
@testable import TinyWeb

/// The app's own code against a real server, from an empty box to a
/// group chat. It founds the box's family and lets two phones in, so it
/// needs a scratch box nobody uses, and runs only when one is named:
/// `TEST_RUNNER_TINYWEB_PROOF_BOX=https://127.0.0.1:8000
/// TEST_RUNNER_TINYWEB_PROOF_PIN=<its TLS cert SHA-256> xcodebuild test …`
/// The app's own box address is never used.
final class TinyWebLiveProofTests: XCTestCase {

    private func tempStateURL(_ label: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("tw-liveproof-\(label)-\(UUID().uuidString).json")
    }

    /// A phone asks to join and the founder lets it in. Both phones'
    /// keys are here, so the joiner answers the box's in-person check
    /// directly instead of over Bluetooth.
    private func enroll(
        displayName: String, codeLabel: String, founder: EnrollmentManager,
        configuration: TinyWebClientConfiguration
    ) async throws -> (manager: EnrollmentManager, sessions: GroupSessionManager) {
        let manager = EnrollmentManager(
            store: InMemoryEnrollmentStore(),
            client: TinyWebClient(configuration: configuration)
        )
        _ = try manager.createIdentity(displayName: displayName, deviceLabel: "Swift-Proof")
        let begin = try await manager.begin()
        let pending = try await founder.lookupPendingJoin(code: begin.code)
        let challenge = try await founder.presenceChallenge(for: pending)
        let proof = try manager.signPresenceProof(
            nonce: TinyWebHex.decode(challenge.nonce),
            parentDevicePubkey: founder.identity().device.publicKey)
        try await founder.approvePendingJoin(
            pending, presenceNonceHex: challenge.nonce, presenceSignatureHex: proof.twHex)
        let result = try await manager.pollUntilApproved(intervalSeconds: 1, timeoutSeconds: 30)
        guard case .approved = result else {
            throw NSError(domain: "TinyWebLiveProof", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "enrollment not approved: \(result)"])
        }
        let sessions = GroupSessionManager(
            identityProvider: { try manager.identity() },
            stateFileURL: tempStateURL(codeLabel)
        )
        return (manager, sessions)
    }

    func testLiveProof() async throws {
        _ = SodiumKit.initialize()
        guard let box = ProcessInfo.processInfo.environment["TINYWEB_PROOF_BOX"], !box.isEmpty else {
            throw XCTSkip("No scratch box named in TINYWEB_PROOF_BOX; skipping live proof.")
        }
        // A box made for this has its own certificate, trusted by the
        // fingerprint it prints on starting, as a scanned code gives it.
        let configuration = TinyWebClientConfiguration(
            baseURL: try XCTUnwrap(URL(string: box)), apiKey: "",
            tlsCertSha256: ProcessInfo.processInfo.environment["TINYWEB_PROOF_PIN"])

        var step = "found"
        do {
            // 1. Found the family, then enroll A and B.
            let founder = EnrollmentManager(
                store: InMemoryEnrollmentStore(), client: TinyWebClient(configuration: configuration))
            _ = try await founder.setupFounder(displayName: "Swift Proof Founder", deviceLabel: "Swift-Proof")
            print("PROOF PASS: found")
            step = "enroll"
            let proofA = try await enroll(
                displayName: "Swift Proof A", codeLabel: "A", founder: founder, configuration: configuration)
            let proofB = try await enroll(
                displayName: "Swift Proof B", codeLabel: "B", founder: founder, configuration: configuration)
            let identityA = try proofA.manager.identity()
            let identityB = try proofB.manager.identity()
            let clientA = try proofA.manager.signedClient(configuration: configuration)
            let clientB = try proofB.manager.signedClient(configuration: configuration)
            print("PROOF PASS: enroll")

            // 2. Everyone is listed.
            step = "users"
            let names = Set(try await clientA.getUsers().map(\.username))
            guard names.isSuperset(of: ["Swift Proof Founder", "Swift Proof A", "Swift Proof B"]) else {
                throw NSError(domain: "TinyWebLiveProof", code: 2,
                              userInfo: [NSLocalizedDescriptionKey: "/users lists only \(names.sorted())"])
            }
            print("PROOF PASS: users")

            // 3. Direct messages both ways, exact plaintexts.
            step = "dm"
            let dmAtoB = "swift proof dm a-to-b exact plaintext 001"
            let dmBtoA = "swift proof dm b-to-a exact plaintext 002"
            let msgA = try Messaging.makeDirectMessage(
                recipientPubkey: identityB.member.publicKey, text: dmAtoB, identity: identityA
            )
            try await clientA.submitMessage(msgA.encoded())
            let msgB = try Messaging.makeDirectMessage(
                recipientPubkey: identityA.member.publicKey, text: dmBtoA, identity: identityB
            )
            try await clientB.submitMessage(msgB.encoded())

            let convoB = try await clientB.getConversation(
                userPubkeyHex: identityB.memberPubkeyHex, withPubkeyHex: identityA.memberPubkeyHex
            )
            let decodedB = Messaging.decodeDirect(messages: convoB, ourKeyPair: identityB.member)
            guard decodedB.contains(where: { $0.text == dmAtoB }) else {
                throw NSError(domain: "TinyWebLiveProof", code: 3,
                              userInfo: [NSLocalizedDescriptionKey: "B did not decode A's DM"])
            }
            let convoA = try await clientA.getConversation(
                userPubkeyHex: identityA.memberPubkeyHex, withPubkeyHex: identityB.memberPubkeyHex
            )
            let decodedA = Messaging.decodeDirect(messages: convoA, ourKeyPair: identityA.member)
            guard decodedA.contains(where: { $0.text == dmBtoA }) else {
                throw NSError(domain: "TinyWebLiveProof", code: 3,
                              userInfo: [NSLocalizedDescriptionKey: "A did not decode B's DM"])
            }
            print("PROOF PASS: dm")

            // 4. Event create + tombstone.
            step = "event-create"
            let start = Int64(Date().timeIntervalSince1970) + 86_400
            let fields = Messaging.EventFields(
                title: "Swift Proof Event", notes: "", location: "Proof Lab",
                startUnix: start, endUnix: start + 3600, timezone: "America/Denver"
            )
            let createBytes = try Messaging.buildEventEnvelope(fields: fields, identity: identityA)
            try await clientA.submitEvent(createBytes)
            let range = try await clientA.getEvents(from: start - 3600, to: start + 7200)
            guard let found = range.first(where: { $0.title == "Swift Proof Event" }),
                  found.location == "Proof Lab",
                  found.start_unix == start, found.end_unix == start + 3600 else {
                throw NSError(domain: "TinyWebLiveProof", code: 4,
                              userInfo: [NSLocalizedDescriptionKey: "created event not returned with exact fields"])
            }
            print("PROOF PASS: event-create")

            step = "event-tombstone"
            let tombstone = try Messaging.buildEventEnvelope(
                fields: found.eventFields, existing: found.existingRecord,
                deleted: true, identity: identityA
            )
            try await clientA.deleteEvent(eventIdHex: found.event_id, envelopeBytes: tombstone)
            let after = try await clientA.getEvents(from: start - 3600, to: start + 7200)
            guard !after.contains(where: { $0.event_id == found.event_id }) else {
                throw NSError(domain: "TinyWebLiveProof", code: 5,
                              userInfo: [NSLocalizedDescriptionKey: "tombstoned event still listed"])
            }
            print("PROOF PASS: event-tombstone")

            // 5. Group messages both ways, exact plaintexts.
            step = "group"
            let groupTextA = "swift proof group a exact plaintext 003"
            let groupTextB = "swift proof group b exact plaintext 004"
            let group = try await clientA.createGroup(
                name: "Swift Proof Group", members: [identityB.memberPubkeyHex]
            )
            _ = try await proofA.sessions.sendGroupText(using: clientA, group: group, text: groupTextA)
            _ = try await proofB.sessions.acceptPendingShares(using: clientB)
            let recentB = try await clientB.getRecentMessages(
                userPubkeyHex: identityB.memberPubkeyHex, limit: 100
            )
            let groupMsgsB = recentB.filter { $0.header.groupId?.twHex == group.group_id }
            guard groupMsgsB.contains(where: {
                proofB.sessions.decryptGroupMessage($0).text == groupTextA
            }) else {
                throw NSError(domain: "TinyWebLiveProof", code: 6,
                              userInfo: [NSLocalizedDescriptionKey: "B did not decrypt A's group text"])
            }
            _ = try await proofB.sessions.sendGroupText(using: clientB, group: group, text: groupTextB)
            _ = try await proofA.sessions.acceptPendingShares(using: clientA)
            let recentA = try await clientA.getRecentMessages(
                userPubkeyHex: identityA.memberPubkeyHex, limit: 100
            )
            let groupMsgsA = recentA.filter { $0.header.groupId?.twHex == group.group_id }
            guard groupMsgsA.contains(where: {
                proofA.sessions.decryptGroupMessage($0).text == groupTextB
            }) else {
                throw NSError(domain: "TinyWebLiveProof", code: 6,
                              userInfo: [NSLocalizedDescriptionKey: "A did not decrypt B's group text"])
            }
            print("PROOF PASS: group")
        } catch {
            print("PROOF FAIL: \(step): \(error)")
            XCTFail("PROOF FAIL: \(step): \(error)")
        }
    }
}

import XCTest
@testable import TinyWeb

/// SWP3 live proof against the real node. Uses ONLY app code.
/// The coordinator watches the log for the pairing codes and
/// approves each, then reads the `PROOF PASS:` lines.
/// Skips cleanly when no API key is configured (unit-test runs).
final class TinyWebLiveProofTests: XCTestCase {

    private func tempStateURL(_ label: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("tw-liveproof-\(label)-\(UUID().uuidString).json")
    }

    private func enroll(
        displayName: String, codeLabel: String,
        configuration: TinyWebClientConfiguration
    ) async throws -> (manager: EnrollmentManager, sessions: GroupSessionManager) {
        let manager = EnrollmentManager(
            store: InMemoryEnrollmentStore(),
            client: TinyWebClient(configuration: configuration)
        )
        _ = try manager.createIdentity(displayName: displayName, deviceLabel: "Swift Proof")
        let begin = try await manager.begin()
        print("PROOF PAIRING CODE \(codeLabel): \(begin.code)")
        let result = try await manager.pollUntilApproved(intervalSeconds: 2, timeoutSeconds: 540)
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
        let configuration: TinyWebClientConfiguration
        do {
            configuration = try TinyWebClientConfiguration.fromInfoPlist()
        } catch TinyWebClientError.missingBaseURL {
            // Unconfigured build (blank TW_NODE_BASE): the live
            // proof needs a named box, same as its no-key skip.
            throw XCTSkip("No TW_NODE_BASE configured (Local.xcconfig absent); skipping live proof.")
        }
        guard !configuration.apiKey.isEmpty else {
            throw XCTSkip("No TW_API_KEY configured (Local.xcconfig absent); skipping live proof.")
        }

        var step = "enroll"
        do {
            // 1. Enroll A and B.
            let proofA = try await enroll(displayName: "Swift Proof A", codeLabel: "A", configuration: configuration)
            let proofB = try await enroll(displayName: "Swift Proof B", codeLabel: "B", configuration: configuration)
            let identityA = try proofA.manager.identity()
            let identityB = try proofB.manager.identity()
            let clientA = try proofA.manager.signedClient(configuration: configuration)
            let clientB = try proofB.manager.signedClient(configuration: configuration)

            // 2. Users contains testparent.
            step = "users"
            let users = try await clientA.getUsers()
            guard users.contains(where: { $0.username == "testparent" }) else {
                throw NSError(domain: "TinyWebLiveProof", code: 2,
                              userInfo: [NSLocalizedDescriptionKey: "testparent not in /users"])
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
        } catch let skip as XCTSkip {
            throw skip
        } catch {
            print("PROOF FAIL: \(step): \(error.localizedDescription)")
            XCTFail("PROOF FAIL: \(step): \(error.localizedDescription)")
        }
    }
}
